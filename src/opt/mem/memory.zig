const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");
const dominators_mod = @import("../../analysis/dominators.zig");
const memory_ssa = @import("memory_ssa.zig");
const load_pre = @import("load_pre.zig");

const Dominators = dominators_mod.Dominators;
const max_carried_loads: usize = 64;
// NOTE: every store is checked against each known location, so their number is bounded.
const max_tracked_locations: usize = 256;

const Value = ir.Value;
const Type = ir.Type;
const Block = ir.Block;

const Root = memory_ssa.Root;

const LocationKey = struct {
    root: Root,
    offset: i128,
    size: u32,
    ty: *const Type,
    alias_class: u32,
    scope: u32,
    scope_kind: ir.ScopeKind,
};

const LoadFact = struct {
    key: LocationKey,
    value: *Value,
};

const EntryKind = enum {
    store,
    load,
};

const Entry = struct {
    kind: EntryKind,
    value: *Value,
    store: ?*Value = null,
    exposed: bool = false,
};

fn mix(hash: *u64, value: u64) void {
    hash.* ^= value;
    hash.* *%= 0x100000001b3;
}

const LocationContext = struct {
    pub fn hash(_: LocationContext, key: LocationKey) u64 {
        var h: u64 = 0xcbf29ce484222325;
        mix(&h, @as(u64, @backingInt(key.root.kind)));
        mix(&h, key.root.id);
        const offset_bits: u128 = @bitCast(key.offset);
        mix(&h, @truncate(offset_bits));
        mix(&h, @truncate(offset_bits >> 64));
        mix(&h, key.size);
        mix(&h, @intFromPtr(key.ty));
        mix(&h, key.alias_class);
        mix(&h, key.scope);
        mix(&h, @backingInt(key.scope_kind));
        return h;
    }

    pub fn eql(_: LocationContext, a: LocationKey, b: LocationKey) bool {
        if (a.root.kind != b.root.kind) return false;
        if (a.root.id != b.root.id) return false;
        if (a.offset != b.offset) return false;
        if (a.size != b.size) return false;
        if (a.ty != b.ty) return false;
        if (a.alias_class != b.alias_class) return false;
        if (a.scope != b.scope) return false;
        return a.scope_kind == b.scope_kind;
    }
};

const LocationTable = std.HashMap(LocationKey, Entry, LocationContext, std.hash_map.default_max_load_percentage);

