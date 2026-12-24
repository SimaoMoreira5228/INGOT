const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const wide_arith = @import("wide_arith.zig");
const wide_ops = @import("wide_ops.zig");
const Value = ir.Value;
const Type = types.Type;
const Error = error{Unsupported} || std.mem.Allocator.Error;

const FloatFormat = struct {
    precision: u16,
    mantissa_bits: u16,
    exponent_bits: u16,
    bias: u16,
};

fn floatFormat(bits: u16) ?FloatFormat {
    return switch (bits) {
        32 => .{ .precision = 24, .mantissa_bits = 23, .exponent_bits = 8, .bias = 127 },
        64 => .{ .precision = 53, .mantissa_bits = 52, .exponent_bits = 11, .bias = 1023 },
        else => null,
    };
}

fn i1Not(l: anytype, value: *Value, loc: ?ir.SourceLoc) Error!*Value {
    return wide_arith.wideBoolNot(l, value, loc);
}

fn i1And(l: anytype, a: *Value, b: *Value, loc: ?ir.SourceLoc) Error!*Value {
    return wide_arith.emitBool(l, .and_, a, b, loc);
}

fn i1Or(l: anytype, a: *Value, b: *Value, loc: ?ir.SourceLoc) Error!*Value {
    return wide_arith.emitBool(l, .or_, a, b, loc);
}

fn bitLength64(l: anytype, x: *Value, loc: ?ir.SourceLoc) Error!*Value {
    const i64_ty = try l.intType(64);
    const i1_ty = try l.intType(1);
    const zero = try l.limbConst(0, loc);
    const one = try l.limbConst(1, loc);
    var t = x;
    var count = zero;
    const steps = [_]struct { shift: u64, threshold: u64 }{
        .{ .shift = 32, .threshold = @as(u64, 1) << 32 },
        .{ .shift = 16, .threshold = @as(u64, 1) << 16 },
        .{ .shift = 8, .threshold = @as(u64, 1) << 8 },
        .{ .shift = 4, .threshold = @as(u64, 1) << 4 },
        .{ .shift = 2, .threshold = @as(u64, 1) << 2 },
        .{ .shift = 1, .threshold = @as(u64, 1) << 1 },
    };
    for (steps) |step| {
        const threshold = try l.limbConst(step.threshold, loc);
        const shift_const = try l.limbConst(step.shift, loc);
        const ge = try l.emit(.icmp, i1_ty, &.{ t, threshold }, .{}, .{ .cmp = .uge }, loc, false);
        const shifted = try l.emit(.lshr, i64_ty, &.{ t, shift_const }, .{}, .none, loc, false);
        t = try l.emit(.select, i64_ty, &.{ ge, shifted, t }, .{}, .none, loc, false);
        const raised = try l.emit(.add, i64_ty, &.{ count, shift_const }, .{}, .none, loc, false);
        count = try l.emit(.select, i64_ty, &.{ ge, raised, count }, .{}, .none, loc, false);
    }
    const is_zero = try l.emit(.icmp, i1_ty, &.{ x, zero }, .{}, .{ .cmp = .eq }, loc, false);
    const plus_one = try l.emit(.add, i64_ty, &.{ count, one }, .{}, .none, loc, false);
    return l.emit(.select, i64_ty, &.{ is_zero, zero, plus_one }, .{}, .none, loc, false);
}

