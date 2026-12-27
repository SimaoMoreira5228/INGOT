const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const edit = @import("../../ir/edit.zig");
const Cursor = @import("cursor.zig").Cursor;

const Type = types.Type;
const Value = ir.Value;

pub const Error = error{Unsupported} || std.mem.Allocator.Error;

// NOTE: rewrites the vector operations x86-64 has no instruction for into one operation per lane. An integer
// comparison has one: it stays a vector, as an `eq` or `sgt` whose only users are the `sext` that names its
// all-ones lanes, or a `bitcast` that gathers their sign bits.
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
    // NOTE: a mask as a vector of integers as wide as the lanes compared, or null where it has to be lanes.
    wides: std.AutoHashMapUnmanaged(*Value, ?*Value) = .empty,
    forwards: std.AutoHashMapUnmanaged(*Value, *Value) = .empty,
    dead: std.AutoArrayHashMapUnmanaged(*Value, void) = .empty,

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
                if (try self.wideMask(value) == null) _ = try self.maskLanes(value);
                continue;
            }
            const replacement = try self.wideUse(value) orelse switch (value.op) {
                .extract => (try self.maskLanes(value.operands[0]))[value.extra.extract_index],
                .bitcast => try self.gather(value),
                else => try self.vector(value),
            };
            try self.forwards.put(self.arena, value, replacement);
            try self.dead.put(self.arena, value, {});
        }

        self.func.replaceAllUsesMapped(&self.forwards);
        try self.rejectStrayMasks();
        for (self.dead.keys()) |value| edit.removeInstruction(value.block.?, value);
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

    fn splatOf(cursor: *Cursor, ty: *const Type, number: u64) Error!*Value {
        const scalar = try cursor.constant(ty.elem.?, number);
        return cursor.emit(.splat, ty, &.{scalar}, .none);
    }

    // NOTE: an operand that may itself have been replaced.
    fn current(self: *Pass, value: *Value) *Value {
        return ir.resolve(&self.forwards, value);
    }

    fn wideMask(self: *Pass, value: *Value) Error!?*Value {
        if (self.wides.get(value)) |made| return made;
        const made: ?*Value = switch (value.op) {
            .icmp => try self.wideCompare(value),
            .and_, .or_, .xor => blk: {
                const left = try self.wideMask(value.operands[0]) orelse break :blk null;
                const right = try self.wideMask(value.operands[1]) orelse break :blk null;
                if (left.ty != right.ty) break :blk null;
                var cursor = self.cursorBefore(value);
                break :blk try cursor.emit(value.op, left.ty, &.{ left, right }, .none);
            },
            .freeze => blk: {
                const source = try self.wideMask(value.operands[0]) orelse break :blk null;
                var cursor = self.cursorBefore(value);
                break :blk try cursor.emit(.freeze, source.ty, &.{source}, .none);
            },
            else => null,
        };
        try self.wides.put(self.arena, value, made);
        if (made != null) try self.dead.put(self.arena, value, {});
        return made;
    }

    // NOTE: the instructions compare for equality and signed order only. Other predicates swap the operands
    // or invert the result, and an unsigned order is the signed one of both sides with their top bits flipped.
    fn wideCompare(self: *Pass, value: *Value) Error!?*Value {
        const operand_ty = value.operands[0].ty;
        const elem = operand_ty.elem.?;
        if (!elem.isInt() or (elem.bits != 8 and elem.bits != 16 and elem.bits != 32)) return null;
        if (operand_ty.totalBits() != 128) return null;
        const pred = switch (value.extra) {
            .cmp => |p| p,
            else => return null,
        };

        var cursor = self.cursorBefore(value);
        var a = self.current(value.operands[0]);
        var b = self.current(value.operands[1]);
        switch (pred) {
            .ult, .ule, .ugt, .uge => {
                const bias = try splatOf(&cursor, operand_ty, @as(u64, 1) << @intCast(elem.bits - 1));
                a = try cursor.emit(.xor, operand_ty, &.{ a, bias }, .none);
                b = try cursor.emit(.xor, operand_ty, &.{ b, bias }, .none);
            },
            .eq, .ne, .slt, .sle, .sgt, .sge => {},
            else => return null,
        }
        const equality = pred == .eq or pred == .ne;
        switch (pred) {
            .slt, .ult, .sge, .uge => std.mem.swap(*Value, &a, &b),
            else => {},
        }
        const compare = try cursor.emit(.icmp, value.ty, &.{ a, b }, .{ .cmp = if (equality) .eq else .sgt });
        var wide = try cursor.emit(.sext, operand_ty, &.{compare}, .none);
        switch (pred) {
            .ne, .sle, .ule, .sge, .uge => {
                const ones = try splatOf(&cursor, operand_ty, std.math.maxInt(u64));
                wide = try cursor.emit(.xor, operand_ty, &.{ wide, ones }, .none);
            },
            else => {},
        }
        return wide;
    }

    // NOTE: what a user of a mask becomes when the mask is wide, or null when it has to go lane by lane.
    fn wideUse(self: *Pass, value: *Value) Error!?*Value {
        const source = switch (value.op) {
            .extract, .sext, .zext, .bitcast, .select => value.operands[0],
            else => return null,
        };
        if (!isMask(source.ty)) return null;
        // NOTE: the lanes below zero are the sign bits, which gathering reads without a comparison.
        if (value.op == .bitcast) {
            if (signSource(source)) |lanes| {
                var cursor = self.cursorBefore(value);
                return try gatherSigns(&cursor, source.ty, self.current(lanes), value.ty);
            }
        }
        const wide = try self.wideMask(source) orelse return null;
        var cursor = self.cursorBefore(value);
        switch (value.op) {
            .extract => {
                const lane_value = try cursor.emit(.extract, wide.ty.elem.?, &.{wide}, value.extra);
                return try cursor.emit(.trunc, value.ty, &.{lane_value}, .none);
            },
            .bitcast => return try gatherSigns(&cursor, source.ty, wide, value.ty),
            .sext => return if (value.ty == wide.ty) wide else null,
            .zext => {
                if (value.ty != wide.ty) return null;
                const one = try splatOf(&cursor, wide.ty, 1);
                return try cursor.emit(.and_, wide.ty, &.{ wide, one }, .none);
            },
            .select => {
                if (value.ty != wide.ty) return null;
                const yes = self.current(value.operands[1]);
                const no = self.current(value.operands[2]);
                const differ = try cursor.emit(.xor, wide.ty, &.{ yes, no }, .none);
                const chosen = try cursor.emit(.and_, wide.ty, &.{ differ, wide }, .none);
                return try cursor.emit(.xor, wide.ty, &.{ no, chosen }, .none);
            },
            else => unreachable,
        }
    }

    fn gatherSigns(cursor: *Cursor, mask_ty: *const Type, lanes: *Value, ty: *const Type) Error!*Value {
        const zero = try splatOf(cursor, lanes.ty, 0);
        const signs = try cursor.emit(.icmp, mask_ty, &.{ zero, lanes }, .{ .cmp = .sgt });
        if (ty.bits >= 8) return cursor.emit(.bitcast, ty, &.{signs}, .none);
        // NOTE: there is no narrower register than a byte to gather into.
        const whole = try cursor.emit(.bitcast, try cursor.intType(1), &.{signs}, .none);
        return cursor.emit(.trunc, ty, &.{whole}, .none);
    }

    // NOTE: `x` for a mask that is `x < 0` in lanes that can be gathered.
    fn signSource(mask: *const Value) ?*Value {
        if (mask.op != .icmp or mask.extra != .cmp) return null;
        const x = switch (mask.extra.cmp) {
            .slt => if (isZero(mask.operands[1])) mask.operands[0] else return null,
            .sgt => if (isZero(mask.operands[0])) mask.operands[1] else return null,
            else => return null,
        };
        const elem = x.ty.elem.?;
        if (!elem.isInt() or (elem.bits != 8 and elem.bits != 16 and elem.bits != 32)) return null;
        return if (x.ty.totalBits() == 128) x else null;
    }

    fn isZero(value: *const Value) bool {
        if (value.op != .splat or value.operands[0].op != .const_int) return false;
        return switch (value.operands[0].extra) {
            .int_const => |bytes| std.mem.allEqual(u8, bytes, 0),
            else => false,
        };
    }

    // NOTE: the lanes of a mask that has no wide form, put together one bit each.
    fn gather(self: *Pass, value: *Value) Error!*Value {
        const lanes = try self.maskLanes(value.operands[0]);
        var cursor = self.cursorBefore(value);
        var result = try cursor.constant(value.ty, 0);
        for (lanes, 0..) |bit, index| {
            var placed = try cursor.emit(.zext, value.ty, &.{bit}, .none);
            if (index != 0) placed = try cursor.emit(.shl, value.ty, &.{ placed, try cursor.constant(value.ty, index) }, .none);
            result = try cursor.emit(.or_, value.ty, &.{ result, placed }, .none);
        }
        return result;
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
        try self.dead.put(self.arena, value, {});
        return lanes;
    }

    // NOTE: a mask that is stored, passed on or returned has nowhere to live.
    fn rejectStrayMasks(self: *Pass) Error!void {
        for (self.func.blocks.items) |block| {
            var next = block.first;
            while (next) |value| : (next = value.next) {
                if (self.dead.contains(value)) continue;
                for (value.operands) |operand| {
                    if (self.dead.contains(operand) and isMask(operand.ty)) return error.Unsupported;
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
    if (value.op == .bitcast) return isMask(value.operands[0].ty) and !value.ty.isVector();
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