const Optimizer = struct {
    temp: std.mem.Allocator,
    func: *ir.Function,
    table: LocationTable,
    removals: std.ArrayList(LocationKey) = .empty,
    removed_values: std.ArrayList(*Value) = .empty,
    dead_stores: std.ArrayList(*Value) = .empty,
    exit_loads: []std.ArrayList(LoadFact),
    wanted_loads: []bool,
    processed: []bool,
    poison_memo: []?bool,
    forwards: ir.Forwarding = .{},
    changed: bool = false,

    fn run(self: *Optimizer) !void {
        var dom = Dominators.compute(self.temp, self.func) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.MissingEntry => return,
        };
        defer dom.deinit();

        const block_slots = self.func.next_block_id;
        const blocks_by_id = try self.temp.alloc(?*Block, block_slots);
        @memset(blocks_by_id, null);
        for (self.func.blocks.items) |block| {
            if (block.id < block_slots) blocks_by_id[block.id] = block;
        }

        const entry = self.func.entry;
        for (dom.order) |block_id| {
            if (block_id >= blocks_by_id.len) continue;
            const block = blocks_by_id[block_id] orelse continue;
            self.table.clearRetainingCapacity();
            if (entry != null and block != entry.? and block.preds.items.len == 1) {
                const pred = block.preds.items[0].block;
                if (pred.id < self.processed.len and self.processed[pred.id] and pred.id < self.exit_loads.len) {
                    for (self.exit_loads[pred.id].items) |fact| {
                        try self.table.put(fact.key, .{
                            .kind = .load,
                            .value = fact.value,
                            .store = null,
                            .exposed = false,
                        });
                    }
                }
            }

            var cur = block.first;
            while (cur) |value| : (cur = value.next) {
                try self.processInstruction(value);
            }
            if (block.id < self.processed.len) self.processed[block.id] = true;
            if (block.id >= self.wanted_loads.len or !self.wanted_loads[block.id]) continue;
            if (block.id >= self.exit_loads.len) continue;
            var iterator = self.table.iterator();
            while (iterator.next()) |kv| {
                if (kv.value_ptr.kind != .load) continue;
                try self.exit_loads[block.id].append(self.temp, .{
                    .key = kv.key_ptr.*,
                    .value = kv.value_ptr.value,
                });
            }
            const facts = &self.exit_loads[block.id];
            if (facts.items.len > max_carried_loads) {
                std.mem.sort(LoadFact, facts.items, {}, loadNewestFirst);
                facts.shrinkRetainingCapacity(max_carried_loads);
            }
        }
    }

    fn processInstruction(self: *Optimizer, value: *Value) !void {
        self.forwards.resolveSlots(value.operands);

        switch (value.op) {
            .load => try self.processLoad(value),
            .store => try self.processStore(value),
            .call => self.table.clearRetainingCapacity(),
            .param, .alloca, .global_addr, .ptradd => {},
            .check_bounds, .check_null, .trap, .prefetch => {},
            .br, .brif, .ret, .unreachable_ => {},
            else => {
                if (!value.op.isPure()) self.table.clearRetainingCapacity();
            },
        }
    }

    fn remember(self: *Optimizer, key: LocationKey, entry: Entry) !void {
        if (self.table.count() >= max_tracked_locations) self.table.clearRetainingCapacity();
        try self.table.put(key, entry);
    }

    fn processLoad(self: *Optimizer, load: *Value) !void {
        if (memory_ssa.isVolatile(load)) {
            self.table.clearRetainingCapacity();
            return;
        }
        if (load.operands.len != 1) {
            self.table.clearRetainingCapacity();
            return;
        }

        const pointer = load.operands[0];
        const location = memory_ssa.resolvePointer(pointer);
        const offset = location.offset orelse {
            self.table.clearRetainingCapacity();
            return;
        };
        const size = memory_ssa.storageSize(load.ty) orelse {
            self.table.clearRetainingCapacity();
            return;
        };

        const mem = memoryInfo(load) orelse {
            self.table.clearRetainingCapacity();
            return;
        };
        const key = LocationKey{
            .root = location.root,
            .offset = offset,
            .size = size,
            .ty = load.ty,
            .alias_class = mem.alias_class,
            .scope = mem.scope,
            .scope_kind = mem.scope_kind,
        };

        if (self.table.getPtr(key)) |entry| {
            if (self.findReplacement(load, entry)) |replacement| {
                try self.forwards.put(self.temp, load, replacement);
                try self.removed_values.append(self.temp, load);
                self.changed = true;
                return;
            }
            self.markObserved(key);
            return;
        }

        self.markObserved(key);
        if (try self.splatFromLanes(load)) return;
        try self.remember(key, .{
            .kind = .load,
            .value = load,
            .store = null,
            .exposed = false,
        });
    }

    fn splatFromLanes(self: *Optimizer, load: *Value) !bool {
        if (!load.ty.isVector() or load.ty.scalable or load.secret or load.frame_state.len != 0) return false;
        const lane_ty = load.ty.elem.?;
        const lane_size = memory_ssa.storageSize(lane_ty) orelse return false;
        const size = memory_ssa.storageSize(load.ty) orelse return false;
        const lanes = load.ty.lanes;
        if (lanes > 64 or @as(u64, lane_size) * lanes != size) return false;
        const location = memory_ssa.resolvePointer(load.operands[0]);
        const base = location.offset orelse return false;
        if (!isKnownRoot(location.root)) return false;

        var missing: u64 = @as(u64, std.math.maxInt(u64)) >> @intCast(64 - lanes);
        var common: ?*Value = null;
        var cur = load.prev;
        while (missing != 0) : (cur = cur.?.prev) {
            const value = cur orelse return false;
            switch (value.op) {
                .store => {},
                .load => if (memory_ssa.isVolatile(value)) return false else continue,
                .prefetch => continue,
                else => if (value.op.isPure() or value.op == .alloca) continue else return false,
            }
            if (memory_ssa.isVolatile(value) or value.operands.len != 2) return false;
            const target = memory_ssa.resolvePointer(value.operands[0]);
            const offset = target.offset orelse return false;
            if (!sameRoot(location.root, target.root)) return false;
            const stored = value.operands[1];
            const stored_size = memory_ssa.storageSize(stored.ty) orelse return false;
            for (0..lanes) |lane| {
                const bit = @as(u64, 1) << @intCast(lane);
                const at = base + @as(i128, lane) * lane_size;
                if (missing & bit == 0 or !rangesOverlap(at, lane_size, offset, stored_size)) continue;
                if (at != offset or stored_size != lane_size or !stored.ty.eql(lane_ty)) return false;
                if (value.secret or stored.secret or value.frame_state.len != 0) return false;
                if (common != null and common.? != stored) return false;
                common = stored;
                missing &= ~bit;
            }
        }

        const splat = try self.func.newValue(.splat, load.ty, &.{common.?}, .{}, .none);
        splat.source_loc = load.source_loc;
        edit.insertBefore(load.block.?, load, splat);
        try self.forwards.put(self.temp, load, splat);
        try self.removed_values.append(self.temp, load);
        self.changed = true;
        return true;
    }

    fn processStore(self: *Optimizer, store_inst: *Value) !void {
        if (memory_ssa.isVolatile(store_inst)) {
            self.table.clearRetainingCapacity();
            return;
        }
        if (store_inst.operands.len != 2) {
            self.table.clearRetainingCapacity();
            return;
        }

        const pointer = store_inst.operands[0];
        const stored = store_inst.operands[1];
        const location = memory_ssa.resolvePointer(pointer);
        const offset = location.offset orelse {
            self.table.clearRetainingCapacity();
            return;
        };
        const size = memory_ssa.storageSize(stored.ty) orelse {
            self.table.clearRetainingCapacity();
            return;
        };

        const mem = memoryInfo(store_inst) orelse {
            self.table.clearRetainingCapacity();
            return;
        };
        const store_key = LocationKey{
            .root = location.root,
            .offset = offset,
            .size = size,
            .ty = stored.ty,
            .alias_class = mem.alias_class,
            .scope = mem.scope,
            .scope_kind = mem.scope_kind,
        };
        self.removals.clearRetainingCapacity();
        var iterator = self.table.iterator();
        while (iterator.next()) |kv| {
            const key = kv.key_ptr.*;
            if (!keysMayAlias(store_key, key, self.func.module)) continue;
            try self.removals.append(self.temp, key);

            if (!sameRoot(location.root, key.root)) continue;
            if (!covers(offset, size, key.offset, key.size)) continue;

            const entry = kv.value_ptr.*;
            if (entry.kind != .store) continue;
            if (entry.exposed) continue;
            const previous = entry.store orelse continue;
            if (!canRemoveStore(previous)) continue;
            try self.dead_stores.append(self.temp, previous);
        }

        for (self.removals.items) |key| {
            _ = self.table.remove(key);
        }

        try self.remember(store_key, .{
            .kind = .store,
            .value = stored,
            .store = store_inst,
            .exposed = false,
        });
    }

    fn findReplacement(self: *Optimizer, load: *Value, entry: *Entry) ?*Value {
        const candidate = entry.value;
        if (candidate == load) return null;
        if (!load.ty.eql(candidate.ty)) return null;
        if (load.secret != candidate.secret) return null;
        if (load.frame_state.len != 0) return null;
        if (candidate.frame_state.len != 0) return null;

        if (entry.kind == .store) {
            const producer = entry.store orelse return null;
            if (producer.secret) return null;
            if (producer.frame_state.len != 0) return null;
            if (self.mayBePoison(candidate)) return null;
        } else {
            if (candidate.op != .load) return null;
        }

        return candidate;
    }

    fn markObserved(self: *Optimizer, observed: LocationKey) void {
        var iterator = self.table.iterator();
        while (iterator.next()) |kv| {
            const key = kv.key_ptr.*;
            if (!keysMayAlias(observed, key, self.func.module)) continue;
            kv.value_ptr.exposed = true;
        }
    }

    fn mayBePoison(self: *Optimizer, value: *Value) bool {
        const id: usize = @intCast(value.id);
        if (id < self.poison_memo.len) {
            if (self.poison_memo[id]) |cached| return cached;
        }

        const result = self.computeMayBePoison(value);
        if (id < self.poison_memo.len) {
            self.poison_memo[id] = result;
        }
        return result;
    }

    fn computeMayBePoison(self: *Optimizer, value: *Value) bool {
        return switch (value.op) {
            .const_int, .const_float, .const_null => false,
            .param => false,
            .alloca, .global_addr, .freeze, .load => false,
            .call => true,
            .add, .sub, .mul => {
                if (value.flags.nsw or value.flags.nuw) return true;
                return self.anyOperandMayBePoison(value);
            },
            .and_, .or_, .xor => self.anyOperandMayBePoison(value),
            .shl, .lshr, .ashr => {
                if (value.flags.nsw or value.flags.nuw or value.flags.exact) return true;
                if (value.operands.len == 2 and value.ty.isInt()) {
                    const amount = memory_ssa.constSignedOffset(value.operands[1]) orelse return true;
                    if (amount < 0) return true;
                    if (amount >= @as(i128, value.ty.bits)) return true;
                    return self.mayBePoison(value.operands[0]);
                }
                return true;
            },
            .udiv, .sdiv, .urem, .srem, .udiv_safe, .sdiv_safe, .urem_safe, .srem_safe => {
                if (value.flags.exact or value.flags.nsw or value.flags.nuw) return true;
                return self.anyOperandMayBePoison(value);
            },
            .fadd,
            .fsub,
            .fmul,
            .fdiv,
            .fneg,
            .fabs,
            .sext,
            .zext,
            .trunc,
            .bitcast,
            .sitofp,
            .uitofp,
            .fptosi,
            .fptoui,
            .fpext,
            .fptrunc,
            .icmp,
            .fcmp,
            .select,
            .ptradd,
            => {
                if (value.flags.nsw or value.flags.nuw or value.flags.exact or value.flags.inbounds) {
                    return true;
                }
                return self.anyOperandMayBePoison(value);
            },
            .extract => {
                if (value.operands.len != 1) return true;
                const tuple = value.operands[0];
                return switch (tuple.op) {
                    .add_ovf_s, .add_ovf_u, .sub_ovf_s, .sub_ovf_u, .mul_ovf_s, .mul_ovf_u => true,
                    else => self.mayBePoison(tuple),
                };
            },
            else => true,
        };
    }

    fn anyOperandMayBePoison(self: *Optimizer, value: *Value) bool {
        for (value.operands) |operand| {
            if (self.mayBePoison(operand)) return true;
        }
        return false;
    }

    fn removeMarked(self: *Optimizer) void {
        self.forwards.apply(self.func);

        for (self.removed_values.items) |value| {
            const block = value.block orelse continue;
            edit.removeInstruction(block, value);
        }
        for (self.dead_stores.items) |value| {
            const block = value.block orelse continue;
            edit.removeInstruction(block, value);
        }
        edit.compactValues(self.func);
    }
};

