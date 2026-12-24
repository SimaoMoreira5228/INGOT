const std = @import("std");
const ir = @import("../ir/mod.zig");
const types = @import("../ir/types.zig");
const val = @import("value.zig");
const wide = @import("wide.zig");

const Type = types.Type;
const Result = val.Result;
const Error = val.Error;

fn poisonTuple(alloc: std.mem.Allocator, ty: *const Type) Error!Result {
    const elements = try alloc.alloc(Result, ty.elems.len);
    for (ty.elems, 0..) |elem_ty, i| {
        elements[i] = val.poisonResult(elem_ty);
    }
    return Result.fromTuple(ty, elements);
}

fn ovfFromTrap(op: ir.Op) ir.Op {
    return switch (op) {
        .add_trap_s => .add_ovf_s,
        .add_trap_u => .add_ovf_u,
        .sub_trap_s => .sub_ovf_s,
        .sub_trap_u => .sub_ovf_u,
        .mul_trap_s => .mul_ovf_s,
        .mul_trap_u => .mul_ovf_u,
        else => unreachable,
    };
}

pub fn evalOvf(alloc: std.mem.Allocator, results: []?Result, v: *ir.Value) Error!Result {
    const ty = v.ty;
    if (!ty.isTuple() or ty.elems.len != 2) return error.TypeMismatch;
    const int_ty = ty.elems[0];
    const flag_ty = ty.elems[1];
    if (!int_ty.isInt() or int_ty.bits == 0 or int_ty.bits > types.max_int_bits) {
        return error.UnsupportedType;
    }

    const lhs = try val.getResult(results, v.operands[0]);
    const rhs = try val.getResult(results, v.operands[1]);
    if (lhs.poison or rhs.poison) return poisonTuple(alloc, ty);

    const elements = try alloc.alloc(Result, 2);
    if (wide.isWideInt(int_ty)) {
        const a = lhs.wide orelse return error.InvalidOperand;
        const b = rhs.wide orelse return error.InvalidOperand;
        const width: u32 = int_ty.bits;
        const out = try alloc.alloc(u64, wide.limbCount(width));
        switch (v.op) {
            .add_ovf_s, .add_ovf_u => wide.addLimbs(a, b, out),
            .sub_ovf_s, .sub_ovf_u => wide.subLimbs(a, b, out),
            .mul_ovf_s, .mul_ovf_u => wide.mulModLimbs(a, b, out),
            else => return error.InvalidOperand,
        }
        wide.maskLimbs(out, width);
        const overflow = switch (v.op) {
            .add_ovf_s => wide.signedAddOverflow(a, b, out, width),
            .add_ovf_u => wide.cmpUnsigned(out, a) < 0,
            .sub_ovf_s => wide.signedSubOverflow(a, b, out, width),
            .sub_ovf_u => wide.cmpUnsigned(a, b) < 0,
            .mul_ovf_s => try wide.mulNswOverflow(alloc, a, b, width),
            .mul_ovf_u => try wide.mulNuwOverflow(alloc, a, b, width),
            else => return error.InvalidOperand,
        };
        elements[0] = wide.makeWideResult(int_ty, out);
        elements[1] = val.makeResult(flag_ty, if (overflow) 1 else 0, false);
        return Result.fromTuple(ty, elements);
    }

    const width: u16 = int_ty.bits;
    const a = val.maskToBits(lhs.bits, width);
    const b = val.maskToBits(rhs.bits, width);
    const raw: u128 = switch (v.op) {
        .add_ovf_s, .add_ovf_u => a +% b,
        .sub_ovf_s, .sub_ovf_u => a -% b,
        .mul_ovf_s, .mul_ovf_u => a *% b,
        else => return error.InvalidOperand,
    };
    const res = val.maskToBits(raw, width);
    const overflow = switch (v.op) {
        .add_ovf_s => val.signedAddOverflow(a, b, res, width),
        .add_ovf_u => res < a,
        .sub_ovf_s => val.signedSubOverflow(a, b, res, width),
        .sub_ovf_u => a < b,
        .mul_ovf_s => val.signedMulOverflow(a, b, width),
        .mul_ovf_u => val.unsignedMulOverflow(a, b, width),
        else => return error.InvalidOperand,
    };
    elements[0] = val.makeResult(int_ty, res, false);
    elements[1] = val.makeResult(flag_ty, if (overflow) 1 else 0, false);
    return Result.fromTuple(ty, elements);
}