fn wideBitAt(l: anytype, limbs: []*Value, bit_index: *Value, loc: ?ir.SourceLoc) Error!*Value {
    const i64_ty = try l.intType(64);
    const i1_ty = try l.intType(1);
    const zero = try l.limbConst(0, loc);
    const one = try l.limbConst(1, loc);
    const six = try l.limbConst(6, loc);
    const mask63 = try l.limbConst(63, loc);
    const false_i1 = try wide_arith.emitI1Const(l, false, loc);
    const word = try l.emit(.lshr, i64_ty, &.{ bit_index, six }, .{}, .none, loc, false);
    const bit_pos = try l.emit(.and_, i64_ty, &.{ bit_index, mask63 }, .{}, .none, loc, false);
    var acc = false_i1;
    for (limbs, 0..) |limb, index| {
        const index_const = try l.limbConst(@intCast(index), loc);
        const is_this = try l.emit(.icmp, i1_ty, &.{ word, index_const }, .{}, .{ .cmp = .eq }, loc, false);
        const shifted = try l.emit(.lshr, i64_ty, &.{ limb, bit_pos }, .{}, .none, loc, false);
        const masked = try l.emit(.and_, i64_ty, &.{ shifted, one }, .{}, .none, loc, false);
        const bit = try l.emit(.icmp, i1_ty, &.{ masked, zero }, .{}, .{ .cmp = .ne }, loc, false);
        const selected = try l.emit(.select, i1_ty, &.{ is_this, bit, false_i1 }, .{}, .none, loc, false);
        acc = try i1Or(l, acc, selected, loc);
    }
    return acc;
}

fn anyBitsBelow(l: anytype, limbs: []*Value, count: *Value, loc: ?ir.SourceLoc) Error!*Value {
    const i64_ty = try l.intType(64);
    const i1_ty = try l.intType(1);
    const zero = try l.limbConst(0, loc);
    const one = try l.limbConst(1, loc);
    const mask63 = try l.limbConst(63, loc);
    const false_i1 = try wide_arith.emitI1Const(l, false, loc);
    var acc = false_i1;
    for (limbs, 0..) |limb, index| {
        const base_const = try l.limbConst(@intCast(index * 64), loc);
        const next_const = try l.limbConst(@intCast((index + 1) * 64), loc);
        const full = try l.emit(.icmp, i1_ty, &.{ count, next_const }, .{}, .{ .cmp = .uge }, loc, false);
        const some = try l.emit(.icmp, i1_ty, &.{ count, base_const }, .{}, .{ .cmp = .ugt }, loc, false);
        const diff = try l.emit(.sub, i64_ty, &.{ count, base_const }, .{}, .none, loc, false);
        const width_mod = try l.emit(.and_, i64_ty, &.{ diff, mask63 }, .{}, .none, loc, false);
        const one_shifted = try l.emit(.shl, i64_ty, &.{ one, width_mod }, .{}, .none, loc, false);
        const mask = try l.emit(.sub, i64_ty, &.{ one_shifted, one }, .{}, .none, loc, false);
        const masked = try l.emit(.and_, i64_ty, &.{ limb, mask }, .{}, .none, loc, false);
        const partial_nonzero = try l.emit(.icmp, i1_ty, &.{ masked, zero }, .{}, .{ .cmp = .ne }, loc, false);
        const limb_nonzero = try l.emit(.icmp, i1_ty, &.{ limb, zero }, .{}, .{ .cmp = .ne }, loc, false);
        const partial_or_none = try l.emit(.select, i1_ty, &.{ some, partial_nonzero, false_i1 }, .{}, .none, loc, false);
        const selected = try l.emit(.select, i1_ty, &.{ full, limb_nonzero, partial_or_none }, .{}, .none, loc, false);
        acc = try i1Or(l, acc, selected, loc);
    }
    return acc;
}

fn emitFloatConst(l: anytype, ty: *const Type, raw_bits: u64, loc: ?ir.SourceLoc) Error!*Value {
    return l.emit(.const_float, ty, &.{}, .{}, .{ .float_const = raw_bits }, loc, false);
}

