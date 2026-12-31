const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");
const Cursor = @import("../legalize/cursor.zig").Cursor;

const Value = ir.Value;
const Type = ir.Type;
const Function = ir.Function;

// NOTE: one slot inside the range of a wider access; a vector slot is taken lane by lane.
pub const Piece = struct {
    address: *Value,
    ty: *const Type,
    shift: u64,
    alignment: u32,
};

pub fn splittable(ty: *const Type) bool {
    return switch (ty.kind) {
        .int, .ptr, .float => switch (ty.totalBits()) {
            8, 16, 32, 64 => true,
            else => false,
        },
        else => false,
    };
}

pub fn store(func: *Function, access: *Value, pieces: []const Piece) !void {
    var builder = try Builder.init(func, access);
    const bits = try builder.cast(access.operands[1], builder.whole);

    for (pieces) |piece| {
        if (!piece.ty.isVector()) {
            const part = try builder.extractBits(bits, piece.shift, piece.ty);
            try builder.write(piece, part);
            continue;
        }
        var vector = try builder.read(piece);
        for (0..piece.ty.lanes) |lane| {
            const elem = piece.ty.elem.?;
            const part = try builder.extractBits(bits, piece.shift + lane * elem.totalBits(), elem);
            vector = try builder.cursor.emit(.insert, piece.ty, &.{ vector, part }, .{ .insert_lane = @intCast(lane) });
        }
        try builder.write(piece, vector);
    }
    edit.removeInstruction(access.block.?, access);
}

pub fn load(func: *Function, access: *Value, pieces: []const Piece) !void {
    var builder = try Builder.init(func, access);
    var result: ?*Value = null;

    for (pieces) |piece| {
        const held = try builder.read(piece);
        if (!piece.ty.isVector()) {
            result = try builder.merge(result, held, piece.shift);
            continue;
        }
        const elem = piece.ty.elem.?;
        for (0..piece.ty.lanes) |lane| {
            const taken = try builder.cursor.emit(.extract, elem, &.{held}, .{ .extract_index = @intCast(lane) });
            result = try builder.merge(result, taken, piece.shift + lane * elem.totalBits());
        }
    }

    access.op = .bitcast;
    access.operands = try func.module.ctx.alloc.dupe(*Value, &.{result.?});
    access.extra = .none;
    access.flags = .{};
}

const Builder = struct {
    cursor: Cursor,
    whole: *const Type,

    fn init(func: *Function, access: *Value) !Builder {
        const accessed = if (access.op == .load) access.ty else access.operands[1].ty;
        var cursor = Cursor{ .func = func, .block = access.block.?, .before = access, .loc = access.source_loc };
        const whole = try cursor.intType(@intCast(accessed.sizeBytes()));
        return .{ .cursor = cursor, .whole = whole };
    }

    fn cast(self: *Builder, value: *Value, ty: *const Type) !*Value {
        if (value.ty.eql(ty)) return value;
        return self.cursor.emit(.bitcast, ty, &.{value}, .none);
    }

    fn read(self: *Builder, piece: Piece) !*Value {
        const memory: ir.Extra = .{ .memory = .{ .alignment = piece.alignment } };
        return self.cursor.emit(.load, piece.ty, &.{piece.address}, memory);
    }

    fn write(self: *Builder, piece: Piece, value: *Value) !void {
        const memory: ir.Extra = .{ .memory = .{ .alignment = piece.alignment } };
        const void_ty = self.cursor.ctx().typeVoid() catch return error.OutOfMemory;
        _ = try self.cursor.emit(.store, void_ty, &.{ piece.address, value }, memory);
    }

    fn extractBits(self: *Builder, bits: *Value, shift: u64, ty: *const Type) !*Value {
        var part = bits;
        if (shift != 0) {
            const amount = try self.cursor.constant(self.whole, shift);
            part = try self.cursor.emit(.lshr, self.whole, &.{ part, amount }, .none);
        }
        const narrow = try self.cursor.intType(@intCast(ty.sizeBytes()));
        if (narrow.bits != self.whole.bits) part = try self.cursor.emit(.trunc, narrow, &.{part}, .none);
        return self.cast(part, ty);
    }

    fn merge(self: *Builder, sum: ?*Value, value: *Value, shift: u64) !*Value {
        var part = try self.cast(value, try self.cursor.intType(@intCast(value.ty.sizeBytes())));
        if (part.ty.bits != self.whole.bits) part = try self.cursor.emit(.zext, self.whole, &.{part}, .none);
        if (shift != 0) {
            const amount = try self.cursor.constant(self.whole, shift);
            part = try self.cursor.emit(.shl, self.whole, &.{ part, amount }, .none);
        }
        const before = sum orelse return part;
        return self.cursor.emit(.or_, self.whole, &.{ before, part }, .none);
    }
};
