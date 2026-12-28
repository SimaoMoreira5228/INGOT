const std = @import("std");
const ir = @import("../mod.zig");
const types = @import("../types.zig");

pub const magic = [_]u8{ 'I', 'G', 'B', 0 };
pub const version: u32 = 30;
pub const max_type_depth: usize = 64;
pub const max_tuple_elems: u32 = 1024;

pub const Writer = struct {
    gpa: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator) Writer {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Writer) void {
        self.buf.deinit(self.gpa);
    }

    pub fn toOwnedSlice(self: *Writer) ![]u8 {
        return self.buf.toOwnedSlice(self.gpa);
    }

    pub fn writeBytes(self: *Writer, bytes: []const u8) !void {
        try self.buf.appendSlice(self.gpa, bytes);
    }

    pub fn writeU8(self: *Writer, value: u8) !void {
        try self.buf.append(self.gpa, value);
    }

    pub fn writeU16(self: *Writer, value: u16) !void {
        var buf: [2]u8 = undefined;
        std.mem.writeInt(u16, &buf, value, .little);
        try self.writeBytes(&buf);
    }

    pub fn writeU32(self: *Writer, value: u32) !void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, value, .little);
        try self.writeBytes(&buf);
    }

    pub fn writeU64(self: *Writer, value: u64) !void {
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, value, .little);
        try self.writeBytes(&buf);
    }

    pub fn writeU128(self: *Writer, value: u128) !void {
        var buf: [16]u8 = undefined;
        std.mem.writeInt(u128, &buf, value, .little);
        try self.writeBytes(&buf);
    }

    pub fn writeI128(self: *Writer, value: i128) !void {
        try self.writeU128(@bitCast(value));
    }

    pub fn writeCount(self: *Writer, count: usize) !void {
        if (count > std.math.maxInt(u32)) return error.ModuleTooLarge;
        try self.writeU32(@intCast(count));
    }

    pub fn writeString(self: *Writer, text: []const u8) !void {
        try self.writeCount(text.len);
        try self.writeBytes(text);
    }

    pub fn writeOptionalString(self: *Writer, text: ?[]const u8) !void {
        if (text) |value| {
            try self.writeU8(1);
            try self.writeString(value);
        } else {
            try self.writeU8(0);
        }
    }

    pub fn writeBool(self: *Writer, value: bool) !void {
        try self.writeU8(if (value) 1 else 0);
    }

    pub fn beginSection(self: *Writer) !usize {
        const pos = self.buf.items.len;
        try self.writeU32(0);
        return pos;
    }

    pub fn endSection(self: *Writer, pos: usize) !void {
        const length = self.buf.items.len - pos - 4;
        if (length > std.math.maxInt(u32)) return error.ModuleTooLarge;
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, @intCast(length), .little);
        @memcpy(self.buf.items[pos .. pos + 4], &buf);
    }

    pub fn writeType(self: *Writer, ty: *const types.Type, depth: usize) !void {
        if (depth > max_type_depth) return error.TypeTooDeep;
        try self.writeU8(@backingInt(ty.kind));
        try self.writeU16(ty.bits);
        try self.writeU32(ty.lanes);
        try self.writeBool(ty.scalable);
        try self.writeU32(ty.address_space);
        if (ty.kind == .vector) {
            const elem = ty.elem orelse return error.InvalidType;
            try self.writeType(elem, depth + 1);
        } else if (ty.kind == .tuple) {
            try self.writeCount(ty.elems.len);
            for (ty.elems) |elem| {
                try self.writeType(elem, depth + 1);
            }
        }
    }
};

