const std = @import("std");
const ir = @import("mod.zig");
const types = @import("types.zig");

const Type = types.Type;

pub fn allZero(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (byte != 0) return false;
    }
    return true;
}

pub fn isOne(bytes: []const u8) bool {
    if (bytes.len == 0) return false;
    if (bytes[0] != 1) return false;
    for (bytes[1..]) |byte| {
        if (byte != 0) return false;
    }
    return true;
}

pub fn pow2Log2(ty: *const Type, bytes: []const u8) ?u32 {
    var found: ?u32 = null;
    for (bytes, 0..) |byte, index| {
        if (byte == 0) continue;
        if ((byte & (byte - 1)) != 0) return null;
        if (found != null) return null;
        const trailing: u32 = @intCast(@ctz(byte));
        found = @as(u32, @intCast(index)) * 8 + trailing;
    }
    const bit_index = found orelse return null;
    if (bit_index >= ty.bits) return null;
    return bit_index;
}

pub fn subOne(alloc: std.mem.Allocator, ty: *const Type, bytes: []const u8) ![]u8 {
    const out = try alloc.dupe(u8, bytes);
    var index: usize = 0;
    while (index < out.len and out[index] == 0) : (index += 1) {
        out[index] = 0xff;
    }
    if (index < out.len) out[index] -= 1;
    ir.maskIntConstBytes(ty, out);
    return out;
}

pub fn addMod(
    alloc: std.mem.Allocator,
    ty: *const Type,
    a: []const u8,
    b: []const u8,
) ![]u8 {
    if (a.len != b.len or a.len != ty.sizeBytes()) unreachable;
    const out = try alloc.alloc(u8, a.len);
    var carry: u16 = 0;
    for (out, a, b) |*dst, av, bv| {
        const sum: u16 = @as(u16, av) + @as(u16, bv) + carry;
        dst.* = @truncate(sum);
        carry = sum >> 8;
    }
    ir.maskIntConstBytes(ty, out);
    return out;
}

pub fn subMod(
    alloc: std.mem.Allocator,
    ty: *const Type,
    a: []const u8,
    b: []const u8,
) ![]u8 {
    if (a.len != b.len or a.len != ty.sizeBytes()) unreachable;
    const out = try alloc.alloc(u8, a.len);
    var borrow: u16 = 0;
    for (out, a, b) |*dst, av, bv| {
        const subtrahend: u16 = @as(u16, bv) + borrow;
        if (@as(u16, av) >= subtrahend) {
            dst.* = @truncate(@as(u16, av) - subtrahend);
            borrow = 0;
        } else {
            dst.* = @truncate(@as(u16, av) + 256 - subtrahend);
            borrow = 1;
        }
    }
    ir.maskIntConstBytes(ty, out);
    return out;
}

pub fn mulMod(
    alloc: std.mem.Allocator,
    ty: *const Type,
    a: []const u8,
    b: []const u8,
) ![]u8 {
    if (a.len != b.len or a.len != ty.sizeBytes()) unreachable;
    const out = try alloc.alloc(u8, a.len);
    if (a.len <= 16) {
        const product = loadU128(a) *% loadU128(b);
        storeU128(out, product);
        ir.maskIntConstBytes(ty, out);
        return out;
    }

    @memset(out, 0);
    for (a, 0..) |av, i| {
        if (av == 0) continue;
        var carry: u32 = 0;
        var j: usize = 0;
        while (j < b.len and i + j < out.len) : (j += 1) {
            const cur: u32 = @as(u32, out[i + j]) + @as(u32, av) * @as(u32, b[j]) + carry;
            out[i + j] = @truncate(cur);
            carry = cur >> 8;
        }
        var k = i + j;
        while (carry != 0 and k < out.len) : (k += 1) {
            const cur: u32 = @as(u32, out[k]) + carry;
            out[k] = @truncate(cur);
            carry = cur >> 8;
        }
    }
    ir.maskIntConstBytes(ty, out);
    return out;
}

pub fn compareUnsigned(a: []const u8, b: []const u8) std.math.Order {
    var index = @min(a.len, b.len);
    while (index > 0) {
        index -= 1;
        const av: u8 = if (index < a.len) a[index] else 0;
        const bv: u8 = if (index < b.len) b[index] else 0;
        if (av < bv) return .lt;
        if (av > bv) return .gt;
    }
    return .eq;
}

pub fn compareSigned(ty: *const Type, a: []const u8, b: []const u8) std.math.Order {
    const a_negative = isNegative(ty, a);
    const b_negative = isNegative(ty, b);
    if (a_negative != b_negative) return if (a_negative) .lt else .gt;
    return compareUnsigned(a, b);
}

fn isNegative(ty: *const Type, bytes: []const u8) bool {
    if (ty.bits == 0) return false;
    const bit_index: u32 = @as(u32, ty.bits) - 1;
    const byte_index: usize = @intCast(bit_index / 8);
    if (byte_index >= bytes.len) return false;
    const bit: u3 = @intCast(bit_index % 8);
    return (bytes[byte_index] & (@as(u8, 1) << bit)) != 0;
}

fn loadU128(bytes: []const u8) u128 {
    var value: u128 = 0;
    var index = @min(bytes.len, 16);
    while (index > 0) {
        index -= 1;
        value = (value << 8) | bytes[index];
    }
    return value;
}

fn storeU128(out: []u8, value: u128) void {
    var remaining = value;
    for (out) |*byte| {
        byte.* = @truncate(remaining);
        remaining >>= 8;
    }
}
