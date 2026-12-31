const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const dominators_mod = @import("../../analysis/dominators.zig");
const edit = @import("../../ir/edit.zig");

const Value = ir.Value;
const Block = ir.Block;
const Type = types.Type;
const Dominators = dominators_mod.Dominators;

const max_alloca_bytes: u64 = 1 << 30;

pub fn promoteScalarAllocas(temp: std.mem.Allocator, func: *ir.Function) !bool {
    const entry = func.entry orelse return false;
    if (!hasAlloca(entry)) return false;

    try edit.rebuildPreds(func);

    var dom = Dominators.compute(temp, func) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingEntry => return false,
    };
    defer dom.deinit();

    for (entry.preds.items) |pred| {
        if (isReachable(&dom, pred.block)) return false;
    }

    var arena_state = std.heap.ArenaAllocator.init(temp);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const count: usize = @intCast(func.next_block_id);
    const blocks_by_id = try arena.alloc(?*Block, count);
    @memset(blocks_by_id, null);
    for (func.blocks.items) |block| {
        if (block.id < count) blocks_by_id[block.id] = block;
    }

    const children = try arena.alloc(std.ArrayList(u32), count);
    for (children) |*list| list.* = .empty;
    for (dom.order) |block_id| {
        if (block_id == dom.entry_id) continue;
        const parent = dom.idom[block_id];
        if (parent == Dominators.none) continue;
        try children[parent].append(arena, block_id);
    }

    const df = try arena.alloc(std.ArrayList(u32), count);
    for (df) |*list| list.* = .empty;
    try computeDominanceFrontiers(arena, &dom, blocks_by_id, df);

    var changed = false;
    // NOTE: promoting a variable that holds another's address frees that one for the next round.
    while (true) {
        var round = Round{
            .arena = arena,
            .func = func,
            .dom = &dom,
            .blocks_by_id = blocks_by_id,
            .children = children,
            .df = df,
        };
        if (!try round.run()) break;
        changed = true;
        if (!round.rejected) break;
    }
    if (changed) edit.compactValues(func);
    return changed;
}

fn hasAlloca(entry: *const Block) bool {
    var cur = entry.first;
    while (cur) |v| : (cur = v.next) {
        if (v.op == .alloca) return true;
    }
    return false;
}

const Variable = struct {
    alloca: *Value,
    info: ir.AllocaInfo,
    total_bytes: u64,
    promotable: bool = true,
    access_ty: ?*const Type = null,
    loads: std.ArrayList(*Value) = .empty,
    stores: std.ArrayList(*Value) = .empty,
    bitcasts: std.ArrayList(*Value) = .empty,
    // NOTE: the blocks that store to it, and those that load it before any store of their own.
    defining: std.ArrayList(u32) = .empty,
    exposed: std.ArrayList(u32) = .empty,
};

const Phi = struct {
    variable: u32,
    param: *Value,
};

const Saved = struct {
    variable: u32,
    value: *Value,
};

