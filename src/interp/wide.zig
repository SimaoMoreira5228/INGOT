const std = @import("std");
const ir = @import("../ir/mod.zig");
const types = @import("../ir/types.zig");
const bigint = @import("../ir/bigint.zig");
const value = @import("value.zig");
const memory_mod = @import("memory.zig");

const Type = types.Type;
const Result = value.Result;
const Error = value.Error;

pub fn isWideInt(ty: *const Type) bool {
    return ty.isInt() and ty.bits > 128;
}

pub fn limbCount(bits: u32) usize {
    return (@as(usize, bits) + 63) / 64;
}

pub fn maskLimbs(limbs: []u64, bits: u32) void {
    if (limbs.len == 0) return;
    const rem: u6 = @intCast(bits % 64);
    if (rem != 0) {
        const mask: u64 = (@as(u64, 1) << rem) - 1;
        limbs[limbs.len - 1] &= mask;
    }
}

pub fn getBit(limbs: []const u64, bit_index: u32) bool {
    const index: usize = bit_index / 64;
    if (index >= limbs.len) return false;
    const shift: u6 = @intCast(bit_index % 64);
    return (limbs[index] & (@as(u64, 1) << shift)) != 0;
}

pub fn setBit(limbs: []u64, bit_index: u32) void {
    const index: usize = bit_index / 64;
    const shift: u6 = @intCast(bit_index % 64);
    limbs[index] |= @as(u64, 1) << shift;
}

pub fn anyBitsFrom(limbs: []const u64, start_bit: u32) bool {
    const index: usize = start_bit / 64;
    if (index >= limbs.len) return false;
    const offset: u6 = @intCast(start_bit % 64);
    const mask: u64 = (~@as(u64, 0)) << offset;
    if ((limbs[index] & mask) != 0) return true;
    for (limbs[index + 1 ..]) |limb| {
        if (limb != 0) return true;
    }
    return false;
}

pub fn anyBitsBelow(limbs: []const u64, count: u32) bool {
    if (count == 0) return false;
    const full: usize = count / 64;
    const rem: u6 = @intCast(count % 64);
    const full_clamped = @min(full, limbs.len);
    for (limbs[0..full_clamped]) |limb| {
        if (limb != 0) return true;
    }
    if (rem != 0 and full < limbs.len) {
        const mask: u64 = (@as(u64, 1) << rem) - 1;
        if ((limbs[full] & mask) != 0) return true;
    }
    return false;
}

pub fn isZero(limbs: []const u64) bool {
    for (limbs) |limb| {
        if (limb != 0) return false;
    }
    return true;
}

pub fn cmpUnsigned(a: []const u64, b: []const u64) i8 {
    var i = @max(a.len, b.len);
    while (i > 0) {
        i -= 1;
        const av = if (i < a.len) a[i] else 0;
        const bv = if (i < b.len) b[i] else 0;
        if (av < bv) return -1;
        if (av > bv) return 1;
    }
    return 0;
}

pub fn signedAddOverflow(a: []const u64, b: []const u64, res: []const u64, width: u32) bool {
    const sa = getBit(a, width - 1);
    const sb = getBit(b, width - 1);
    const sr = getBit(res, width - 1);
    return sa == sb and sr != sa;
}

pub fn signedSubOverflow(a: []const u64, b: []const u64, res: []const u64, width: u32) bool {
    const sa = getBit(a, width - 1);
    const sb = getBit(b, width - 1);
    const sr = getBit(res, width - 1);
    return sa != sb and sr != sa;
}

pub fn addLimbs(a: []const u64, b: []const u64, out: []u64) void {
    var carry: u64 = 0;
    for (out, 0..) |*slot, i| {
        const av: u128 = if (i < a.len) a[i] else 0;
        const bv: u128 = if (i < b.len) b[i] else 0;
        const sum: u128 = av + bv + carry;
        slot.* = @truncate(sum);
        carry = @truncate(sum >> 64);
    }
}

pub fn subLimbs(a: []const u64, b: []const u64, out: []u64) void {
    var borrow: u64 = 0;
    for (out, 0..) |*slot, i| {
        const av: u128 = if (i < a.len) a[i] else 0;
        const bv: u128 = @as(u128, if (i < b.len) b[i] else 0) + borrow;
        slot.* = @truncate(av -% bv);
        borrow = if (av < bv) 1 else 0;
    }
}