fn loadNewestFirst(_: void, a: LoadFact, b: LoadFact) bool {
    return a.value.id > b.value.id;
}

pub fn optimizeMemory(temp: std.mem.Allocator, func: *ir.Function) !bool {
    var changed = try load_pre.hoistLoads(temp, func);
    try edit.rebuildPreds(func);
    const block_slots = func.next_block_id;
    const exit_loads = try temp.alloc(std.ArrayList(LoadFact), block_slots);
    for (exit_loads) |*list| list.* = .empty;
    const wanted_loads = try temp.alloc(bool, block_slots);
    @memset(wanted_loads, false);
    for (func.blocks.items) |block| {
        if (block.preds.items.len != 1) continue;
        const pred = block.preds.items[0].block;
        if (pred.id < block_slots) wanted_loads[pred.id] = true;
    }
    const processed = try temp.alloc(bool, block_slots);
    @memset(processed, false);

    var state = Optimizer{
        .temp = temp,
        .func = func,
        .table = LocationTable.init(temp),
        .exit_loads = exit_loads,
        .wanted_loads = wanted_loads,
        .processed = processed,
        .poison_memo = try temp.alloc(?bool, func.next_value_id),
    };
    defer state.table.deinit();
    defer state.forwards.deinit(temp);
    defer state.removals.deinit(temp);
    defer state.removed_values.deinit(temp);
    defer state.dead_stores.deinit(temp);

    for (state.poison_memo) |*slot| {
        slot.* = null;
    }

    try state.run();
    if (state.changed) {
        state.removeMarked();
        changed = true;
    }
    return changed;
}