pub fn rewriteIntToFloat(
    l: anytype,
    v: *Value,
    bits: u16,
    loc: ?ir.SourceLoc,
    secret: bool,
) Error!void {
    const target_ty = v.ty;
    if (!target_ty.isFloat() or target_ty.isBf16()) return error.Unsupported;
    const format = floatFormat(target_ty.bits) orelse return error.Unsupported;
    if (l.limbBits() != 64) return error.Unsupported;

    const source_rep = try l.repOf(v.operands[0]);
    const k = l.wideSlotCount(bits);
    if (source_rep.vals.len != k or k == 0) return error.Unsupported;
    const source_vals = source_rep.vals;
    const i64_ty = try l.intType(64);
    const i1_ty = try l.intType(1);
    const zero = try l.limbConst(0, loc);
    const one = try l.limbConst(1, loc);

    var vals = source_vals;
    var sign = try wide_arith.emitI1Const(l, false, loc);
    if (v.op == .sitofp) {
        sign = try wide_ops.wideSign(l, .{ .vals = source_vals }, bits, loc);
        const negated = try wide_arith.wideNeg(l, source_vals, bits, loc);
        vals = try wide_arith.selectWide(l, sign, negated, source_vals, loc);
    }

    var top_limb = vals[0];
    var base_bits = zero;
    for (vals[1..], 1..) |limb, index| {
        const nonzero = try l.emit(.icmp, i1_ty, &.{ limb, zero }, .{}, .{ .cmp = .ne }, loc, false);
        top_limb = try l.emit(.select, i64_ty, &.{ nonzero, limb, top_limb }, .{}, .none, loc, false);
        const base_const = try l.limbConst(@intCast(index * 64), loc);
        base_bits = try l.emit(.select, i64_ty, &.{ nonzero, base_const, base_bits }, .{}, .none, loc, false);
    }
    const within = try bitLength64(l, top_limb, loc);
    const height = try l.emit(.add, i64_ty, &.{ base_bits, within }, .{}, .none, loc, false);

    const precision_const = try l.limbConst(format.precision, loc);
    const more_than_precision = try l.emit(.icmp, i1_ty, &.{ height, precision_const }, .{}, .{ .cmp = .ugt }, loc, false);
    const height_minus_precision = try l.emit(.sub, i64_ty, &.{ height, precision_const }, .{}, .none, loc, false);
    const shift = try l.emit(.select, i64_ty, &.{ more_than_precision, height_minus_precision, zero }, .{}, .none, loc, false);

    const shift_limbs = try l.alloc.alloc(*Value, k);
    for (shift_limbs) |*slot| {
        slot.* = zero;
    }
    shift_limbs[0] = shift;
    const shifted = try wide_arith.wideShift(l, .lshr, vals, shift_limbs, bits, loc);
    const top64 = shifted[0];

    const discard_bit_pos = try l.emit(.sub, i64_ty, &.{ shift, one }, .{}, .none, loc, false);
    const safe_bit_pos = try l.emit(.select, i64_ty, &.{ more_than_precision, discard_bit_pos, zero }, .{}, .none, loc, false);
    const round_bit_raw = try wideBitAt(l, vals, safe_bit_pos, loc);
    const sticky_raw = try anyBitsBelow(l, vals, safe_bit_pos, loc);
    const round_bit = try i1And(l, more_than_precision, round_bit_raw, loc);
    const sticky = try i1And(l, more_than_precision, sticky_raw, loc);
    const top_lsb_bits = try l.emit(.and_, i64_ty, &.{ top64, one }, .{}, .none, loc, false);
    const top_lsb = try l.emit(.icmp, i1_ty, &.{ top_lsb_bits, zero }, .{}, .{ .cmp = .ne }, loc, false);
    const round_condition = try i1Or(l, sticky, top_lsb, loc);
    const round_up = try i1And(l, round_bit, round_condition, loc);
    const round_up_num = try wide_arith.boolToLimb(l, round_up, loc);

    const precision_minus_height = try l.emit(.sub, i64_ty, &.{ precision_const, height }, .{}, .none, loc, false);
    const safe_left = try l.emit(.select, i64_ty, &.{ more_than_precision, zero, precision_minus_height }, .{}, .none, loc, false);
    const aligned_exact = try l.emit(.shl, i64_ty, &.{ top64, safe_left }, .{}, .none, loc, false);
    const aligned = try l.emit(.select, i64_ty, &.{ more_than_precision, top64, aligned_exact }, .{}, .none, loc, false);
    const sig_pre = try l.emit(.add, i64_ty, &.{ aligned, round_up_num }, .{}, .none, loc, false);
    const carry_value = try l.limbConst(@as(u64, 1) << @intCast(format.precision), loc);
    const carried = try l.emit(.icmp, i1_ty, &.{ sig_pre, carry_value }, .{}, .{ .cmp = .eq }, loc, false);
    const sig_shifted = try l.emit(.lshr, i64_ty, &.{ sig_pre, one }, .{}, .none, loc, false);
    const sig = try l.emit(.select, i64_ty, &.{ carried, sig_shifted, sig_pre }, .{}, .none, loc, false);
    const exp_adjust = try l.emit(.select, i64_ty, &.{ carried, one, zero }, .{}, .none, loc, false);

    const height_minus_one = try l.emit(.sub, i64_ty, &.{ height, one }, .{}, .none, loc, false);
    const bias_const = try l.limbConst(format.bias, loc);
    const biased = try l.emit(.add, i64_ty, &.{ height_minus_one, bias_const }, .{}, .none, loc, false);
    const exp_field = try l.emit(.add, i64_ty, &.{ biased, exp_adjust }, .{}, .none, loc, false);
    const max_exp_field = (@as(u64, 1) << @intCast(format.exponent_bits)) - 1;
    const max_exp_const = try l.limbConst(max_exp_field, loc);
    const infinity = try l.emit(.icmp, i1_ty, &.{ exp_field, max_exp_const }, .{}, .{ .cmp = .uge }, loc, false);
    const clamped_exp = try l.emit(.select, i64_ty, &.{ infinity, max_exp_const, exp_field }, .{}, .none, loc, false);

    const mantissa_mask_bits = (@as(u64, 1) << @intCast(format.mantissa_bits)) - 1;
    const mantissa_mask = try l.limbConst(mantissa_mask_bits, loc);
    const mantissa_raw = try l.emit(.and_, i64_ty, &.{ sig, mantissa_mask }, .{}, .none, loc, false);
    const mantissa = try l.emit(.select, i64_ty, &.{ infinity, zero, mantissa_raw }, .{}, .none, loc, false);
    const mantissa_shift = try l.limbConst(format.mantissa_bits, loc);
    const exp_shifted = try l.emit(.shl, i64_ty, &.{ clamped_exp, mantissa_shift }, .{}, .none, loc, false);
    const magnitude_bits = try l.emit(.or_, i64_ty, &.{ exp_shifted, mantissa }, .{}, .none, loc, false);

    var sign_bits = zero;
    if (v.op == .sitofp) {
        const sign_const = try l.limbConst(@as(u64, 1) << @intCast(target_ty.bits - 1), loc);
        sign_bits = try l.emit(.select, i64_ty, &.{ sign, sign_const, zero }, .{}, .none, loc, false);
    }
    const raw_bits = try l.emit(.or_, i64_ty, &.{ sign_bits, magnitude_bits }, .{}, .none, loc, false);
    const is_zero = try l.emit(.icmp, i1_ty, &.{ height, zero }, .{}, .{ .cmp = .eq }, loc, false);
    const final_bits = try l.emit(.select, i64_ty, &.{ is_zero, zero, raw_bits }, .{}, .none, loc, false);

    const result = if (target_ty.bits == 64) blk: {
        const f64_ty = try l.floatType(64);
        break :blk try l.emit(.bitcast, f64_ty, &.{final_bits}, .{}, .none, loc, secret);
    } else blk: {
        const i32_ty = try l.intType(32);
        const f32_ty = try l.floatType(32);
        const bits32 = try l.emit(.trunc, i32_ty, &.{final_bits}, .{}, .none, loc, false);
        break :blk try l.emit(.bitcast, f32_ty, &.{bits32}, .{}, .none, loc, secret);
    };
    result.name = v.name;
    result.source_loc = loc;
    l.reps[v.id] = .{
        .ty = l.origType(v.id),
        .bits = 0,
        .vals = try l.alloc.dupe(*Value, &.{result}),
    };
}