pub fn mulModLimbs(a: []const u64, b: []const u64, out: []u64) void {
    @memset(out, 0);
    for (a, 0..) |av, i| {
        var carry: u64 = 0;
        var j: usize = 0;
        while (j < b.len and i + j < out.len) : (j += 1) {
            const index = i + j;
            const prod: u128 = @as(u128, av) * @as(u128, b[j]) +
                @as(u128, out[index]) + @as(u128, carry);
            out[index] = @truncate(prod);
            carry = @truncate(prod >> 64);
        }
    }
}

pub fn mulFullLimbs(a: []const u64, b: []const u64, out: []u64) void {
    @memset(out, 0);
    for (a, 0..) |av, i| {
        var carry: u64 = 0;
        for (b, 0..) |bv, j| {
            const index = i + j;
            const prod: u128 = @as(u128, av) * @as(u128, bv) +
                @as(u128, out[index]) + @as(u128, carry);
            out[index] = @truncate(prod);
            carry = @truncate(prod >> 64);
        }
        var index = i + b.len;
        while (carry != 0 and index < out.len) : (index += 1) {
            const sum: u128 = @as(u128, out[index]) + @as(u128, carry);
            out[index] = @truncate(sum);
            carry = @truncate(sum >> 64);
        }
    }
}

pub fn negateLimbs(limbs: []u64, bits: u32) void {
    var carry: u64 = 1;
    for (limbs) |*limb| {
        const inv: u64 = ~limb.*;
        const sum: u128 = @as(u128, inv) + @as(u128, carry);
        limb.* = @truncate(sum);
        carry = @truncate(sum >> 64);
    }
    maskLimbs(limbs, bits);
}

pub fn absLimbs(src: []const u64, dst: []u64, bits: u32) void {
    @memcpy(dst, src[0..dst.len]);
    if (getBit(src, bits - 1)) negateLimbs(dst, bits);
}

fn limbsFromBytes(alloc: std.mem.Allocator, ty: *const Type, bytes: []const u8) ![]u64 {
    if (!ty.isInt()) return error.TypeMismatch;
    if (bytes.len != ty.sizeBytes()) return error.InvalidOperand;
    const limbs = try alloc.alloc(u64, limbCount(ty.bits));
    @memset(limbs, 0);
    for (bytes, 0..) |byte, i| {
        const shift: u6 = @intCast((i % 8) * 8);
        limbs[i / 8] |= @as(u64, byte) << shift;
    }
    maskLimbs(limbs, ty.bits);
    return limbs;
}

fn writeBytes(ty: *const Type, limbs: []const u64, out: []u8) void {
    for (out, 0..) |*slot, i| {
        const shift: u6 = @intCast((i % 8) * 8);
        slot.* = @truncate(limbs[i / 8] >> shift);
    }
    const used = ty.bits % 8;
    if (used != 0 and out.len > 0) {
        const mask: u8 = (@as(u8, 1) << @intCast(used)) - 1;
        out[out.len - 1] &= mask;
    }
}

pub fn makeWideResult(ty: *const Type, limbs: []const u64) Result {
    return .{ .ty = ty, .bits = 0, .wide = limbs, .poison = false };
}

fn poisonResult(ty: *const Type) Result {
    return value.poisonResult(ty);
}

pub fn getLimbs(result: Result) Error![]const u64 {
    return result.wide orelse error.InvalidOperand;
}

pub fn parseResult(alloc: std.mem.Allocator, ty: *const Type, text: []const u8) !Result {
    if (!isWideInt(ty)) return error.UnsupportedType;
    const bytes = try bigint.parseIntBytes(alloc, ty, text);
    defer alloc.free(bytes);
    const limbs = try limbsFromBytes(alloc, ty, bytes);
    return makeWideResult(ty, limbs);
}

pub fn formatDecimal(alloc: std.mem.Allocator, ty: *const Type, limbs: []const u64) ![]u8 {
    if (!ty.isInt()) return error.TypeMismatch;
    const bytes = try alloc.alloc(u8, ty.sizeBytes());
    defer alloc.free(bytes);
    writeBytes(ty, limbs, bytes);
    return bigint.formatIntDecimal(alloc, ty, bytes);
}