pub fn evalTrapArithmetic(alloc: std.mem.Allocator, results: []?Result, v: *ir.Value) Error!Result {
    const ty = v.ty;
    if (!ty.isInt() or ty.bits == 0 or ty.bits > types.max_int_bits) return error.UnsupportedType;
    const lhs = try val.getResult(results, v.operands[0]);
    const rhs = try val.getResult(results, v.operands[1]);
    if (lhs.poison or rhs.poison) return error.UndefinedBehavior;

    const ovf_op = ovfFromTrap(v.op);
    if (wide.isWideInt(ty)) {
        const a = lhs.wide orelse return error.InvalidOperand;
        const b = rhs.wide orelse return error.InvalidOperand;
        const width: u32 = ty.bits;
        const out = try alloc.alloc(u64, wide.limbCount(width));
        switch (ovf_op) {
            .add_ovf_s, .add_ovf_u => wide.addLimbs(a, b, out),
            .sub_ovf_s, .sub_ovf_u => wide.subLimbs(a, b, out),
            .mul_ovf_s, .mul_ovf_u => wide.mulModLimbs(a, b, out),
            else => return error.InvalidOperand,
        }
        wide.maskLimbs(out, width);
        const overflow = switch (ovf_op) {
            .add_ovf_s => wide.signedAddOverflow(a, b, out, width),
            .add_ovf_u => wide.cmpUnsigned(out, a) < 0,
            .sub_ovf_s => wide.signedSubOverflow(a, b, out, width),
            .sub_ovf_u => wide.cmpUnsigned(a, b) < 0,
            .mul_ovf_s => try wide.mulNswOverflow(alloc, a, b, width),
            .mul_ovf_u => try wide.mulNuwOverflow(alloc, a, b, width),
            else => return error.InvalidOperand,
        };
        if (overflow) return error.Trapped;
        return wide.makeWideResult(ty, out);
    }

    const width: u16 = ty.bits;
    const a = val.maskToBits(lhs.bits, width);
    const b = val.maskToBits(rhs.bits, width);
    const raw: u128 = switch (ovf_op) {
        .add_ovf_s, .add_ovf_u => a +% b,
        .sub_ovf_s, .sub_ovf_u => a -% b,
        .mul_ovf_s, .mul_ovf_u => a *% b,
        else => return error.InvalidOperand,
    };
    const res = val.maskToBits(raw, width);
    const overflow = switch (ovf_op) {
        .add_ovf_s => val.signedAddOverflow(a, b, res, width),
        .add_ovf_u => res < a,
        .sub_ovf_s => val.signedSubOverflow(a, b, res, width),
        .sub_ovf_u => a < b,
        .mul_ovf_s => val.signedMulOverflow(a, b, width),
        .mul_ovf_u => val.unsignedMulOverflow(a, b, width),
        else => return error.InvalidOperand,
    };
    if (overflow) return error.Trapped;
    return val.makeResult(ty, res, false);
}