pub fn rewriteFloatToInt(
    l: anytype,
    v: *Value,
    target_bits: u16,
    loc: ?ir.SourceLoc,
    secret: bool,
) Error!void {
    const orig_ty = v.ty;
    if (!orig_ty.isInt()) return error.Unsupported;
    const source_orig = l.origType(v.operands[0].id);
    if (!source_orig.isFloat() or source_orig.isBf16()) return error.Unsupported;
    if (source_orig.bits != 32 and source_orig.bits != 64) return error.Unsupported;
    if (l.limbBits() != 64) return error.Unsupported;

    const source_rep = try l.repOf(v.operands[0]);
    if (source_rep.vals.len != 1) return error.Unsupported;
    const source_val = source_rep.vals[0];
    const i64_ty = try l.intType(64);
    const i1_ty = try l.intType(1);
    const f64_ty = try l.floatType(64);
    const zero = try l.limbConst(0, loc);

    const float64 = if (source_orig.bits == 32)
        try l.emit(.fpext, f64_ty, &.{source_val}, .{}, .none, loc, secret)
    else
        source_val;

    const signed = v.op == .fptosi;
    var sign = try wide_arith.emitI1Const(l, false, loc);
    if (signed) {
        const raw_bits = try l.emit(.bitcast, i64_ty, &.{float64}, .{}, .none, loc, false);
        sign = try l.emit(.icmp, i1_ty, &.{ raw_bits, zero }, .{}, .{ .cmp = .slt }, loc, false);
    }
    var rem = try l.emit(.fabs, f64_ty, &.{float64}, .{}, .none, loc, false);

    const k = l.wideSlotCount(target_bits);
    const limbs = try l.alloc.alloc(*Value, k);
    for (limbs) |*slot| {
        slot.* = zero;
    }
    const top_index: usize = @min(k - 1, 15);
    var index: usize = top_index + 1;
    while (index > 0) {
        index -= 1;
        const shift_amount: u32 = @intCast(64 * index);
        const place_value: f64 = std.math.ldexp(@as(f64, 1.0), @intCast(shift_amount));
        const place_bits: u64 = @bitCast(place_value);
        const place = try emitFloatConst(l, f64_ty, place_bits, loc);
        const scaled = if (index == 0)
            rem
        else blk: {
            const inverse_value: f64 = std.math.ldexp(@as(f64, 1.0), -@as(i32, @intCast(shift_amount)));
            const inverse_bits: u64 = @bitCast(inverse_value);
            const inverse = try emitFloatConst(l, f64_ty, inverse_bits, loc);
            break :blk try l.emit(.fmul, f64_ty, &.{ rem, inverse }, .{}, .none, loc, secret);
        };
        const limb = try l.emit(.fptoui, i64_ty, &.{scaled}, .{}, .none, loc, secret);
        limbs[index] = limb;
        if (index > 0) {
            const limb_float = try l.emit(.uitofp, f64_ty, &.{limb}, .{}, .none, loc, false);
            const product = try l.emit(.fmul, f64_ty, &.{ limb_float, place }, .{}, .none, loc, false);
            rem = try l.emit(.fsub, f64_ty, &.{ rem, product }, .{}, .none, loc, false);
        }
    }

    const masked = try wide_arith.wideMaskTop(l, limbs, target_bits, loc);
    var result_vals = masked;
    if (signed) {
        const negated = try wide_arith.wideNeg(l, masked, target_bits, loc);
        result_vals = try wide_arith.selectWide(l, sign, negated, masked, loc);
    }
    if (result_vals.len > 0) {
        result_vals[0].name = v.name;
    }
    l.reps[v.id] = .{
        .ty = l.origType(v.id),
        .bits = target_bits,
        .vals = result_vals,
    };
}