pub fn evalConstInt(alloc: std.mem.Allocator, v: *ir.Value) Error!Result {
    if (!isWideInt(v.ty)) return error.UnsupportedType;
    const bytes = switch (v.extra) {
        .int_const => |b| b,
        else => return error.InvalidOperand,
    };
    const limbs = try limbsFromBytes(alloc, v.ty, bytes);
    return makeWideResult(v.ty, limbs);
}

pub fn evalIntBinary(alloc: std.mem.Allocator, results: []?Result, v: *ir.Value) Error!Result {
    if (!isWideInt(v.ty)) return error.UnsupportedType;
    const width: u32 = v.ty.bits;
    const lhs = try value.getResult(results, v.operands[0]);
    const rhs = try value.getResult(results, v.operands[1]);
    if (lhs.poison or rhs.poison) return poisonResult(v.ty);

    const a = try getLimbs(lhs);
    const b = try getLimbs(rhs);
    const out = try alloc.alloc(u64, limbCount(width));
    switch (v.op) {
        .add => addLimbs(a, b, out),
        .sub => subLimbs(a, b, out),
        .mul => mulModLimbs(a, b, out),
        .and_ => for (out, 0..) |*slot, i| {
            slot.* = a[i] & b[i];
        },
        .or_ => for (out, 0..) |*slot, i| {
            slot.* = a[i] | b[i];
        },
        .xor => for (out, 0..) |*slot, i| {
            slot.* = a[i] ^ b[i];
        },
        else => return error.InvalidOperand,
    }
    maskLimbs(out, width);

    switch (v.op) {
        .add => {
            if (v.flags.nuw and cmpUnsigned(out, a) < 0) return poisonResult(v.ty);
            if (v.flags.nsw and signedAddOverflow(a, b, out, width)) return poisonResult(v.ty);
        },
        .sub => {
            if (v.flags.nuw and cmpUnsigned(a, b) < 0) return poisonResult(v.ty);
            if (v.flags.nsw and signedSubOverflow(a, b, out, width)) return poisonResult(v.ty);
        },
        .mul => {
            if (v.flags.nuw and try mulNuwOverflow(alloc, a, b, width)) return poisonResult(v.ty);
            if (v.flags.nsw and try mulNswOverflow(alloc, a, b, width)) return poisonResult(v.ty);
        },
        else => {},
    }
    return makeWideResult(v.ty, out);
}

pub fn mulNuwOverflow(alloc: std.mem.Allocator, a: []const u64, b: []const u64, width: u32) !bool {
    const full = try alloc.alloc(u64, a.len + b.len);
    mulFullLimbs(a, b, full);
    return anyBitsFrom(full, width);
}

pub fn mulNswOverflow(alloc: std.mem.Allocator, a: []const u64, b: []const u64, width: u32) !bool {
    const mag_a = try alloc.alloc(u64, a.len);
    const mag_b = try alloc.alloc(u64, b.len);
    absLimbs(a, mag_a, width);
    absLimbs(b, mag_b, width);
    const full = try alloc.alloc(u64, a.len + b.len);
    mulFullLimbs(mag_a, mag_b, full);
    const negative = getBit(a, width - 1) != getBit(b, width - 1);
    if (negative) {
        if (anyBitsFrom(full, width)) return true;
        if (!getBit(full, width - 1)) return false;
        return anyBitsBelow(full, width - 1);
    }
    return anyBitsFrom(full, width - 1);
}

pub const DivResult = struct {
    q: []u64,
    r: []u64,
};

fn highestBitCount(a: []const u64) u32 {
    var i = a.len;
    while (i > 0) {
        i -= 1;
        if (a[i] != 0) {
            const top: usize = 64 - @as(usize, @clz(a[i]));
            return @intCast(i * 64 + top);
        }
    }
    return 0;
}

