const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const edit = @import("../../ir/edit.zig");
const Cursor = @import("cursor.zig").Cursor;

const Type = types.Type;
const Value = ir.Value;

pub const Error = error{Unsupported} || std.mem.Allocator.Error;

// NOTE: rewrites the vector operations x86-64 has no instruction for into one operation per lane.
pub fn run(gpa: std.mem.Allocator, module: *ir.Module) Error!bool {
    var changed = false;
    for (module.functions.items) |func| {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        var pass = Pass{ .arena = arena_state.allocator(), .func = func };
        if (try pass.rewrite()) changed = true;
    }
    return changed;
}

const Pass = struct {
    arena: std.mem.Allocator,
    func: *ir.Function,
    // NOTE: a vector of i1 has no register form, so it only exists as the list of its lanes.
    masks: std.AutoHashMapUnmanaged(*Value, []*Value) = .empty,
    forwards: std.AutoHashMapUnmanaged(*Value, *Value) = .empty,
    dead: std.ArrayList(*Value) = .empty,

    fn rewrite(self: *Pass) Error!bool {
        var work: std.ArrayList(*Value) = .empty;
        for (self.func.blocks.items) |block| {
            var next = block.first;
            while (next) |value| : (next = value.next) {
                if (needsLanes(value)) try work.append(self.arena, value);
            }
        }
        if (work.items.len == 0) return false;

        for (work.items) |value| {
            if (isMask(value.ty)) {
                _ = try self.maskLanes(value);
                continue;
            }
            const replacement = switch (value.op) {
                .extract => (try self.maskLanes(value.operands[0]))[value.extra.extract_index],
                else => try self.vector(value),
            };
            try self.forwards.put(self.arena, value, replacement);
            try self.dead.append(self.arena, value);
        }

        self.func.replaceAllUsesMapped(&self.forwards);
        try self.rejectStrayMasks();
        for (self.dead.items) |value| edit.removeInstruction(value.block.?, value);
        edit.compactValues(self.func);
        return true;
    }

    fn cursorBefore(self: *Pass, value: *Value) Cursor {
        return .{ .func = self.func, .block = value.block.?, .before = value, .loc = value.source_loc };
    }

    fn lane(self: *Pass, cursor: *Cursor, vector_value: *Value, index: u32) Error!*Value {
        const source = ir.resolve(&self.forwards, vector_value);
        return cursor.emit(.extract, source.ty.elem.?, &.{source}, .{ .extract_index = index });
    }

    fn vector(self: *Pass, value: *Value) Error!*Value {
        var cursor = self.cursorBefore(value);
        const elem = value.ty.elem.?;
        const condition: ?[]*Value = switch (value.op) {
            .select => if (isMask(value.operands[0].ty)) try self.maskLanes(value.operands[0]) else null,
            .sext, .zext => try self.maskLanes(value.operands[0]),
            else => null,
        };

        var result: ?*Value = null;
        var index: u32 = 0;
        while (index < value.ty.lanes) : (index += 1) {
            const scalar = switch (value.op) {
                .select => blk: {
                    const picked = if (condition) |lanes| lanes[index] else value.operands[0];
                    const yes = try self.lane(&cursor, value.operands[1], index);
                    const no = try self.lane(&cursor, value.operands[2], index);
                    break :blk try cursor.emit(.select, elem, &.{ picked, yes, no }, .none);
                },
                .sext, .zext => try cursor.emit(value.op, elem, &.{condition.?[index]}, .none),
                else => blk: {
                    const lhs = try self.lane(&cursor, value.operands[0], index);
                    const rhs = try self.lane(&cursor, value.operands[1], index);
                    const made = try cursor.emit(value.op, elem, &.{ lhs, rhs }, value.extra);
                    made.flags = value.flags;
                    break :blk made;
                },
            };
            result = if (result) |partial|
                try cursor.emit(.insert, value.ty, &.{ partial, scalar }, .{ .insert_lane = index })
            else
                try cursor.emit(.splat, value.ty, &.{scalar}, .none);
        }
        return result orelse error.Unsupported;
    }

    fn maskLanes(self: *Pass, value: *Value) Error![]*Value {
        if (self.masks.get(value)) |lanes| return lanes;
        switch (value.op) {
            .icmp, .fcmp, .and_, .or_, .xor, .freeze => {},
            else => return error.Unsupported,
        }

        var left: ?[]*Value = null;
        var right: ?[]*Value = null;
        if (value.op != .icmp and value.op != .fcmp) {
            left = try self.maskLanes(value.operands[0]);
            if (value.operands.len > 1) right = try self.maskLanes(value.operands[1]);
        }

        var cursor = self.cursorBefore(value);
        const elem = value.ty.elem.?;
        const lanes = try self.arena.alloc(*Value, value.ty.lanes);
        for (lanes, 0..) |*out, i| {
            const index: u32 = @intCast(i);
            if (value.op == .freeze) {
                out.* = try cursor.emit(.freeze, elem, &.{left.?[i]}, .none);
            } else if (left) |first| {
                out.* = try cursor.emit(value.op, elem, &.{ first[i], right.?[i] }, .none);
            } else {
                const lhs = try self.lane(&cursor, value.operands[0], index);
                const rhs = try self.lane(&cursor, value.operands[1], index);
                out.* = try cursor.emit(value.op, elem, &.{ lhs, rhs }, value.extra);
                out.*.flags = value.flags;
            }
        }
        try self.masks.put(self.arena, value, lanes);
        try self.dead.append(self.arena, value);
        return lanes;
    }

    // NOTE: a mask that is stored, passed on or returned has nowhere to live.
    fn rejectStrayMasks(self: *Pass) Error!void {
        var doomed: std.AutoHashMapUnmanaged(*Value, void) = .empty;
        for (self.dead.items) |value| try doomed.put(self.arena, value, {});
        for (self.func.blocks.items) |block| {
            var next = block.first;
            while (next) |value| : (next = value.next) {
                if (doomed.contains(value)) continue;
                for (value.operands) |operand| {
                    if (self.masks.contains(operand)) return error.Unsupported;
                }
            }
        }
    }
};

fn isMask(ty: *const Type) bool {
    return ty.isVector() and ty.elem.?.isInt() and ty.elem.?.bits == 1;
}

fn needsLanes(value: *const Value) bool {
    if (value.op == .extract) return value.operands.len == 1 and isMask(value.operands[0].ty);
    if (!value.ty.isVector()) return false;
    if (isMask(value.ty)) return value.op == .icmp or value.op == .fcmp;
    const bits = value.ty.elem.?.bits;
    return switch (value.op) {
        .udiv, .sdiv, .urem, .srem, .udiv_safe, .sdiv_safe, .select => true,
        .mul => bits == 8,
        // NOTE: SSE2 shifts lanes of 32 and 64 bits only as the backend emits them.
        .shl, .lshr, .ashr => bits < 32,
        .sext, .zext => isMask(value.operands[0].ty),
        else => false,
    };
}
