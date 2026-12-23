const std = @import("std");
const types = @import("../ir/types.zig");
const Type = types.Type;
const Error = error{ OutOfMemory, UndefinedBehavior, UnsupportedType };

fn limbBit(limbs: []const u64, bit_index: u32) bool {
    const index: usize = bit_index / 64;
    if (index >= limbs.len) return false;
    const shift: u6 = @intCast(bit_index % 64);
    return (limbs[index] & (@as(u64, 1) << shift)) != 0;
}

fn anyBitsBelowLimbs(limbs: []const u64, count: u32) bool {
    if (count == 0) return false;
    const full: usize = count / 64;
    const rem: u6 = @intCast(count % 64);
    for (limbs[0..@min(full, limbs.len)]) |limb| {
        if (limb != 0) return true;
    }
    if (rem != 0 and full < limbs.len) {
        const mask: u64 = (@as(u64, 1) << rem) - 1;
        if ((limbs[full] & mask) != 0) return true;
    }
    return false;
}

fn maskLimbsValue(limbs: []u64, bits: u32) void {
    if (limbs.len == 0) return;
    const rem: u6 = @intCast(bits % 64);
    if (rem != 0) {
        const mask: u64 = (@as(u64, 1) << rem) - 1;
        limbs[limbs.len - 1] &= mask;
    }
}

fn negateLimbsValue(limbs: []u64, bits: u32) void {
    var carry: u64 = 1;
    for (limbs) |*limb| {
        const inv: u64 = ~limb.*;
        const sum: u128 = @as(u128, inv) + @as(u128, carry);
        limb.* = @truncate(sum);
        carry = @truncate(sum >> 64);
    }
    maskLimbsValue(limbs, bits);
}

const FloatBitLayout = struct {
    precision: u32,
    mantissa_bits: u32,
    exponent_bits: u32,
    bias: i32,
    total_bits: u32,
};

fn floatBitLayout(ty: *const Type) Error!FloatBitLayout {
    if (ty.isBf16()) {
        return .{ .precision = 8, .mantissa_bits = 7, .exponent_bits = 8, .bias = 127, .total_bits = 16 };
    }
    return switch (ty.bits) {
        16 => .{ .precision = 11, .mantissa_bits = 10, .exponent_bits = 5, .bias = 15, .total_bits = 16 },
        32 => .{ .precision = 24, .mantissa_bits = 23, .exponent_bits = 8, .bias = 127, .total_bits = 32 },
        64 => .{ .precision = 53, .mantissa_bits = 52, .exponent_bits = 11, .bias = 1023, .total_bits = 64 },
        else => error.UnsupportedType,
    };
}

pub fn intToFloatRaw(
    alloc: std.mem.Allocator,
    from: *const Type,
    limbs: []const u64,
    signed: bool,
    to: *const Type,
) Error!u128 {
    const layout = try floatBitLayout(to);
    const width: u32 = from.bits;
    const negative = signed and limbBit(limbs, width - 1);
    const mag = try alloc.alloc(u64, limbs.len);
    defer alloc.free(mag);
    @memcpy(mag, limbs);
    maskLimbsValue(mag, width);
    if (negative) negateLimbsValue(mag, width);

    var height: u32 = 0;
    var index = mag.len;
    while (index > 0) {
        index -= 1;
        if (mag[index] == 0) continue;
        const top_bits: u32 = 64 - @as(u32, @clz(mag[index]));
        height = @intCast(index * 64 + top_bits);
        break;
    }
    if (height == 0) return 0;

    const precision = layout.precision;
    const shift: u32 = if (height > precision) height - precision else 0;
    var top: u64 = 0;
    var bit: u32 = 0;
    const copy_bits = @min(height, precision);
    while (bit < copy_bits) : (bit += 1) {
        if (limbBit(mag, shift + bit)) {
            top |= @as(u64, 1) << @intCast(bit);
        }
    }
    var exp_adjust: u32 = 0;
    if (height > precision) {
        const round_bit = limbBit(mag, shift - 1);
        const sticky = if (shift > 1) anyBitsBelowLimbs(mag, shift - 1) else false;
        if (round_bit and (sticky or (top & 1) != 0)) {
            top += 1;
            if (top == (@as(u64, 1) << @intCast(precision))) {
                top >>= 1;
                exp_adjust = 1;
            }
        }
    }
    const sig: u64 = if (height < precision) top << @intCast(precision - height) else top;
    const exp_raw: i64 = @as(i64, @intCast(height)) - 1 + @as(i64, layout.bias) + @as(i64, @intCast(exp_adjust));
    const max_exp: i64 = (@as(i64, 1) << @intCast(layout.exponent_bits)) - 1;
    var bits: u64 = 0;
    if (negative) {
        bits |= @as(u64, 1) << @intCast(layout.total_bits - 1);
    }
    if (exp_raw >= max_exp) {
        bits |= @as(u64, @intCast(max_exp)) << @intCast(layout.mantissa_bits);
    } else {
        const mantissa_mask: u64 = (@as(u64, 1) << @intCast(layout.mantissa_bits)) - 1;
        bits |= @as(u64, @intCast(exp_raw)) << @intCast(layout.mantissa_bits);
        bits |= sig & mantissa_mask;
    }
    return @as(u128, bits);
}