pub fn udivmod(alloc: std.mem.Allocator, a: []const u64, b: []const u64, width: u32) !DivResult {
    const q = try alloc.alloc(u64, a.len);
    const r = try alloc.alloc(u64, a.len);
    @memset(q, 0);
    @memset(r, 0);

    var b_len = b.len;
    while (b_len > 0 and b[b_len - 1] == 0) b_len -= 1;
    const rem = try alloc.alloc(u64, b_len + 1);
    @memset(rem, 0);

    var bit = highestBitCount(a);
    while (bit > 0) {
        bit -= 1;
        var carry: u64 = 0;
        for (rem) |*limb| {
            const next = limb.* >> 63;
            limb.* = (limb.* << 1) | carry;
            carry = next;
        }
        if (getBit(a, bit)) rem[0] |= 1;

        const cmp = remCompare(rem, b[0..b_len]);
        if (cmp >= 0) {
            subRem(rem, b[0..b_len]);
            setBit(q, bit);
        }
    }
    maskLimbs(q, width);
    const count = @min(r.len, rem.len);
    @memcpy(r[0..count], rem[0..count]);
    maskLimbs(r, width);
    return .{ .q = q, .r = r };
}

fn remCompare(rem: []const u64, b: []const u64) i8 {
    if (rem.len > b.len and rem[rem.len - 1] != 0) return 1;
    return cmpUnsigned(rem[0 .. rem.len - 1], b);
}

fn subRem(rem: []u64, b: []const u64) void {
    var borrow: u64 = 0;
    for (b, 0..) |bv, i| {
        const av: u128 = rem[i];
        const rhs: u128 = @as(u128, bv) + borrow;
        rem[i] = @truncate(av -% rhs);
        borrow = if (av < rhs) 1 else 0;
    }
    if (borrow != 0 and rem.len > b.len) {
        rem[b.len] -%= borrow;
    }
}

pub fn isAllOnes(limbs: []const u64, width: u32) bool {
    const full: usize = width / 64;
    const rem: u6 = @intCast(width % 64);
    for (limbs[0..@min(full, limbs.len)]) |limb| {
        if (limb != std.math.maxInt(u64)) return false;
    }
    if (rem != 0 and full < limbs.len) {
        const mask: u64 = (@as(u64, 1) << rem) - 1;
        if ((limbs[full] & mask) != mask) return false;
    }
    return true;
}

pub fn isMinSigned(limbs: []const u64, width: u32) bool {
    if (!getBit(limbs, width - 1)) return false;
    return !anyBitsBelow(limbs, width - 1);
}

pub fn evalIntDiv(alloc: std.mem.Allocator, results: []?Result, v: *ir.Value) Error!Result {
    if (!isWideInt(v.ty)) return error.UnsupportedType;
    const width: u32 = v.ty.bits;
    const lhs = try value.getResult(results, v.operands[0]);
    const rhs = try value.getResult(results, v.operands[1]);
    if (rhs.poison) return error.UndefinedBehavior;

    const b = try getLimbs(rhs);
    if (isZero(b)) return error.UndefinedBehavior;
    if (lhs.poison) return poisonResult(v.ty);

    const a = try getLimbs(lhs);
    const signed = v.op == .sdiv or v.op == .srem;
    if (signed and isMinSigned(a, width) and isAllOnes(b, width)) {
        return error.UndefinedBehavior;
    }

    const mag_a = try alloc.alloc(u64, a.len);
    const mag_b = try alloc.alloc(u64, b.len);
    absLimbs(a, mag_a, width);
    absLimbs(b, mag_b, width);
    const dm = try udivmod(alloc, mag_a, mag_b, width);

    if (!signed) {
        if (v.op == .udiv) {
            if (v.flags.exact and !isZero(dm.r)) return poisonResult(v.ty);
            return makeWideResult(v.ty, dm.q);
        }
        return makeWideResult(v.ty, dm.r);
    }

    if (v.op == .sdiv) {
        if (v.flags.exact and !isZero(dm.r)) return poisonResult(v.ty);
        if (getBit(a, width - 1) != getBit(b, width - 1)) negateLimbs(dm.q, width);
        return makeWideResult(v.ty, dm.q);
    }
    if (getBit(a, width - 1)) negateLimbs(dm.r, width);
    return makeWideResult(v.ty, dm.r);
}

