const std = @import("std");
const ir = @import("../../ir/mod.zig");
const dominators = @import("../../analysis/dominators.zig");

const Value = ir.Value;

const GlobalCse = struct {
    temp: std.mem.Allocator,
    buckets: std.AutoHashMap(u64, std.ArrayList(*Value)),
    forwards: ir.Forwarding = .{},
    added: std.ArrayList(u64) = .empty,
    children: []const std.ArrayList(u32),
    blocks_by_id: []const ?*ir.Block,
    changed: bool = false,

    fn visit(self: *GlobalCse, block_id: u32) !void {
        if (block_id >= self.blocks_by_id.len) return;
        const block = self.blocks_by_id[block_id] orelse return;
        const saved = self.added.items.len;

        var cur = block.first;
        while (cur) |v| : (cur = v.next) {
            self.forwards.resolveSlots(v.operands);
            if (!eligible(v)) continue;
            const hash = hashDefinition(v);
            const gop = try self.buckets.getOrPut(hash);
            if (!gop.found_existing) {
                gop.value_ptr.* = .empty;
            }

            var duplicate: ?*Value = null;
            for (gop.value_ptr.items) |candidate| {
                if (sameDefinition(candidate, v)) {
                    duplicate = candidate;
                    break;
                }
            }
            if (duplicate) |earlier| {
                try self.forwards.put(self.temp, v, earlier);
                self.changed = true;
                continue;
            }
            try gop.value_ptr.append(self.temp, v);
            try self.added.append(self.temp, hash);
        }

        if (block_id < self.children.len) {
            for (self.children[block_id].items) |child| {
                try self.visit(child);
            }
        }
        while (self.added.items.len > saved) {
            const hash = self.added.pop().?;
            if (self.buckets.getPtr(hash)) |list| {
                _ = list.pop();
            }
        }
    }
};

pub fn globalCse(temp: std.mem.Allocator, func: *ir.Function) !bool {
    if (func.entry == null) return false;
    const count: usize = @intCast(func.next_block_id);
    const blocks_by_id = try temp.alloc(?*ir.Block, count);
    @memset(blocks_by_id, null);
    for (func.blocks.items) |block| {
        if (block.id < count) blocks_by_id[block.id] = block;
    }

    var dom = dominators.Dominators.compute(temp, func) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingEntry => return false,
    };
    defer dom.deinit();

    const children = try temp.alloc(std.ArrayList(u32), count);
    for (children) |*list| list.* = .empty;
    for (dom.order) |block_id| {
        if (block_id == dom.entry_id) continue;
        if (block_id >= dom.idom.len) continue;
        const parent = dom.idom[block_id];
        if (parent == dominators.Dominators.none or parent >= children.len) continue;
        try children[parent].append(temp, block_id);
    }
    defer {
        for (children) |*list| list.deinit(temp);
        temp.free(children);
        temp.free(blocks_by_id);
    }

    var state = GlobalCse{
        .temp = temp,
        .buckets = std.AutoHashMap(u64, std.ArrayList(*Value)).init(temp),
        .children = children,
        .blocks_by_id = blocks_by_id,
    };
    defer {
        var iterator = state.buckets.iterator();
        while (iterator.next()) |entry| {
            entry.value_ptr.deinit(temp);
        }
        state.buckets.deinit();
        state.added.deinit(temp);
        state.forwards.deinit(temp);
    }

    try state.visit(dom.entry_id);
    state.forwards.apply(func);
    return state.changed;
}

pub fn localCse(temp: std.mem.Allocator, func: *ir.Function) !bool {
    var changed = false;
    for (func.blocks.items) |block| {
        var buckets = std.AutoHashMap(u64, std.ArrayList(*Value)).init(temp);
        defer buckets.deinit();

        var cur = block.first;
        while (cur) |v| : (cur = v.next) {
            if (!eligible(v)) continue;

            const hash = hashDefinition(v);
            const gop = try buckets.getOrPut(hash);
            if (!gop.found_existing) {
                gop.value_ptr.* = .empty;
            }

            var duplicate: ?*Value = null;
            for (gop.value_ptr.items) |candidate| {
                if (sameDefinition(candidate, v)) {
                    duplicate = candidate;
                    break;
                }
            }

            if (duplicate) |earlier| {
                func.replaceAllUses(v, earlier);
                changed = true;
            } else {
                try gop.value_ptr.append(temp, v);
            }
        }
    }
    return changed;
}

fn eligible(v: *const Value) bool {
    if (!v.op.isPure()) return false;
    if (v.op == .param or v.op == .freeze) return false;
    if (v.secret or v.frame_state.len != 0) return false;
    return switch (v.extra) {
        .none,
        .int_const,
        .float_const,
        .cmp,
        .global,
        .extract_index,
        .insert_lane,
        .shuffle,
        .vector,
        .inrange,
        => true,
        else => false,
    };
}