pub const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn init(bytes: []const u8) Reader {
        return .{ .bytes = bytes };
    }

    pub fn remaining(self: *const Reader) usize {
        return self.bytes.len - self.pos;
    }

    pub fn atEnd(self: *const Reader) bool {
        return self.pos == self.bytes.len;
    }

    pub fn expectEnd(self: *Reader) !void {
        if (!self.atEnd()) return error.TrailingData;
    }

    pub fn readBytes(self: *Reader, count: usize) ![]const u8 {
        if (count > self.remaining()) return error.UnexpectedEof;
        const out = self.bytes[self.pos .. self.pos + count];
        self.pos += count;
        return out;
    }

    pub fn readU8(self: *Reader) !u8 {
        const bytes = try self.readBytes(1);
        return bytes[0];
    }

    pub fn readU16(self: *Reader) !u16 {
        const bytes = try self.readBytes(2);
        var buf: [2]u8 = undefined;
        @memcpy(&buf, bytes);
        return std.mem.readInt(u16, &buf, .little);
    }

    pub fn readU32(self: *Reader) !u32 {
        const bytes = try self.readBytes(4);
        var buf: [4]u8 = undefined;
        @memcpy(&buf, bytes);
        return std.mem.readInt(u32, &buf, .little);
    }

    pub fn readU64(self: *Reader) !u64 {
        const bytes = try self.readBytes(8);
        var buf: [8]u8 = undefined;
        @memcpy(&buf, bytes);
        return std.mem.readInt(u64, &buf, .little);
    }

    pub fn readU128(self: *Reader) !u128 {
        const bytes = try self.readBytes(16);
        var buf: [16]u8 = undefined;
        @memcpy(&buf, bytes);
        return std.mem.readInt(u128, &buf, .little);
    }

    pub fn readString(self: *Reader) ![]const u8 {
        const length = try self.readU32();
        return self.readBytes(length);
    }

    pub fn readOptionalString(self: *Reader) !?[]const u8 {
        const tag = try self.readU8();
        return switch (tag) {
            0 => null,
            1 => try self.readString(),
            else => error.InvalidOptionalTag,
        };
    }

    pub fn readBool(self: *Reader) !bool {
        const value = try self.readU8();
        return switch (value) {
            0 => false,
            1 => true,
            else => error.InvalidBool,
        };
    }

    pub fn readSection(self: *Reader) !Reader {
        const length = try self.readU32();
        const bytes = try self.readBytes(length);
        return .{ .bytes = bytes };
    }

    pub fn readCount(self: *Reader, min_item_bytes: usize) !u32 {
        const count = try self.readU32();
        const min_bytes = if (min_item_bytes == 0) 1 else min_item_bytes;
        if (@as(usize, count) > self.remaining() / min_bytes) return error.CountExceedsInput;
        return count;
    }
};

pub fn readType(reader: *Reader, ctx: *ir.Context, depth: usize) !*const types.Type {
    if (depth > max_type_depth) return error.TypeTooDeep;

    const kind_tag = try reader.readU8();
    if (kind_tag > @backingInt(types.Type.Kind.x87)) return error.InvalidTypeTag;
    const kind: types.Type.Kind = @fromBackingInt(@intCast(kind_tag));
    const bits = try reader.readU16();
    const lanes = try reader.readU32();
    const scalable = try reader.readBool();
    const address_space = try reader.readU32();

    var elem: ?*const types.Type = null;
    switch (kind) {
        .void => {},
        .int, .float => {
            if (bits == 0 or bits > types.max_int_bits) return error.InvalidType;
        },
        .bf16 => {
            if (bits != 16) return error.InvalidType;
        },
        .ptr, .ref => {},
        .x87 => {
            if (bits != 80) return error.InvalidType;
        },
        .vector => {
            if (lanes == 0) return error.InvalidType;
            const element = try readType(reader, ctx, depth + 1);
            if (element.kind == .void or element.kind == .vector or element.kind == .tuple or element.kind == .x87) {
                return error.InvalidType;
            }
            elem = element;
        },
        .tuple => {
            const count = try reader.readCount(12);
            if (count == 0 or count > max_tuple_elems) return error.InvalidType;
            const elems = try ctx.alloc.alloc(*const types.Type, @as(usize, count));
            for (elems) |*slot| {
                const element = try readType(reader, ctx, depth + 1);
                if (element.kind == .void or element.kind == .tuple) return error.InvalidType;
                slot.* = element;
            }
            return ctx.typeTuple(elems);
        },
    }

    return ctx.internType(.{
        .kind = kind,
        .bits = bits,
        .lanes = lanes,
        .scalable = scalable,
        .address_space = address_space,
        .elem = elem,
    });
}