fn shiftAmount(result: Result) ?u32 {
    const limbs = result.wide orelse return null;
    if (limbs.len == 0) return 0;
    for (limbs[1..]) |limb| {
        if (limb != 0) return null;
    }
    if (limbs[0] > std.math.maxInt(u32)) return null;
    return @intCast(limbs[0]);
}

fn shiftLeftLimbs(a: []const u64, out: []u64, shift: u32) void {
    @memset(out, 0);
    if (shift == 0) {
        @memcpy(out, a[0..out.len]);
        return;
    }
    const word: usize = shift / 64;
    const bit: u6 = @intCast(shift % 64);
    const rshift: u6 = if (bit == 0) 0 else @intCast(64 - @as(u32, bit));
    var i = word;
    while (i < out.len) : (i += 1) {
        const src = i - word;
        var v = a[src] << bit;
        if (bit != 0 and src > 0) v |= a[src - 1] >> rshift;
        out[i] = v;
    }
}

fn shiftRightLogicalLimbs(a: []const u64, out: []u64, shift: u32) void {
    @memset(out, 0);
    const word: usize = shift / 64;
    const bit: u6 = @intCast(shift % 64);
    const rshift: u6 = if (bit == 0) 0 else @intCast(64 - @as(u32, bit));
    var i: usize = 0;
    while (i < out.len) : (i += 1) {
        const src = i + word;
        if (src >= a.len) break;
        var v = a[src] >> bit;
        if (bit != 0 and src + 1 < a.len) v |= a[src + 1] << rshift;
        out[i] = v;
    }
}

fn signExtendedLimb(a: []const u64, index: usize, width: u32, negative: bool) u64 {
    if (index >= a.len) return if (negative) std.math.maxInt(u64) else 0;
    var v = a[index];
    if (negative and index == a.len - 1) {
        const rem: u6 = @intCast(width % 64);
        if (rem != 0) {
            const mask: u64 = (@as(u64, 1) << rem) - 1;
            v |= ~mask;
        }
    }
    return v;
}

fn shiftRightArithmeticLimbs(a: []const u64, out: []u64, shift: u32, width: u32) void {
    @memset(out, 0);
    const negative = getBit(a, width - 1);
    const word: usize = shift / 64;
    const bit: u6 = @intCast(shift % 64);
    const rshift: u6 = if (bit == 0) 0 else @intCast(64 - @as(u32, bit));
    var i: usize = 0;
    while (i < out.len) : (i += 1) {
        const src = i + word;
        var v = signExtendedLimb(a, src, width, negative) >> bit;
        if (bit != 0) {
            const next = signExtendedLimb(a, src + 1, width, negative);
            v |= next << rshift;
        }
        out[i] = v;
    }
}

fn shlSignedOverflow(a: []const u64, width: u32, shift: u32) bool {
    const sign = getBit(a, width - 1);
    var bit = width - 1 - shift;
    while (bit < width - 1) : (bit += 1) {
        if (getBit(a, bit) != sign) return true;
    }
    return false;
}

pub fn evalIntShift(alloc: std.mem.Allocator, results: []?Result, v: *ir.Value) Error!Result {
    if (!isWideInt(v.ty)) return error.UnsupportedType;
    const width: u32 = v.ty.bits;
    const lhs = try value.getResult(results, v.operands[0]);
    const rhs = try value.getResult(results, v.operands[1]);
    if (lhs.poison or rhs.poison) return poisonResult(v.ty);

    const a = try getLimbs(lhs);
    const shift64 = shiftAmount(rhs) orelse return poisonResult(v.ty);
    if (shift64 >= width) return poisonResult(v.ty);

    const out = try alloc.alloc(u64, limbCount(width));
    switch (v.op) {
        .shl => {
            shiftLeftLimbs(a, out, shift64);
            maskLimbs(out, width);
            if (v.flags.nuw and shift64 != 0 and anyBitsFrom(a, width - shift64)) {
                return poisonResult(v.ty);
            }
            if (v.flags.nsw and shift64 != 0 and shlSignedOverflow(a, width, shift64)) {
                return poisonResult(v.ty);
            }
        },
        .lshr => {
            shiftRightLogicalLimbs(a, out, shift64);
            maskLimbs(out, width);
            if (v.flags.exact and shift64 != 0 and anyBitsBelow(a, shift64)) {
                return poisonResult(v.ty);
            }
        },
        .ashr => {
            shiftRightArithmeticLimbs(a, out, shift64, width);
            maskLimbs(out, width);
            if (v.flags.exact and shift64 != 0 and anyBitsBelow(a, shift64)) {
                return poisonResult(v.ty);
            }
        },
        else => return error.InvalidOperand,
    }
    return makeWideResult(v.ty, out);
}

