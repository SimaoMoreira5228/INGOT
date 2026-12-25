const std = @import("std");
const types = @import("types.zig");
const Type = types.Type;

pub fn intConstIsCanonical(ty: *const Type, bytes: []const u8) bool {
    if (!ty.isInt()) return false;
    if (ty.bits == 0 or ty.bits > types.max_int_bits) return false;
    if (bytes.len != ty.sizeBytes()) return false;
    const used = ty.bits % 8;
    if (used == 0) return true;
    const mask: u8 = (@as(u8, 1) << @intCast(used)) - 1;
    return (bytes[bytes.len - 1] & ~mask) == 0;
}

pub fn maskIntConstBytes(ty: *const Type, bytes: []u8) void {
    if (!ty.isInt()) return;
    if (bytes.len == 0) return;
    const used = ty.bits % 8;
    if (used == 0) return;
    const mask: u8 = (@as(u8, 1) << @intCast(used)) - 1;
    bytes[bytes.len - 1] &= mask;
}

pub fn canonicalIntConst(alloc: std.mem.Allocator, ty: *const Type, input: []const u8) ![]u8 {
    if (!ty.isInt()) return error.InvalidType;
    if (ty.bits == 0 or ty.bits > types.max_int_bits) return error.InvalidType;
    const size: usize = ty.sizeBytes();
    if (input.len > size) {
        for (input[size..]) |byte| {
            if (byte != 0) return error.InvalidConstant;
        }
    }
    const out = try alloc.alloc(u8, size);
    @memset(out, 0);
    const count = @min(input.len, size);
    @memcpy(out[0..count], input[0..count]);
    maskIntConstBytes(ty, out);
    return out;
}

pub fn intConstFromI128(alloc: std.mem.Allocator, ty: *const Type, value: i128) ![]u8 {
    if (!ty.isInt()) return error.InvalidType;
    if (ty.bits == 0 or ty.bits > types.max_int_bits) return error.InvalidType;
    const size: usize = ty.sizeBytes();
    const out = try alloc.alloc(u8, size);
    @memset(out, if (value < 0) 0xff else 0);
    const raw: u128 = @bitCast(value);
    var i: usize = 0;
    while (i < size and i < 16) : (i += 1) {
        const shift: u7 = @intCast(i * 8);
        out[i] = @truncate(raw >> shift);
    }
    maskIntConstBytes(ty, out);
    return out;
}

pub fn intConstToU64(bytes: []const u8) ?u64 {
    if (bytes.len > 8) return null;
    var raw: u64 = 0;
    for (bytes, 0..) |byte, i| {
        const shift: u6 = @intCast(i * 8);
        raw |= @as(u64, byte) << shift;
    }
    return raw;
}