fn isCommutative(op: ir.Op) bool {
    return switch (op) {
        .add, .mul, .and_, .or_, .xor => true,
        else => false,
    };
}

fn orderedOperand(v: *const Value, index: usize) *Value {
    if (v.operands.len != 2) return v.operands[index];
    if (!isCommutative(v.op)) return v.operands[index];
    const first = v.operands[0];
    const second = v.operands[1];
    if (first.id <= second.id) {
        return if (index == 0) first else second;
    }
    return if (index == 0) second else first;
}

fn mix(hash: *u64, value: u64) void {
    hash.* ^= value;
    hash.* *%= 0x100000001b3;
}

fn mixBytes(hash: *u64, bytes: []const u8) void {
    for (bytes) |byte| {
        hash.* ^= byte;
        hash.* *%= 0x100000001b3;
    }
}

fn hashDefinition(v: *const Value) u64 {
    var hash: u64 = 0xcbf29ce484222325;
    mix(&hash, @backingInt(v.op));
    mix(&hash, @intFromPtr(v.ty));
    mix(&hash, ir.flagsToBits(v.flags));
    mix(&hash, v.trap_code);
    mix(&hash, v.operands.len);

    for (v.operands, 0..) |_, index| {
        mix(&hash, orderedOperand(v, index).id);
    }

    switch (v.extra) {
        .none => mix(&hash, 1),
        .int_const => |bytes| {
            mix(&hash, 2);
            mixBytes(&hash, bytes);
        },
        .float_const => |bits| {
            mix(&hash, 3);
            mix(&hash, bits);
        },
        .cmp => |pred| {
            mix(&hash, 4);
            mix(&hash, @backingInt(pred));
        },
        .extract_index => |index| {
            mix(&hash, 5);
            mix(&hash, index);
        },
        .global => |global| {
            mix(&hash, 6);
            mix(&hash, @intFromPtr(global));
        },
        .insert_lane => |lane| {
            mix(&hash, 8);
            mix(&hash, lane);
        },
        .vector => |info| {
            mix(&hash, 10);
            mix(&hash, @backingInt(info.op));
            mix(&hash, info.imm);
        },
        .shuffle => |mask| {
            mix(&hash, 9);
            mix(&hash, mask.len);
            for (mask) |lane| mix(&hash, lane);
        },
        else => mix(&hash, 7),
    }

    return hash;
}

fn sameDefinition(a: *const Value, b: *const Value) bool {
    if (a.op != b.op) return false;
    if (a.ty != b.ty) return false;
    if (ir.flagsToBits(a.flags) != ir.flagsToBits(b.flags)) return false;
    if (a.trap_code != b.trap_code) return false;
    if (a.operands.len != b.operands.len) return false;
    if (a.secret != b.secret) return false;
    if (a.frame_state.len != b.frame_state.len) return false;

    if (!std.mem.eql(*Value, a.operands, b.operands)) {
        if (!isCommutative(a.op) or a.operands.len != 2) return false;
        if (a.operands[0] != b.operands[1] or a.operands[1] != b.operands[0]) return false;
    }

    return extraEqual(a.extra, b.extra);
}

fn extraEqual(a: ir.Extra, b: ir.Extra) bool {
    return switch (a) {
        .none => b == .none,
        .int_const => |bytes_a| switch (b) {
            .int_const => |bytes_b| std.mem.eql(u8, bytes_a, bytes_b),
            else => false,
        },
        .float_const => |bits_a| switch (b) {
            .float_const => |bits_b| bits_a == bits_b,
            else => false,
        },
        .cmp => |pred_a| switch (b) {
            .cmp => |pred_b| pred_a == pred_b,
            else => false,
        },
        .inrange => |bytes_a| switch (b) {
            .inrange => |bytes_b| bytes_a == bytes_b,
            else => false,
        },
        .extract_index => |index_a| switch (b) {
            .extract_index => |index_b| index_a == index_b,
            else => false,
        },
        .insert_lane => |lane_a| switch (b) {
            .insert_lane => |lane_b| lane_a == lane_b,
            else => false,
        },
        .vector => |info_a| switch (b) {
            .vector => |info_b| info_a.op == info_b.op and info_a.imm == info_b.imm,
            else => false,
        },
        .shuffle => |mask_a| switch (b) {
            .shuffle => |mask_b| std.mem.eql(u32, mask_a, mask_b),
            else => false,
        },
        .global => |global_a| switch (b) {
            .global => |global_b| global_a == global_b,
            else => false,
        },
        else => false,
    };
}