fn signedLess(a: []const u64, b: []const u64, width: u32) bool {
    const sa = getBit(a, width - 1);
    const sb = getBit(b, width - 1);
    if (sa != sb) return sa;
    return cmpUnsigned(a, b) < 0;
}

pub fn evalIcmp(results: []?Result, v: *ir.Value) Error!Result {
    const lhs = try value.getResult(results, v.operands[0]);
    const rhs = try value.getResult(results, v.operands[1]);
    if (lhs.poison or rhs.poison) return poisonResult(v.ty);

    const op_ty = v.operands[0].ty;
    if (!op_ty.eql(v.operands[1].ty)) return error.TypeMismatch;
    if (!isWideInt(op_ty)) return error.UnsupportedType;
    const width: u32 = op_ty.bits;
    const a = try getLimbs(lhs);
    const b = try getLimbs(rhs);
    const pred = switch (v.extra) {
        .cmp => |p| p,
        else => return error.InvalidOperand,
    };
    const cmp = cmpUnsigned(a, b);
    const result = switch (pred) {
        .eq => cmp == 0,
        .ne => cmp != 0,
        .ult => cmp < 0,
        .ule => cmp <= 0,
        .ugt => cmp > 0,
        .uge => cmp >= 0,
        .slt => signedLess(a, b, width),
        .sle => cmp == 0 or signedLess(a, b, width),
        .sgt => signedLess(b, a, width),
        .sge => cmp == 0 or signedLess(b, a, width),
        else => return error.InvalidPredicate,
    };
    return value.makeResult(v.ty, if (result) 1 else 0, false);
}

pub fn evalIntConv(alloc: std.mem.Allocator, results: []?Result, v: *ir.Value) Error!Result {
    const x = try value.getResult(results, v.operands[0]);
    if (x.poison) return poisonResult(v.ty);

    const from = v.operands[0].ty;
    const to = v.ty;
    if (!from.isInt() or !to.isInt()) return error.TypeMismatch;
    if (from.bits == 0 or from.bits > types.max_int_bits) return error.UnsupportedType;
    if (to.bits == 0 or to.bits > types.max_int_bits) return error.UnsupportedType;

    var src_small: [2]u64 = .{ 0, 0 };
    const src: []const u64 = if (from.bits > 128) (x.wide orelse return error.InvalidOperand) else blk: {
        src_small[0] = @truncate(x.bits);
        src_small[1] = @truncate(x.bits >> 64);
        break :blk src_small[0..limbCount(from.bits)];
    };

    const n_to = limbCount(to.bits);
    var dest_small: [2]u64 = .{ 0, 0 };
    const dest: []u64 = if (to.bits > 128) try alloc.alloc(u64, n_to) else dest_small[0..n_to];
    @memset(dest, 0);

    switch (v.op) {
        .zext => {
            const copy = @min(src.len, dest.len);
            @memcpy(dest[0..copy], src[0..copy]);
        },
        .sext => {
            const sign = getBit(src, from.bits - 1);
            const copy = @min(src.len, dest.len);
            @memcpy(dest[0..copy], src[0..copy]);
            if (sign) {
                const from_bits: u32 = from.bits;
                const start_limb: usize = from_bits / 64;
                const rem: u6 = @intCast(from_bits % 64);
                if (start_limb < dest.len) {
                    if (rem != 0) {
                        const keep: u64 = (@as(u64, 1) << rem) - 1;
                        dest[start_limb] = (dest[start_limb] & keep) | ~keep;
                    }
                    const fill_start = start_limb + @as(usize, if (rem != 0) 1 else 0);
                    for (dest[fill_start..]) |*slot| slot.* = std.math.maxInt(u64);
                }
            }
        },
        .trunc => {
            const copy = @min(src.len, dest.len);
            @memcpy(dest[0..copy], src[0..copy]);
        },
        else => return error.InvalidOperand,
    }
    maskLimbs(dest, to.bits);

    if (to.bits > 128) return makeWideResult(to, dest);
    var packed_bits: u128 = dest[0];
    if (dest.len > 1) packed_bits |= @as(u128, dest[1]) << 64;
    return value.makeResult(to, packed_bits, false);
}

