const std = @import("std");
const ir = @import("../ir/mod.zig");
const value = @import("value.zig");

const Result = value.Result;
const Error = value.Error;

const Lanes = struct {
    elements: []const Result,
    bits: u16,

    fn raw(self: Lanes, index: usize) u64 {
        return @truncate(value.maskToBits(self.elements[index].bits, self.bits));
    }

    fn unsigned(self: Lanes, index: usize) i128 {
        return self.raw(index);
    }

    fn signed(self: Lanes, index: usize) i128 {
        return value.asSigned(self.raw(index), self.bits);
    }

    fn float(self: Lanes, index: usize) f64 {
        if (self.bits == 32) return @as(f32, @bitCast(@as(u32, @truncate(self.raw(index)))));
        return @bitCast(self.raw(index));
    }
};

fn saturate(number: i128, bits: u16, signed: bool) u64 {
    const one: i128 = 1;
    const shift: u7 = @intCast(if (signed) bits - 1 else bits);
    const high = (one << shift) - 1;
    const low: i128 = if (signed) -(one << shift) else 0;
    return truncate(std.math.clamp(number, low, high));
}

fn truncate(number: i128) u64 {
    return @truncate(@as(u128, @bitCast(number)));
}

fn floatBits(number: f64, bits: u16) u64 {
    if (bits == 32) return @as(u32, @bitCast(@as(f32, @floatCast(number))));
    return @bitCast(number);
}

// NOTE: x86 gives the minimum of the signed type for a NaN or a value out of its range.
fn toInt(number: f64) u64 {
    if (std.math.isNan(number) or number >= 2147483648.0 or number < -2147483648.0) return 0x80000000;
    return truncate(@as(i32, @intFromFloat(number)));
}

fn roundEven(number: f64) f64 {
    const down = @floor(number);
    const part = number - down;
    var result = down;
    if (part > 0.5 or part == 0.5 and @mod(down, 2.0) != 0) result = down + 1;
    return std.math.copysign(result, number);
}

fn carrylessProduct(x: u64, y: u64) u128 {
    var product: u128 = 0;
    for (0..64) |bit| {
        if (y >> @intCast(bit) & 1 != 0) product ^= @as(u128, x) << @intCast(bit);
    }
    return product;
}

fn rounded(number: f64, mode: u8) f64 {
    if (!std.math.isFinite(number)) return number;
    return switch (mode) {
        0 => roundEven(number),
        1 => @floor(number),
        2 => @ceil(number),
        else => @trunc(number),
    };
}

pub fn compare(a: f64, b: f64, predicate: u8) bool {
    const unordered = std.math.isNan(a) or std.math.isNan(b);
    return switch (predicate & 15) {
        0 => a == b,
        1 => a < b,
        2 => a <= b,
        3 => unordered,
        4 => !(a == b),
        5 => !(a < b),
        6 => !(a <= b),
        7 => !unordered,
        8 => unordered or a == b,
        9 => !(a >= b),
        10 => !(a > b),
        11 => false,
        12 => !unordered and a != b,
        13 => a >= b,
        14 => a > b,
        else => true,
    };
}

fn absoluteDifference(a: Lanes, b: Lanes, first: usize) u64 {
    var sum: u64 = 0;
    for (first..first + 8) |i| sum += @intCast(@abs(a.unsigned(i) - b.unsigned(i)));
    return sum;
}

