const std = @import("std");
const ir = @import("mod.zig");
const types = @import("types.zig");

const Type = types.Type;

fn mulAddSmall(bytes: []u8, base: u64, add: u64) error{InvalidNumber}!void {
    var carry: u64 = add;
    for (bytes) |*byte| {
        const value: u64 = @as(u64, byte.*) * base + carry;
        byte.* = @truncate(value);
        carry = value >> 8;
    }
    if (carry != 0) return error.InvalidNumber;
}

fn highBitsFromZero(bytes: []const u8, bit_index: u32) bool {
    const byte_index: usize = @intCast(bit_index / 8);
    const bit: u3 = @intCast(bit_index % 8);
    if (byte_index >= bytes.len) return true;
    const low_mask: u8 = if (bit == 0) 0 else (@as(u8, 1) << bit) - 1;
    if ((bytes[byte_index] & ~low_mask) != 0) return false;
    for (bytes[byte_index + 1 ..]) |byte| {
        if (byte != 0) return false;
    }
    return true;
}

fn equalsPow2(bytes: []const u8, bit_index: u32) bool {
    const byte_index: usize = @intCast(bit_index / 8);
    const bit: u3 = @intCast(bit_index % 8);
    if (byte_index >= bytes.len) return false;
    for (bytes[byte_index + 1 ..]) |byte| {
        if (byte != 0) return false;
    }
    if (bytes[byte_index] != (@as(u8, 1) << bit)) return false;
    for (bytes[0..byte_index]) |byte| {
        if (byte != 0) return false;
    }
    return true;
}

pub fn parseIntBytes(alloc: std.mem.Allocator, ty: *const Type, text: []const u8) ![]u8 {
    if (!ty.isInt()) return error.InvalidType;
    if (ty.bits == 0 or ty.bits > types.max_int_bits) return error.InvalidType;
    if (text.len == 0) return error.InvalidNumber;

    var s = text;
    var negative = false;
    if (s[0] == '-') {
        negative = true;
        s = s[1..];
    } else if (s[0] == '+') {
        s = s[1..];
    }
    if (s.len == 0) return error.InvalidNumber;

    var base: u64 = 10;
    var digits_per_group: usize = 9;
    if (s.len >= 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'X')) {
        base = 16;
        digits_per_group = 8;
        s = s[2..];
    }
    if (s.len == 0) return error.InvalidNumber;

    const size: usize = ty.sizeBytes();
    const work = try alloc.alloc(u8, size + 1);
    defer alloc.free(work);
    @memset(work, 0);

    var pos: usize = 0;
    while (pos < s.len) {
        const group_len = @min(digits_per_group, s.len - pos);
        var add: u64 = 0;
        var group_base: u64 = 1;
        for (s[pos .. pos + group_len]) |c| {
            var digit: u64 = undefined;
            if (c >= '0' and c <= '9') {
                digit = c - '0';
            } else if (base == 16 and c >= 'a' and c <= 'f') {
                digit = c - 'a' + 10;
            } else if (base == 16 and c >= 'A' and c <= 'F') {
                digit = c - 'A' + 10;
            } else {
                return error.InvalidNumber;
            }
            add = add * base + digit;
            group_base *= base;
        }
        try mulAddSmall(work, group_base, add);
        pos += group_len;
    }

    const bits: u32 = ty.bits;
    if (!highBitsFromZero(work, bits)) {
        if (!negative or !equalsPow2(work, bits)) return error.InvalidNumber;
    }

    const out = try alloc.alloc(u8, size);
    @memcpy(out, work[0..size]);
    if (negative) {
        var carry: u16 = 1;
        for (out) |*byte| {
            const inv: u8 = ~byte.*;
            const sum: u16 = @as(u16, inv) + carry;
            byte.* = @truncate(sum);
            carry = sum >> 8;
        }
    }
    ir.maskIntConstBytes(ty, out);
    return out;
}

fn formatChunks(alloc: std.mem.Allocator, chunks: []const u32, negative: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (negative) try out.append(alloc, '-');

    const last = chunks.len - 1;
    try out.print(alloc, "{d}", .{chunks[last]});
    var index = last;
    while (index > 0) {
        index -= 1;
        var buf: [16]u8 = undefined;
        const part = try std.fmt.bufPrint(&buf, "{d}", .{chunks[index]});
        var pad = 9 - part.len;
        while (pad > 0) : (pad -= 1) {
            try out.append(alloc, '0');
        }
        try out.appendSlice(alloc, part);
    }
    return try out.toOwnedSlice(alloc);
}

pub fn formatIntDecimal(alloc: std.mem.Allocator, ty: *const Type, bytes: []const u8) ![]u8 {
    if (!ty.isInt()) return error.InvalidType;
    if (ty.bits == 0 or ty.bits > types.max_int_bits) return error.InvalidType;
    if (bytes.len != ty.sizeBytes()) return error.InvalidConstant;

    if (ty.bits == 1) {
        return alloc.dupe(u8, if ((bytes[0] & 1) != 0) "1" else "0");
    }

    const sign_byte: usize = (ty.bits - 1) / 8;
    const sign_bit: u3 = @intCast((ty.bits - 1) % 8);
    const negative = (bytes[sign_byte] & (@as(u8, 1) << sign_bit)) != 0;

    const mag = try alloc.alloc(u8, bytes.len);
    defer alloc.free(mag);
    if (!negative) {
        @memcpy(mag, bytes);
    } else {
        var carry: u16 = 1;
        for (bytes, 0..) |byte, i| {
            const inv: u8 = ~byte;
            const sum: u16 = @as(u16, inv) + carry;
            mag[i] = @truncate(sum);
            carry = sum >> 8;
        }
        ir.maskIntConstBytes(ty, mag);
    }

    var len = mag.len;
    while (len > 0 and mag[len - 1] == 0) len -= 1;
    if (len == 0) return alloc.dupe(u8, "0");

    var chunks: std.ArrayList(u32) = .empty;
    defer chunks.deinit(alloc);
    while (len > 0) {
        var rem: u32 = 0;
        var i = len;
        while (i > 0) {
            i -= 1;
            const cur: u64 = (@as(u64, rem) << 8) | mag[i];
            mag[i] = @intCast(cur / 1_000_000_000);
            rem = @intCast(cur % 1_000_000_000);
        }
        try chunks.append(alloc, rem);
        while (len > 0 and mag[len - 1] == 0) len -= 1;
    }
    return formatChunks(alloc, chunks.items, negative);
}