const Round = struct {
    arena: std.mem.Allocator,
    func: *ir.Function,
    dom: *const Dominators,
    blocks_by_id: []const ?*Block,
    children: []const std.ArrayList(u32),
    df: []const std.ArrayList(u32),
    variables: std.ArrayList(Variable) = .empty,
    // NOTE: the variable an address stands for, then the one each access reads or writes.
    addresses: std.AutoHashMapUnmanaged(*Value, u32) = .empty,
    accesses: std.AutoHashMapUnmanaged(*Value, u32) = .empty,
    phis: []std.ArrayList(Phi) = &.{},
    current: []*Value = &.{},
    saved: std.ArrayList(Saved) = .empty,
    forwards: ir.Forwarding = .{},
    rejected: bool = false,

    fn run(self: *Round) !bool {
        const entry = self.func.entry.?;
        var cur = entry.first;
        while (cur) |v| : (cur = v.next) {
            if (v.op == .alloca) try self.addCandidate(v);
        }
        if (self.variables.items.len == 0) return false;

        // NOTE: in dominance order, so that a cast of an address is known before its uses.
        for (self.dom.order) |block_id| {
            if (self.blocks_by_id[block_id]) |block| try self.collectUses(block);
        }
        for (self.func.blocks.items) |block| {
            if (!isReachable(self.dom, block)) try self.collectUses(block);
        }

        self.phis = try self.arena.alloc(std.ArrayList(Phi), self.blocks_by_id.len);
        for (self.phis) |*list| list.* = .empty;
        self.current = try self.arena.alloc(*Value, self.variables.items.len);

        try self.placeParams();
        var promoted = false;
        for (self.variables.items) |variable| {
            if (!variable.promotable) {
                self.rejected = true;
                continue;
            }
            promoted = true;
        }
        if (!promoted) return false;

        try self.renameBlock(entry);
        self.fillUnreached();
        for (self.variables.items) |variable| {
            if (!variable.promotable) continue;
            for (variable.loads.items) |v| removeValue(v);
            for (variable.stores.items) |v| removeValue(v);
            for (variable.bitcasts.items) |v| removeValue(v);
            removeValue(variable.alloca);
        }
        self.forwards.apply(self.func);
        return true;
    }

    fn addCandidate(self: *Round, alloca_value: *Value) !void {
        const info = switch (alloca_value.extra) {
            .alloca => |a| a,
            else => return,
        };
        if (alloca_value.secret or alloca_value.frame_state.len != 0) return;
        if (alloca_value.flags.volatile_) return;
        if (info.alignment == 0 or !std.math.isPowerOfTwo(info.alignment)) return;
        const total_bytes = allocaSize(alloca_value, info) orelse return;

        try self.addresses.put(self.arena, alloca_value, @intCast(self.variables.items.len));
        try self.variables.append(self.arena, .{ .alloca = alloca_value, .info = info, .total_bytes = total_bytes });
    }

    fn collectUses(self: *Round, block: *Block) !void {
        var cur = block.first;
        while (cur) |v| : (cur = v.next) {
            for (v.operands, 0..) |operand, operand_index| {
                const index = self.addresses.get(operand) orelse continue;
                try self.addUse(index, block, v, operand_index);
            }
            for (v.frame_state) |operand| self.reject(operand);
            var edges = v.edges();
            while (edges.next()) |edge| {
                for (edge.args) |argument| {
                    if (argument) |value| self.reject(value);
                }
            }
        }
    }

    fn reject(self: *Round, address: *Value) void {
        const index = self.addresses.get(address) orelse return;
        self.variables.items[index].promotable = false;
    }

    fn addUse(self: *Round, index: u32, block: *Block, v: *Value, operand_index: usize) !void {
        const variable = &self.variables.items[index];
        if (operand_index == 0 and v.op == .load) {
            if (self.acceptMemory(variable, v, v.ty)) {
                try variable.loads.append(self.arena, v);
                try self.accesses.put(self.arena, v, index);
                if (!endsWith(variable.defining.items, block.id) and !endsWith(variable.exposed.items, block.id)) {
                    try variable.exposed.append(self.arena, block.id);
                }
                return;
            }
        } else if (operand_index == 0 and v.op == .store and v.operands.len == 2) {
            if (self.acceptMemory(variable, v, v.operands[1].ty)) {
                try variable.stores.append(self.arena, v);
                try self.accesses.put(self.arena, v, index);
                if (!endsWith(variable.defining.items, block.id)) try variable.defining.append(self.arena, block.id);
                return;
            }
        } else if (operand_index == 0 and v.op == .bitcast) {
            if (!v.secret and v.frame_state.len == 0 and isReachable(self.dom, block)) {
                try variable.bitcasts.append(self.arena, v);
                try self.addresses.put(self.arena, v, index);
                return;
            }
        }
        variable.promotable = false;
    }

    fn acceptMemory(self: *Round, variable: *Variable, v: *Value, access_ty: *const Type) bool {
        const block = v.block orelse return false;
        if (!isReachable(self.dom, block)) return false;
        if (v.secret or v.frame_state.len != 0) return false;
        if (v.flags.volatile_) return false;

        const mem = switch (v.extra) {
            .memory => |m| m,
            else => return false,
        };
        if (mem.volatile_) return false;
        if (mem.alignment == 0) return false;
        if (mem.alignment > variable.info.alignment) return false;
        if (!typeFitsAlloca(variable.info.elem_ty, variable.total_bytes, access_ty)) return false;

        if (variable.access_ty) |existing| return existing.eql(access_ty);
        variable.access_ty = access_ty;
        return true;
    }

    fn placeParams(self: *Round) !void {
        const count = self.blocks_by_id.len;
        // NOTE: each holds the last variable that marked the block, plus one.
        const defines = try self.arena.alloc(u32, count);
        const live = try self.arena.alloc(u32, count);
        const frontier = try self.arena.alloc(u32, count);
        @memset(defines, 0);
        @memset(live, 0);
        @memset(frontier, 0);

        var work: std.ArrayList(u32) = .empty;
        var joins: std.ArrayList(u32) = .empty;
        var zeros: std.ArrayList(*Value) = .empty;

        for (self.variables.items, 0..) |*variable, index| {
            if (!variable.promotable or variable.loads.items.len == 0) continue;
            const stamp: u32 = @intCast(index + 1);
            const var_ty = variable.access_ty.?;
            self.current[index] = try self.zeroOf(&zeros, var_ty);

            for (variable.defining.items) |id| defines[id] = stamp;

            work.clearRetainingCapacity();
            for (variable.exposed.items) |id| {
                live[id] = stamp;
                try work.append(self.arena, id);
            }
            while (work.pop()) |id| {
                const block = self.blocks_by_id[id] orelse continue;
                for (block.preds.items) |pred| {
                    const from = pred.block.id;
                    if (!isReachable(self.dom, pred.block) or live[from] == stamp or defines[from] == stamp) continue;
                    live[from] = stamp;
                    try work.append(self.arena, from);
                }
            }

            joins.clearRetainingCapacity();
            try work.appendSlice(self.arena, variable.defining.items);
            while (work.pop()) |id| {
                for (self.df[id].items) |join| {
                    if (frontier[join] == stamp) continue;
                    frontier[join] = stamp;
                    try joins.append(self.arena, join);
                    if (defines[join] != stamp) try work.append(self.arena, join);
                }
            }

            for (joins.items) |id| {
                if (live[id] != stamp) continue;
                const block = self.blocks_by_id[id] orelse continue;
                const param = try block.addParam(var_ty, null);
                try self.phis[id].append(self.arena, .{ .variable = @intCast(index), .param = param });
            }
        }
    }

    fn zeroOf(self: *Round, zeros: *std.ArrayList(*Value), ty: *const Type) !*Value {
        for (zeros.items) |zero| {
            if (zero.ty.eql(ty)) return zero;
        }
        const entry = self.func.entry.?;
        const first = entry.first.?;
        var zero = try createZeroConst(self.func, if (ty.isVector()) ty.elem.? else ty);
        edit.insertBefore(entry, first, zero);
        if (ty.isVector()) {
            const splat = try self.func.newValue(.splat, ty, &.{zero}, .{}, .none);
            edit.insertBefore(entry, first, splat);
            zero = splat;
        }
        try zeros.append(self.arena, zero);
        return zero;
    }

    fn define(self: *Round, variable: u32, value: *Value) !void {
        try self.saved.append(self.arena, .{ .variable = variable, .value = self.current[variable] });
        self.current[variable] = value;
    }

    fn renameBlock(self: *Round, block: *Block) !void {
        const mark = self.saved.items.len;
        for (self.phis[block.id].items) |phi| try self.define(phi.variable, phi.param);

        var cur = block.first;
        while (cur) |v| : (cur = v.next) {
            const index = self.accesses.get(v) orelse continue;
            const variable = self.variables.items[index];
            if (!variable.promotable or variable.loads.items.len == 0) continue;
            if (v.op == .load) {
                try self.forwards.put(self.arena, v, self.current[index]);
            } else {
                try self.define(index, self.forwards.resolve(v.operands[1]));
            }
        }

        if (block.last) |term| {
            var edges = term.edges();
            while (edges.next()) |edge| {
                for (self.phis[edge.block.id].items) |phi| {
                    if (phi.param.param_index < edge.args.len) edge.args[phi.param.param_index] = self.current[phi.variable];
                }
            }
        }

        for (self.children[block.id].items) |child_id| {
            if (self.blocks_by_id[child_id]) |child| try self.renameBlock(child);
        }

        while (self.saved.items.len > mark) {
            const saved = self.saved.pop().?;
            self.current[saved.variable] = saved.value;
        }
    }

    // NOTE: the edges from unreachable blocks, which the walk never visits.
    fn fillUnreached(self: *Round) void {
        for (self.phis, 0..) |list, id| {
            if (list.items.len == 0) continue;
            const block = self.blocks_by_id[id] orelse continue;
            for (block.preds.items) |pred| {
                const term = pred.block.last orelse continue;
                const edge = self.func.edgePtr(term, pred.edge) orelse continue;
                for (list.items) |phi| {
                    if (phi.param.param_index >= edge.args.len) continue;
                    if (edge.args[phi.param.param_index] == null) {
                        edge.args[phi.param.param_index] = self.current[phi.variable];
                    }
                }
            }
        }
    }
};