fn lane(info: ir.VectorExtra, a: Lanes, b: Lanes, out_bits: u16, out_lanes: usize, i: usize) u64 {
    const bits = a.bits;
    const in_lane = 128 / @as(usize, bits);
    return switch (info.op) {
        .add_sat_s => saturate(a.signed(i) + b.signed(i), bits, true),
        .add_sat_u => saturate(a.unsigned(i) + b.unsigned(i), bits, false),
        .sub_sat_s => saturate(a.signed(i) - b.signed(i), bits, true),
        .sub_sat_u => saturate(a.unsigned(i) - b.unsigned(i), bits, false),
        .min_s => truncate(@min(a.signed(i), b.signed(i))),
        .min_u => truncate(@min(a.unsigned(i), b.unsigned(i))),
        .max_s => truncate(@max(a.signed(i), b.signed(i))),
        .max_u => truncate(@max(a.unsigned(i), b.unsigned(i))),
        .avg_u => truncate((a.unsigned(i) + b.unsigned(i) + 1) >> 1),
        .mul_high_s => truncate((a.signed(i) * b.signed(i)) >> 16),
        .mul_high_u => truncate((a.unsigned(i) * b.unsigned(i)) >> 16),
        .mul_round_s => truncate(((a.signed(i) * b.signed(i) >> 14) + 1) >> 1),
        .sign => truncate(if (b.signed(i) < 0) -a.signed(i) else if (b.signed(i) == 0) 0 else a.signed(i)),
        .clmul => @truncate(carrylessProduct(a.raw(i & ~@as(usize, 1)), b.raw(i & ~@as(usize, 1))) >> @intCast(64 * (i & 1))),
        .shuffle_bytes => if (b.raw(i) & 0x80 != 0) 0 else a.raw((i & ~@as(usize, 15)) + (b.raw(i) & 15)),
        .permute => a.raw(b.raw(i) & (out_lanes - 1)),
        .shl_each => if (b.raw(i) >= bits) 0 else a.raw(i) << @intCast(b.raw(i)),
        .lshr_each => if (b.raw(i) >= bits) 0 else a.raw(i) >> @intCast(b.raw(i)),
        .ashr_each => truncate(a.signed(i) >> @intCast(@min(b.raw(i), bits - 1))),
        .fmin, .fmax => blk: {
            const first = if (info.op == .fmin) a.float(i) < b.float(i) else a.float(i) > b.float(i);
            break :blk if (first) a.raw(i) else b.raw(i);
        },
        .abs => truncate(if (a.signed(i) < 0) -a.signed(i) else a.signed(i)),
        .sqrt => if (bits == 32)
            @as(u32, @bitCast(@sqrt(@as(f32, @bitCast(@as(u32, @truncate(a.raw(i))))))))
        else
            @bitCast(@sqrt(a.float(i))),
        .round => floatBits(rounded(a.float(i), info.imm), bits),
        .pack_s, .pack_u => blk: {
            const per_output = in_lane * 2;
            const base = i / per_output * in_lane;
            const within = i % per_output;
            const source = if (within < in_lane) a else b;
            break :blk saturate(source.signed(base + within % in_lane), out_bits, info.op == .pack_s);
        },
        .mul_add_words => truncate(a.signed(2 * i) * b.signed(2 * i) + a.signed(2 * i + 1) * b.signed(2 * i + 1)),
        .mul_add_bytes => saturate(
            a.unsigned(2 * i) * b.signed(2 * i) + a.unsigned(2 * i + 1) * b.signed(2 * i + 1),
            16,
            true,
        ),
        .mul_even_s => truncate(a.signed(2 * i) * b.signed(2 * i)),
        .mul_even_u => truncate(a.unsigned(2 * i) * b.unsigned(2 * i)),
        .sum_abs_diff => absoluteDifference(a, b, 8 * i),
        .shl_all => if (b.raw(0) >= bits) 0 else a.raw(i) << @intCast(b.raw(0)),
        .lshr_all => if (b.raw(0) >= bits) 0 else a.raw(i) >> @intCast(b.raw(0)),
        .ashr_all => truncate(a.signed(i) >> @intCast(@min(b.raw(0), bits - 1))),
        .extend_s => truncate(a.signed(i)),
        .extend_u => a.raw(i),
        .fcompare => if (compare(a.float(i), b.float(i), info.imm)) std.math.maxInt(u64) else 0,
        .convert, .convert_trunc, .move_mask, .test_zero, .test_carry => unreachable,
    };
}

fn converted(info: ir.VectorExtra, a: Lanes, from: *const ir.Type, to: *const ir.Type, i: usize) u64 {
    if (from.isInt()) return floatBits(@floatFromInt(a.signed(i)), to.bits);
    if (to.isFloat()) return floatBits(a.float(i), to.bits);
    const number = a.float(i);
    return toInt(if (info.op == .convert_trunc) number else rounded(number, 0));
}

pub fn evaluate(alloc: std.mem.Allocator, results: []?Result, v: *ir.Value) Error!Result {
    const info = switch (v.extra) {
        .vector => |extra| extra,
        else => return error.InvalidOperand,
    };

    var operands: [2]Result = undefined;
    for (v.operands, operands[0..v.operands.len]) |operand, *out| {
        out.* = try value.getResult(results, operand);
        if (out.poison) return value.poisonResult(v.ty);
        for (out.elements) |element| {
            if (element.poison) return value.poisonResult(v.ty);
        }
    }

    const from = v.operands[0].ty.elem.?;
    const a = Lanes{ .elements = operands[0].elements, .bits = from.bits };
    var b = a;
    var count: [1]Result = undefined;
    if (v.operands.len == 2) {
        const ty = v.operands[1].ty;
        if (ty.isVector()) {
            b = .{ .elements = operands[1].elements, .bits = ty.elem.?.bits };
        } else {
            count = .{operands[1]};
            b = .{ .elements = &count, .bits = ty.bits };
        }
    }

    switch (info.op) {
        .move_mask => {
            var mask: u64 = 0;
            for (0..v.operands[0].ty.lanes) |i| mask |= (a.raw(i) >> @intCast(a.bits - 1)) << @intCast(i);
            return value.makeResult(v.ty, mask, false);
        },
        .test_zero, .test_carry => {
            var seen: u64 = 0;
            for (0..v.operands[0].ty.lanes) |i| {
                const first = if (info.op == .test_zero) a.raw(i) else ~a.raw(i);
                seen |= first & b.raw(i);
            }
            return value.makeResult(v.ty, @intFromBool(seen == 0), false);
        },
        else => {},
    }

    const out_elem = v.ty.elem.?;
    const out = try alloc.alloc(Result, v.ty.lanes);
    for (out, 0..) |*slot, i| {
        const bits = switch (info.op) {
            .convert, .convert_trunc => converted(info, a, from, out_elem, i),
            else => lane(info, a, b, out_elem.bits, v.ty.lanes, i),
        };
        slot.* = value.makeResult(out_elem, bits, false);
    }
    return Result.fromVector(v.ty, out);
}
