const std = @import("std");
const types = @import("types.zig");

const Type = types.Type;

pub const max_compare_predicate = 31;

// NOTE: append only, since the binary format stores operations by number.
pub const VectorOp = enum(u8) {
    add_sat_s,
    add_sat_u,
    sub_sat_s,
    sub_sat_u,
    min_s,
    min_u,
    max_s,
    max_u,
    avg_u,
    mul_high_s,
    mul_high_u,
    mul_round_s,
    sign,
    shuffle_bytes,
    permute,
    shl_each,
    lshr_each,
    ashr_each,
    fmin,
    fmax,
    abs,
    sqrt,
    round,
    pack_s,
    pack_u,
    mul_add_words,
    mul_add_bytes,
    mul_even_s,
    mul_even_u,
    sum_abs_diff,
    shl_all,
    lshr_all,
    ashr_all,
    extend_s,
    extend_u,
    convert,
    convert_trunc,
    fcompare,
    move_mask,
    test_zero,
    test_carry,
    // NOTE: each 128-bit half holds the carry-less product of the two operands' low lanes.
    clmul,

    pub fn operandCount(self: VectorOp) usize {
        return switch (self) {
            .abs, .sqrt, .round, .extend_s, .extend_u, .convert, .convert_trunc, .move_mask => 1,
            else => 2,
        };
    }

    // NOTE: the float minimum and maximum are not, as they return the second operand for a NaN.
    pub fn isCommutative(self: VectorOp) bool {
        return switch (self) {
            .add_sat_s, .add_sat_u, .min_s, .min_u, .max_s, .max_u, .avg_u => true,
            .mul_high_s, .mul_high_u, .mul_round_s, .mul_add_words, .mul_even_s, .mul_even_u, .sum_abs_diff => true,
            else => false,
        };
    }

    pub fn immediateLimit(self: VectorOp) u8 {
        return switch (self) {
            .round => 3,
            .fcompare => max_compare_predicate,
            else => 0,
        };
    }
};

fn isInt(elem: *const Type, widths: []const u16) bool {
    return elem.isInt() and std.mem.indexOfScalar(u16, widths, elem.bits) != null;
}

fn isFloat(elem: *const Type) bool {
    return elem.isFloat() and (elem.bits == 32 or elem.bits == 64);
}

// NOTE: every vector is a whole number of 128-bit halves, which the in-lane operations work within.
fn isShape(ty: *const Type) bool {
    if (!ty.isVector() or ty.scalable or ty.elem == null) return false;
    const elem = ty.elem.?;
    if (!isFloat(elem) and !isInt(elem, &.{ 8, 16, 32, 64 })) return false;
    const total = ty.totalBits();
    return total >= 128 and total % 128 == 0;
}

fn sameShape(a: *const Type, b: *const Type) bool {
    return a.lanes == b.lanes and a.elem.?.bits == b.elem.?.bits;
}

fn isI32(ty: *const Type) bool {
    return ty.isInt() and ty.bits == 32;
}

pub fn verify(op: VectorOp, imm: u8, result: *const Type, a: *const Type, b: ?*const Type) !void {
    if (imm > op.immediateLimit()) return error.InvalidOperand;
    if ((b != null) != (op.operandCount() == 2)) return error.InvalidOperandCount;
    if (!isShape(a)) return error.TypeMismatch;

    const elem = a.elem.?;
    const scalar_result = switch (op) {
        .move_mask, .test_zero, .test_carry => true,
        else => false,
    };
    if (scalar_result) {
        if (!isI32(result)) return error.TypeMismatch;
        if (op != .move_mask and !b.?.eql(a)) return error.TypeMismatch;
        if (op == .move_mask and a.lanes > 32) return error.TypeMismatch;
        return;
    }
    if (!isShape(result)) return error.TypeMismatch;
    const out = result.elem.?;

    const valid = switch (op) {
        .add_sat_s, .add_sat_u, .sub_sat_s, .sub_sat_u, .avg_u => isInt(elem, &.{ 8, 16 }),
        .min_s, .min_u, .max_s, .max_u, .abs, .sign => isInt(elem, &.{ 8, 16, 32 }),
        .mul_high_s, .mul_high_u, .mul_round_s => isInt(elem, &.{16}),
        .shuffle_bytes => isInt(elem, &.{8}),
        .clmul => isInt(elem, &.{64}),
        .permute => isInt(elem, &.{32}),
        .shl_each, .lshr_each => isInt(elem, &.{ 32, 64 }),
        .ashr_each => isInt(elem, &.{32}),
        .fmin, .fmax, .sqrt, .round => isFloat(elem),
        .shl_all, .lshr_all => isInt(elem, &.{ 16, 32, 64 }),
        .ashr_all => isInt(elem, &.{ 16, 32 }),
        .pack_s, .pack_u => isInt(elem, &.{ 16, 32 }) and isInt(out, &.{elem.bits / 2}),
        .mul_add_words => isInt(elem, &.{16}) and isInt(out, &.{32}),
        .mul_add_bytes => isInt(elem, &.{8}) and isInt(out, &.{16}),
        .mul_even_s, .mul_even_u => isInt(elem, &.{32}) and isInt(out, &.{64}),
        .sum_abs_diff => isInt(elem, &.{8}) and isInt(out, &.{64}),
        .extend_s, .extend_u => elem.isInt() and out.isInt() and out.bits > elem.bits and result.lanes <= a.lanes,
        .convert => result.lanes == a.lanes and
            ((isFloat(elem) and (isFloat(out) and out.bits != elem.bits or isInt(out, &.{32}))) or
                (isInt(elem, &.{32}) and isFloat(out))),
        .convert_trunc => result.lanes == a.lanes and isFloat(elem) and isInt(out, &.{32}),
        .fcompare => isFloat(elem) and out.isInt() and sameShape(a, result),
        .move_mask, .test_zero, .test_carry => unreachable,
    };
    if (!valid) return error.TypeMismatch;

    switch (op) {
        .shl_all, .lshr_all, .ashr_all => {
            if (!b.?.isInt() or b.?.bits != 64 or !result.eql(a)) return error.TypeMismatch;
        },
        .pack_s, .pack_u => {
            if (!b.?.eql(a) or result.totalBits() != a.totalBits()) return error.TypeMismatch;
        },
        .mul_add_words, .mul_add_bytes, .mul_even_s, .mul_even_u, .sum_abs_diff => {
            if (!b.?.eql(a) or result.totalBits() != a.totalBits()) return error.TypeMismatch;
        },
        .extend_s, .extend_u, .convert, .convert_trunc, .abs, .sqrt, .round => {
            const unary = op == .abs or op == .sqrt or op == .round;
            if (unary and !result.eql(a)) return error.TypeMismatch;
        },
        .fcompare => {
            if (!b.?.eql(a)) return error.TypeMismatch;
        },
        else => {
            if (!b.?.eql(a) or !result.eql(a)) return error.TypeMismatch;
        },
    }
}