fn keysMayAlias(a: LocationKey, b: LocationKey, module: *const ir.Module) bool {
    const a_access = memory_ssa.Access{
        .mem = .{
            .alias_class = a.alias_class,
            .scope = a.scope,
            .scope_kind = a.scope_kind,
        },
        .root = a.root,
        .root_value = null,
        .offset = a.offset,
        .size = a.size,
    };
    const b_access = memory_ssa.Access{
        .mem = .{
            .alias_class = b.alias_class,
            .scope = b.scope,
            .scope_kind = b.scope_kind,
        },
        .root = b.root,
        .root_value = null,
        .offset = b.offset,
        .size = b.size,
    };
    return memory_ssa.accessMayAlias(module, a_access, b_access);
}

fn memoryInfo(value: *const Value) ?ir.MemoryInfo {
    return switch (value.extra) {
        .memory => |info| info,
        else => null,
    };
}

fn sameRoot(a: Root, b: Root) bool {
    return a.kind == b.kind and a.id == b.id;
}

fn isKnownRoot(root: Root) bool {
    return root.kind != .unknown;
}

fn rangeEnd(offset: i128, size: u32) ?i128 {
    return std.math.add(i128, offset, @as(i128, size)) catch null;
}

fn rangesOverlap(a_offset: i128, a_size: u32, b_offset: i128, b_size: u32) bool {
    const a_end = rangeEnd(a_offset, a_size) orelse return true;
    const b_end = rangeEnd(b_offset, b_size) orelse return true;
    return a_offset < b_end and b_offset < a_end;
}