pub fn evalBitcast(alloc: std.mem.Allocator, results: []?Result, v: *ir.Value) Error!Result {
    _ = alloc;
    const x = try value.getResult(results, v.operands[0]);
    if (x.poison) return poisonResult(v.ty);
    const bits = v.ty.totalBits();
    if (bits <= 128 or bits > types.max_int_bits) return error.UnsupportedType;
    if (x.ty.totalBits() != bits) return error.TypeMismatch;
    if (!x.ty.isInt() or !v.ty.isInt()) return error.UnsupportedType;
    const limbs = try getLimbs(x);
    return makeWideResult(v.ty, limbs);
}

pub fn evalSelect(results: []?Result, v: *ir.Value) Error!Result {
    const cond = try value.getResult(results, v.operands[0]);
    if (cond.poison) return poisonResult(v.ty);
    const arm = if ((cond.bits & 1) != 0) v.operands[1] else v.operands[2];
    const chosen = try value.getResult(results, arm);
    if (chosen.poison) return poisonResult(v.ty);
    const limbs = try getLimbs(chosen);
    return makeWideResult(v.ty, limbs);
}

pub fn evalFreeze(alloc: std.mem.Allocator, results: []?Result, v: *ir.Value) Error!Result {
    const x = try value.getResult(results, v.operands[0]);
    if (!x.poison) {
        const limbs = try getLimbs(x);
        return makeWideResult(v.ty, limbs);
    }
    const zero = try alloc.alloc(u64, limbCount(v.ty.bits));
    @memset(zero, 0);
    return makeWideResult(v.ty, zero);
}

pub fn loadWide(alloc: std.mem.Allocator, ty: *const Type, addr: usize) Error!Result {
    const size = try memory_mod.typeByteSize(ty);
    if (size == 0) return error.UnsupportedType;
    const bytes = try alloc.alloc(u8, size);
    defer alloc.free(bytes);
    memory_mod.loadBytes(addr, bytes);
    const limbs = try limbsFromBytes(alloc, ty, bytes[0..ty.sizeBytes()]);
    return makeWideResult(ty, limbs);
}

pub fn storeWide(alloc: std.mem.Allocator, ty: *const Type, addr: usize, stored: Result) Error!void {
    const size = try memory_mod.typeByteSize(ty);
    if (size == 0) return error.UnsupportedType;
    const bytes = try alloc.alloc(u8, size);
    defer alloc.free(bytes);
    @memset(bytes, 0);
    if (!stored.poison) {
        const limbs = try getLimbs(stored);
        writeBytes(ty, limbs, bytes[0..ty.sizeBytes()]);
    }
    memory_mod.storeBytes(addr, bytes);
}

pub fn toUsize(result: Result) ?usize {
    if (result.wide) |limbs| {
        if (limbs.len == 0) return 0;
        for (limbs[1..]) |limb| {
            if (limb != 0) return null;
        }
        if (limbs[0] > std.math.maxInt(usize)) return null;
        return @intCast(limbs[0]);
    }
    if (result.bits > @as(u128, std.math.maxInt(usize))) return null;
    return @intCast(result.bits);
}

pub fn fitsSignedI64(limbs: []const u64, width: u32) bool {
    if (width <= 64) return true;
    const sign = getBit(limbs, width - 1);
    if (getBit(limbs, 63) != sign) return false;
    var bit: u32 = 64;
    while (bit < width) : (bit += 1) {
        if (getBit(limbs, bit) != sign) return false;
    }
    return true;
}

pub fn signedOffsetI128(limbs: []const u64) i128 {
    const low: u64 = limbs[0];
    const signed: i64 = @bitCast(low);
    return @as(i128, signed);
}