pub fn floatToIntLimbs(
    alloc: std.mem.Allocator,
    width: u32,
    value: f64,
    signed: bool,
) Error![]u64 {
    if (std.math.isNan(value) or std.math.isInf(value)) return error.UndefinedBehavior;

    const value_bits: u64 = @bitCast(value);
    const negative = (value_bits >> 63) != 0;
    const truncated = @trunc(@abs(value));
    if (!signed and negative and truncated != 0) return error.UndefinedBehavior;

    if (signed) {
        const limit_exp: u32 = width - 1;
        const limit: f64 = if (limit_exp >= 1024)
            std.math.inf(f64)
        else
            std.math.ldexp(@as(f64, 1.0), @intCast(limit_exp));
        if (negative) {
            if (truncated > limit) return error.UndefinedBehavior;
        } else {
            if (truncated >= limit) return error.UndefinedBehavior;
        }
    } else {
        const limit: f64 = if (width >= 1024)
            std.math.inf(f64)
        else
            std.math.ldexp(@as(f64, 1.0), @intCast(width));
        if (truncated >= limit) return error.UndefinedBehavior;
    }

    const count = (@as(usize, width) + 63) / 64;
    const limbs = try alloc.alloc(u64, count);
    errdefer alloc.free(limbs);
    @memset(limbs, 0);
    if (truncated != 0) {
        const raw: u64 = @bitCast(truncated);
        const exp_field: u32 = @intCast((raw >> 52) & 0x7ff);
        const frac: u64 = raw & ((@as(u64, 1) << 52) - 1);
        if (exp_field != 0) {
            const e: i32 = @as(i32, @intCast(exp_field)) - 1023;
            if (e >= 0) {
                const sig: u64 = (@as(u64, 1) << 52) | frac;
                if (e >= 52) {
                    const left: u32 = @intCast(e - 52);
                    const word_index: u32 = left / 64;
                    const bit_off: u32 = left % 64;
                    if (word_index >= limbs.len) return error.UndefinedBehavior;
                    limbs[word_index] |= sig << @intCast(bit_off);
                    if (bit_off != 0) {
                        const high = sig >> @intCast(64 - bit_off);
                        if (word_index + 1 < limbs.len) {
                            limbs[word_index + 1] |= high;
                        } else if (high != 0) {
                            return error.UndefinedBehavior;
                        }
                    }
                } else {
                    const right: u32 = @intCast(52 - e);
                    limbs[0] |= sig >> @intCast(right);
                }
            }
        }
    }
    if (signed and negative and truncated != 0) negateLimbsValue(limbs, width);
    maskLimbsValue(limbs, width);
    return limbs;
}
