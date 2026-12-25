const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const edit = @import("../../ir/edit.zig");
const classify = @import("struct_classify.zig");

const Type = types.Type;
const Value = ir.Value;
const Part = classify.Part;

pub const Error = error{Unsupported} || std.mem.Allocator.Error;

pub const Cursor = struct {
    func: *ir.Function,
    block: *ir.Block,
    before: ?*Value,
    loc: ?ir.SourceLoc = null,

    pub fn emit(self: *Cursor, op: ir.Op, ty: *const Type, operands: []const *Value, extra: ir.Extra) Error!*Value {
        const value = try self.func.newValue(op, ty, operands, .{}, extra);
        value.source_loc = self.loc;
        if (self.before) |before| {
            edit.insertBefore(self.block, before, value);
        } else {
            self.func.appendInst(self.block, value) catch return error.OutOfMemory;
        }
        return value;
    }

    pub fn ctx(self: *Cursor) *ir.Context {
        return self.func.module.ctx;
    }

    pub fn intType(self: *Cursor, bytes: u32) Error!*const Type {
        return self.ctx().typeInt(@intCast(bytes * 8)) catch return error.OutOfMemory;
    }

    pub fn partType(self: *Cursor, part: Part) Error!*const Type {
        if (part.is_float) {
            return self.ctx().typeFloat(@intCast(part.bytes * 8)) catch return error.OutOfMemory;
        }
        return self.intType(if (std.math.isPowerOfTwo(part.bytes)) part.bytes else 8);
    }

    pub fn constant(self: *Cursor, ty: *const Type, number: u64) Error!*Value {
        const bytes = try self.ctx().alloc.alloc(u8, std.math.divCeil(u16, ty.bits, 8) catch unreachable);
        for (bytes, 0..) |*byte, i| {
            byte.* = @truncate(number >> @intCast(i * 8));
        }
        return self.emit(.const_int, ty, &.{}, .{ .int_const = bytes });
    }

    pub fn address(self: *Cursor, base: *Value, offset: u32) Error!*Value {
        if (offset == 0) return base;
        const index = try self.constant(try self.intType(8), offset);
        return self.emit(.ptradd, base.ty, &.{ base, index }, .none);
    }

    // NOTE: a part of 3, 5, 6 or 7 bytes is assembled from smaller accesses, so nothing past the struct is touched.
    pub fn load(self: *Cursor, base: *Value, part: Part) Error!*Value {
        const ty = try self.partType(part);
        const memory: ir.Extra = .{ .memory = .{} };
        if (part.is_float or std.math.isPowerOfTwo(part.bytes)) {
            return self.emit(.load, ty, &.{try self.address(base, part.offset)}, memory);
        }

        var result: ?*Value = null;
        var done: u32 = 0;
        while (done < part.bytes) {
            const chunk = std.math.floorPowerOfTwo(u32, part.bytes - done);
            const at = try self.address(base, part.offset + done);
            const piece = try self.emit(.load, try self.intType(chunk), &.{at}, memory);
            var wide = try self.emit(.zext, ty, &.{piece}, .none);
            if (done > 0) wide = try self.emit(.shl, ty, &.{ wide, try self.constant(ty, done * 8) }, .none);
            result = if (result) |sum| try self.emit(.or_, ty, &.{ sum, wide }, .none) else wide;
            done += chunk;
        }
        return result.?;
    }

    pub fn store(self: *Cursor, base: *Value, part: Part, value: *Value) Error!void {
        const void_ty = self.ctx().typeVoid() catch return error.OutOfMemory;
        const memory: ir.Extra = .{ .memory = .{} };
        if (part.is_float or std.math.isPowerOfTwo(part.bytes)) {
            _ = try self.emit(.store, void_ty, &.{ try self.address(base, part.offset), value }, memory);
            return;
        }

        var done: u32 = 0;
        while (done < part.bytes) {
            const chunk = std.math.floorPowerOfTwo(u32, part.bytes - done);
            var piece = value;
            if (done > 0) {
                piece = try self.emit(.lshr, value.ty, &.{ value, try self.constant(value.ty, done * 8) }, .none);
            }
            piece = try self.emit(.trunc, try self.intType(chunk), &.{piece}, .none);
            _ = try self.emit(.store, void_ty, &.{ try self.address(base, part.offset + done), piece }, memory);
            done += chunk;
        }
    }

    pub fn copy(self: *Cursor, destination: *Value, source: *Value, size: u32) Error!void {
        var offset: u32 = 0;
        while (offset < size) : (offset += 8) {
            const part = Part{ .offset = offset, .bytes = @min(8, size - offset), .is_float = false };
            try self.store(destination, part, try self.load(source, part));
        }
    }
};