fn endsWith(items: []const u32, block_id: u32) bool {
    return items.len != 0 and items[items.len - 1] == block_id;
}

fn removeValue(v: *Value) void {
    const block = v.block orelse return;
    edit.removeInstruction(block, v);
}

fn allocaSize(alloca_value: *const Value, info: ir.AllocaInfo) ?u64 {
    const elem_size: u64 = info.elem_ty.sizeBytes();
    if (elem_size == 0) return null;

    var count: u64 = 1;
    if (alloca_value.operands.len == 1) {
        count = constantCount(alloca_value.operands[0]) orelse return null;
    } else if (alloca_value.operands.len != 0) {
        return null;
    }

    if (count == 0 or count > max_alloca_bytes) return null;
    const total = std.math.mul(u64, elem_size, count) catch return null;
    if (total == 0 or total > max_alloca_bytes) return null;
    return total;
}

fn constantCount(v: *const Value) ?u64 {
    if (v.op != .const_int) return null;
    const bytes = switch (v.extra) {
        .int_const => |b| b,
        else => return null,
    };
    if (bytes.len == 0) return null;
    return ir.intConstToU64(bytes);
}

pub fn isRegisterType(ty: *const Type) bool {
    if (ty.isVector()) return !ty.scalable and ty.elem.?.sizeBytes() > 0 and (ty.sizeBytes() == 8 or ty.sizeBytes() == 16 or ty.sizeBytes() == 32) and !(ty.elem.?.isInt() and ty.elem.?.bits == 1);
    return ty.isInt() or ty.isFloat() or ty.isPointer();
}