pub fn evalSafeDiv(alloc: std.mem.Allocator, results: []?Result, v: *ir.Value) Error!Result {
    const ty = v.ty;
    if (!ty.isInt() or ty.bits == 0 or ty.bits > types.max_int_bits) return error.UnsupportedType;
    const lhs = try val.getResult(results, v.operands[0]);
    const rhs = try val.getResult(results, v.operands[1]);
    if (rhs.poison) return error.UndefinedBehavior;
    if (lhs.poison) return val.poisonResult(ty);

    const signed = v.op == .sdiv_safe or v.op == .srem_safe;
    if (wide.isWideInt(ty)) {
        return evalWideSafeDiv(alloc, ty, lhs, rhs, v.op, signed, v.flags.exact);
    }

    const width: u16 = ty.bits;
    const a = val.maskToBits(lhs.bits, width);
    const b = val.maskToBits(rhs.bits, width);
    if (b == 0) return val.makeResult(ty, 0, false);
    if (signed) {
        const sa = val.asSigned(a, width);
        const sb = val.asSigned(b, width);
        if (sb == -1 and sa == val.minSigned(width)) return val.makeResult(ty, 0, false);
        if (v.op == .sdiv_safe) {
            const quotient = @divTrunc(sa, sb);
            if (v.flags.exact and @rem(sa, sb) != 0) return val.poisonResult(ty);
            return val.makeResult(ty, @bitCast(quotient), false);
        }
        const remainder = @rem(sa, sb);
        return val.makeResult(ty, @bitCast(remainder), false);
    }
    if (v.op == .udiv_safe) {
        if (v.flags.exact and a % b != 0) return val.poisonResult(ty);
        return val.makeResult(ty, a / b, false);
    }
    return val.makeResult(ty, a % b, false);
}

fn evalWideSafeDiv(
    alloc: std.mem.Allocator,
    ty: *const Type,
    lhs: Result,
    rhs: Result,
    op: ir.Op,
    signed: bool,
    exact: bool,
) Error!Result {
    const width: u32 = ty.bits;
    const a = try wide.getLimbs(lhs);
    const b = try wide.getLimbs(rhs);
    if (wide.isZero(b)) {
        const zero = try alloc.alloc(u64, wide.limbCount(width));
        @memset(zero, 0);
        return wide.makeWideResult(ty, zero);
    }
    if (signed and wide.isMinSigned(a, width) and wide.isAllOnes(b, width)) {
        const zero = try alloc.alloc(u64, wide.limbCount(width));
        @memset(zero, 0);
        return wide.makeWideResult(ty, zero);
    }

    const mag_a = try alloc.alloc(u64, a.len);
    const mag_b = try alloc.alloc(u64, b.len);
    wide.absLimbs(a, mag_a, width);
    wide.absLimbs(b, mag_b, width);
    const dm = try wide.udivmod(alloc, mag_a, mag_b, width);

    if (!signed) {
        if (op == .udiv_safe) {
            if (exact and !wide.isZero(dm.r)) return val.poisonResult(ty);
            return wide.makeWideResult(ty, dm.q);
        }
        return wide.makeWideResult(ty, dm.r);
    }

    if (op == .sdiv_safe) {
        if (exact and !wide.isZero(dm.r)) return val.poisonResult(ty);
        if (wide.getBit(a, width - 1) != wide.getBit(b, width - 1)) {
            wide.negateLimbs(dm.q, width);
        }
        return wide.makeWideResult(ty, dm.q);
    }
    if (wide.getBit(a, width - 1)) wide.negateLimbs(dm.r, width);
    return wide.makeWideResult(ty, dm.r);
}

pub fn evalCheckBounds(results: []?Result, v: *ir.Value) Error!Result {
    const index = try val.getResult(results, v.operands[0]);
    const len = try val.getResult(results, v.operands[1]);
    if (index.poison or len.poison) return error.UndefinedBehavior;

    const ty = v.operands[0].ty;
    if (!ty.isInt() or ty.bits == 0 or ty.bits > types.max_int_bits) return error.UnsupportedType;
    if (wide.isWideInt(ty)) {
        const a = try wide.getLimbs(index);
        const b = try wide.getLimbs(len);
        if (wide.cmpUnsigned(a, b) >= 0) return error.Trapped;
    } else {
        const width: u16 = ty.bits;
        const a = val.maskToBits(index.bits, width);
        const b = val.maskToBits(len.bits, width);
        if (a >= b) return error.Trapped;
    }
    return val.makeResult(v.ty, 0, false);
}

pub fn evalCheckNull(results: []?Result, v: *ir.Value) Error!Result {
    const ptr = try val.getResult(results, v.operands[0]);
    if (ptr.poison) return error.UndefinedBehavior;
    if (!ptr.ty.isPointer()) return error.TypeMismatch;
    if (ptr.bits == 0) return error.Trapped;
    return val.makeResult(v.ty, 0, false);
}