fn covers(outer_offset: i128, outer_size: u32, inner_offset: i128, inner_size: u32) bool {
    const outer_end = rangeEnd(outer_offset, outer_size) orelse return false;
    const inner_end = rangeEnd(inner_offset, inner_size) orelse return false;
    return outer_offset <= inner_offset and outer_end >= inner_end;
}

fn canRemoveStore(store_inst: *const Value) bool {
    if (store_inst.op != .store) return false;
    if (store_inst.block == null) return false;
    if (memory_ssa.isVolatile(store_inst)) return false;
    if (store_inst.secret) return false;
    if (store_inst.frame_state.len != 0) return false;
    if (store_inst.operands.len != 2) return false;
    return isKnownNonPoisonPointer(store_inst.operands[0]);
}

// NOTE: only remove stores to constant non-inbounds offsets, keeping poison-address UB intact.
fn isKnownNonPoisonPointer(pointer: *const Value) bool {
    var current = pointer;
    var steps: usize = 0;
    while (current.op == .ptradd and steps < 4096) : (steps += 1) {
        if (current.flags.inbounds) return false;
        if (current.operands.len != 2) return false;
        if (memory_ssa.constSignedOffset(current.operands[1]) == null) return false;
        current = current.operands[0];
    }
    if (current.op == .ptradd) return false;
    return switch (current.op) {
        .alloca, .global_addr => true,
        else => false,
    };
}