pub fn typeFitsAlloca(elem_ty: *const Type, total_bytes: u64, access_ty: *const Type) bool {
    if (!isRegisterType(access_ty)) return false;
    const access_size: u64 = access_ty.sizeBytes();
    if (access_size == 0 or access_size > total_bytes) return false;
    if (elem_ty.eql(access_ty)) return true;
    if (elem_ty.isInt() and elem_ty.bits == 8) return true;
    return false;
}

fn createZeroConst(func: *ir.Function, ty: *const Type) !*Value {
    const alloc = func.module.ctx.alloc;
    if (ty.isInt()) {
        const bytes = ir.intConstFromI128(alloc, ty, 0) catch return error.OutOfMemory;
        return func.newValue(.const_int, ty, &.{}, .{}, .{ .int_const = bytes });
    }
    if (ty.isFloat()) {
        return func.newValue(.const_float, ty, &.{}, .{}, .{ .float_const = 0 });
    }
    if (ty.isPointer()) {
        return func.newValue(.const_null, ty, &.{}, .{}, .none);
    }
    unreachable;
}

fn computeDominanceFrontiers(
    temp: std.mem.Allocator,
    dom: *const Dominators,
    blocks_by_id: []const ?*Block,
    df: []std.ArrayList(u32),
) !void {
    const entry_id = dom.entry_id;

    for (dom.order) |block_id| {
        if (block_id == entry_id) continue;
        const block = blocks_by_id[block_id] orelse continue;

        var pred_count: usize = 0;
        for (block.preds.items) |pred| {
            if (!isReachable(dom, pred.block)) continue;
            pred_count += 1;
        }
        if (pred_count < 2) continue;

        const stop = dom.idom[block_id];
        for (block.preds.items) |pred| {
            if (!isReachable(dom, pred.block)) continue;
            var runner = pred.block.id;
            while (runner != stop) {
                try addFrontier(temp, &df[runner], block_id);
                const next = dom.idom[runner];
                if (next == runner or next == Dominators.none) break;
                runner = next;
            }
        }
    }
}

fn addFrontier(temp: std.mem.Allocator, list: *std.ArrayList(u32), block_id: u32) !void {
    for (list.items) |existing| {
        if (existing == block_id) return;
    }
    try list.append(temp, block_id);
}

fn isReachable(dom: *const Dominators, block: *const Block) bool {
    if (block.id >= dom.idom.len) return false;
    return dom.idom[block.id] != Dominators.none;
}
