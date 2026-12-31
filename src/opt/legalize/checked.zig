const std = @import("std");
const ir = @import("../../ir/mod.zig");
const Cursor = @import("cursor.zig").Cursor;
const types = @import("../../ir/types.zig");
const wide_arith = @import("wide_arith.zig");
const wide_ops = @import("wide_ops.zig");
const Value = ir.Value;
const Type = types.Type;
const Error = error{Unsupported} || std.mem.Allocator.Error;

const Computed = struct {
    result: []*Value,
    overflow: *Value,
};

fn isLegalWidth(bits: u16, config: anytype) bool {
    for (config.legal_widths) |width| {
        if (width == bits) return true;
    }
    return false;
}

fn maskBits(bits: u16) u64 {
    if (bits >= 64) return std.math.maxInt(u64);
    return (@as(u64, 1) << @intCast(bits)) - 1;
}

fn toI64(l: anytype, v: *Value, loc: ?ir.SourceLoc) Error!*Value {
    if (v.ty.bits == 64) return v;
    const i64_ty = try l.intType(64);
    return l.emit(.zext, i64_ty, &.{v}, .{}, .none, loc, false);
}

fn fromI64(l: anytype, v: *Value, ty: *const Type, loc: ?ir.SourceLoc) Error!*Value {
    if (ty.bits == 64) return v;
    return l.emit(.trunc, ty, &.{v}, .{}, .none, loc, false);
}

fn maskValue(l: anytype, v: *Value, ty: *const Type, bits: u16, loc: ?ir.SourceLoc) Error!*Value {
    if (bits >= ty.bits) return v;
    const mask = try l.emitConstInt(ty, @intCast(maskBits(bits)), loc);
    return l.emit(.and_, ty, &.{ v, mask }, .{}, .none, loc, false);
}

fn boolNot(l: anytype, value: *Value, loc: ?ir.SourceLoc) Error!*Value {
    return wide_arith.wideBoolNot(l, value, loc);
}

fn boolAnd(l: anytype, a: *Value, b: *Value, loc: ?ir.SourceLoc) Error!*Value {
    return wide_arith.emitBool(l, .and_, a, b, loc);
}

fn boolOr(l: anytype, a: *Value, b: *Value, loc: ?ir.SourceLoc) Error!*Value {
    return wide_arith.emitBool(l, .or_, a, b, loc);
}

fn boolXor(l: anytype, a: *Value, b: *Value, loc: ?ir.SourceLoc) Error!*Value {
    return wide_arith.emitBool(l, .xor, a, b, loc);
}

fn anyNonzero(l: anytype, limbs: []*Value, loc: ?ir.SourceLoc) Error!*Value {
    const zero = try l.limbConst(0, loc);
    const i1_ty = try l.intType(1);
    var acc = try l.emit(.icmp, i1_ty, &.{ limbs[0], zero }, .{}, .{ .cmp = .ne }, loc, false);
    for (limbs[1..]) |limb| {
        const next = try l.emit(.icmp, i1_ty, &.{ limb, zero }, .{}, .{ .cmp = .ne }, loc, false);
        acc = try boolOr(l, acc, next, loc);
    }
    return acc;
}

fn wideMulFull(l: anytype, a: []*Value, b: []*Value, loc: ?ir.SourceLoc) Error![]*Value {
    const limb_ty = try l.limbType();
    const i1_ty = try l.intType(1);
    const k = a.len;
    const out = try l.alloc.alloc(*Value, 2 * k);
    for (out) |*slot| {
        slot.* = try l.limbConst(0, loc);
    }

    for (0..k) |i| {
        var carry: ?*Value = null;
        for (0..k) |j| {
            const index = i + j;
            const product = try wide_arith.mulHilo(l, a[i], b[j], loc);
            const s1 = try l.emit(.add, limb_ty, &.{ out[index], product[0] }, .{}, .none, loc, false);
            const c1 = try l.emit(.icmp, i1_ty, &.{ s1, out[index] }, .{}, .{ .cmp = .ult }, loc, false);
            const c1_num = try wide_arith.boolToLimb(l, c1, loc);
            var sum = s1;
            var c2_num = try l.limbConst(0, loc);
            if (carry) |carry_in| {
                sum = try l.emit(.add, limb_ty, &.{ s1, carry_in }, .{}, .none, loc, false);
                const c2 = try l.emit(.icmp, i1_ty, &.{ sum, s1 }, .{}, .{ .cmp = .ult }, loc, false);
                c2_num = try wide_arith.boolToLimb(l, c2, loc);
            }
            out[index] = sum;
            const carry1 = try l.emit(.add, limb_ty, &.{ product[1], c1_num }, .{}, .none, loc, false);
            carry = try l.emit(.add, limb_ty, &.{ carry1, c2_num }, .{}, .none, loc, false);
        }
        if (carry) |carry_in| {
            out[i + k] = carry_in;
        }
    }
    return out;
}

fn wideMulOverflow(
    l: anytype,
    a: []*Value,
    b: []*Value,
    bits: u16,
    signed: bool,
    loc: ?ir.SourceLoc,
) Error!Computed {
    const k = a.len;
    if (!signed) {
        const full = try wideMulFull(l, a, b, loc);
        const result = try wide_arith.wideMaskTop(l, full[0..k], bits, loc);
        var overflow = try anyNonzero(l, full[k..], loc);
        const rem = bits % l.limbBits();
        if (rem != 0) {
            const high_mask: u64 = ~((@as(u64, 1) << @intCast(rem)) - 1);
            const high_const = try l.limbConst(high_mask, loc);
            const top = try l.emit(.and_, try l.limbType(), &.{ full[k - 1], high_const }, .{}, .none, loc, false);
            const zero = try l.limbConst(0, loc);
            const top_nonzero = try l.emit(.icmp, try l.intType(1), &.{ top, zero }, .{}, .{ .cmp = .ne }, loc, false);
            overflow = try boolOr(l, overflow, top_nonzero, loc);
        }
        return .{ .result = result, .overflow = overflow };
    }

    const sign_a = try wide_ops.wideSign(l, .{ .vals = a }, bits, loc);
    const sign_b = try wide_ops.wideSign(l, .{ .vals = b }, bits, loc);
    const abs_a = try wide_arith.selectWide(l, sign_a, try wide_arith.wideNeg(l, a, bits, loc), a, loc);
    const abs_b = try wide_arith.selectWide(l, sign_b, try wide_arith.wideNeg(l, b, bits, loc), b, loc);
    const full = try wideMulFull(l, abs_a, abs_b, loc);
    const magnitude = try wide_arith.wideMaskTop(l, full[0..k], bits, loc);
    const sign_result = try boolXor(l, sign_a, sign_b, loc);
    const negated = try wide_arith.wideNeg(l, magnitude, bits, loc);
    const result = try wide_arith.selectWide(l, sign_result, negated, magnitude, loc);

    const two_pow = try l.alloc.alloc(*Value, 2 * k);
    for (two_pow) |*slot| {
        slot.* = try l.limbConst(0, loc);
    }
    const bit_pos: u32 = bits - 1;
    const limb_index: usize = @intCast(bit_pos / l.limbBits());
    const bit_shift: u16 = @intCast(bit_pos % l.limbBits());
    two_pow[limb_index] = try l.limbConst(@as(u64, 1) << @intCast(bit_shift), loc);

    const product_fits_pos = try wide_arith.wideUnsignedLess(l, full, two_pow, loc);
    const product_fits_neg = try wide_arith.wideUnsignedLess(l, two_pow, full, loc);
    const pos_overflow = try boolNot(l, product_fits_pos, loc);
    const neg_overflow = product_fits_neg;
    const neg_part = try boolAnd(l, sign_result, neg_overflow, loc);
    const pos_part = try boolAnd(l, try boolNot(l, sign_result, loc), pos_overflow, loc);
    const overflow = try boolOr(l, neg_part, pos_part, loc);
    return .{ .result = result, .overflow = overflow };
}

fn extendFrom(l: anytype, value: *Value, bits: u16, signed: bool, loc: ?ir.SourceLoc) Error!*Value {
    const i64_ty = try l.intType(64);
    if (!signed) {
        const mask = try l.limbConst(maskBits(bits), loc);
        return l.emit(.and_, i64_ty, &.{ value, mask }, .{}, .none, loc, false);
    }
    const shift = try l.limbConst(64 - bits, loc);
    const raised = try l.emit(.shl, i64_ty, &.{ value, shift }, .{}, .none, loc, false);
    return l.emit(.ashr, i64_ty, &.{ raised, shift }, .{}, .none, loc, false);
}

fn promotedMulOverflow(
    l: anytype,
    lhs: *Value,
    rhs: *Value,
    bits: u16,
    signed: bool,
    loc: ?ir.SourceLoc,
) Error!struct { result: *Value, overflow: *Value } {
    const i64_ty = try l.intType(64);
    const i1_ty = try l.intType(1);
    const width = lhs.ty.bits;
    const target_ty = try l.intType(width);
    const a64 = try toI64(l, lhs, loc);
    const b64 = try toI64(l, rhs, loc);
    const mask = maskBits(bits);
    const mask_const = try l.limbConst(mask, loc);
    const zero = try l.limbConst(0, loc);

    if (bits <= 32) {
        const x = try extendFrom(l, a64, bits, signed, loc);
        const y = try extendFrom(l, b64, bits, signed, loc);
        const product = try l.emit(.mul, i64_ty, &.{ x, y }, .{}, .none, loc, false);
        const overflow = if (signed)
            try l.emit(.icmp, i1_ty, &.{ try extendFrom(l, product, bits, true, loc), product }, .{}, .{ .cmp = .ne }, loc, false)
        else
            try l.emit(.icmp, i1_ty, &.{ product, mask_const }, .{}, .{ .cmp = .ugt }, loc, false);
        const masked = try l.emit(.and_, i64_ty, &.{ product, mask_const }, .{}, .none, loc, false);
        const narrowed = try fromI64(l, masked, target_ty, loc);
        const result = try maskValue(l, narrowed, target_ty, bits, loc);
        return .{ .result = result, .overflow = overflow };
    }

    if (!signed) {
        const product = try wide_arith.mulHilo(l, a64, b64, loc);
        const low = product[0];
        const high = product[1];
        const high_nonzero = try l.emit(.icmp, i1_ty, &.{ high, zero }, .{}, .{ .cmp = .ne }, loc, false);
        const high_bits = try l.emit(.and_, i64_ty, &.{ low, try l.limbConst(~mask, loc) }, .{}, .none, loc, false);
        const low_nonzero = try l.emit(.icmp, i1_ty, &.{ high_bits, zero }, .{}, .{ .cmp = .ne }, loc, false);
        const overflow = try boolOr(l, high_nonzero, low_nonzero, loc);
        const masked = try l.emit(.and_, i64_ty, &.{ low, mask_const }, .{}, .none, loc, false);
        const narrowed = try fromI64(l, masked, target_ty, loc);
        const result = try maskValue(l, narrowed, target_ty, bits, loc);
        return .{ .result = result, .overflow = overflow };
    }

    const sign_bit = @as(u64, 1) << @intCast(bits - 1);
    const sign_mask = try l.limbConst(sign_bit, loc);
    const sa_num = try l.emit(.and_, i64_ty, &.{ a64, sign_mask }, .{}, .none, loc, false);
    const sb_num = try l.emit(.and_, i64_ty, &.{ b64, sign_mask }, .{}, .none, loc, false);
    const sign_a = try l.emit(.icmp, i1_ty, &.{ sa_num, zero }, .{}, .{ .cmp = .ne }, loc, false);
    const sign_b = try l.emit(.icmp, i1_ty, &.{ sb_num, zero }, .{}, .{ .cmp = .ne }, loc, false);
    const masked_a = if (bits < 64) try l.emit(.and_, i64_ty, &.{ a64, mask_const }, .{}, .none, loc, false) else a64;
    const masked_b = if (bits < 64) try l.emit(.and_, i64_ty, &.{ b64, mask_const }, .{}, .none, loc, false) else b64;
    const neg_a_num = try l.emit(.sub, i64_ty, &.{ zero, masked_a }, .{}, .none, loc, false);
    const neg_b_num = try l.emit(.sub, i64_ty, &.{ zero, masked_b }, .{}, .none, loc, false);
    const neg_a = try l.emit(.and_, i64_ty, &.{ neg_a_num, mask_const }, .{}, .none, loc, false);
    const neg_b = try l.emit(.and_, i64_ty, &.{ neg_b_num, mask_const }, .{}, .none, loc, false);
    const abs_a = try l.emit(.select, i64_ty, &.{ sign_a, neg_a, masked_a }, .{}, .none, loc, false);
    const abs_b = try l.emit(.select, i64_ty, &.{ sign_b, neg_b, masked_b }, .{}, .none, loc, false);
    const product = try wide_arith.mulHilo(l, abs_a, abs_b, loc);
    const low = product[0];
    const high = product[1];
    const sign_result = try boolXor(l, sign_a, sign_b, loc);
    const two_pow = try l.limbConst(sign_bit, loc);
    const pos_limit = try l.limbConst(sign_bit - 1, loc);
    const limit = try l.emit(.select, i64_ty, &.{ sign_result, two_pow, pos_limit }, .{}, .none, loc, false);
    const high_nonzero = try l.emit(.icmp, i1_ty, &.{ high, zero }, .{}, .{ .cmp = .ne }, loc, false);
    const too_big = try l.emit(.icmp, i1_ty, &.{ low, limit }, .{}, .{ .cmp = .ugt }, loc, false);
    const overflow = try boolOr(l, high_nonzero, too_big, loc);
    const masked = try l.emit(.and_, i64_ty, &.{ low, mask_const }, .{}, .none, loc, false);
    const neg_raw = try l.emit(.sub, i64_ty, &.{ zero, masked }, .{}, .none, loc, false);
    const neg_result = try l.emit(.and_, i64_ty, &.{ neg_raw, mask_const }, .{}, .none, loc, false);
    const result64 = try l.emit(.select, i64_ty, &.{ sign_result, neg_result, masked }, .{}, .none, loc, false);
    const narrowed = try fromI64(l, result64, target_ty, loc);
    const result = try maskValue(l, narrowed, target_ty, bits, loc);
    return .{ .result = result, .overflow = overflow };
}

fn signedOverflow(
    l: anytype,
    op: ir.Op,
    lhs: *Value,
    rhs: *Value,
    result: *Value,
    bits: u16,
    loc: ?ir.SourceLoc,
) Error!*Value {
    const ty = result.ty;
    const i1_ty = try l.intType(1);
    const first = try l.emit(.xor, ty, &.{ lhs, result }, .{}, .none, loc, false);
    const other = if (op == .add) result else lhs;
    const second = try l.emit(.xor, ty, &.{ rhs, other }, .{}, .none, loc, false);
    var both = try l.emit(.and_, ty, &.{ first, second }, .{}, .none, loc, false);
    const zero = try l.emitConstInt(ty, 0, loc);
    if (bits == ty.bits) {
        return l.emit(.icmp, i1_ty, &.{ both, zero }, .{}, .{ .cmp = .slt }, loc, false);
    }

    const sign = try l.emitConstInt(ty, @as(i128, 1) << @intCast(bits - 1), loc);
    both = try l.emit(.and_, ty, &.{ both, sign }, .{}, .none, loc, false);
    return l.emit(.icmp, i1_ty, &.{ both, zero }, .{}, .{ .cmp = .ne }, loc, false);
}

fn compute(
    l: anytype,
    v: *Value,
    bits: u16,
    loc: ?ir.SourceLoc,
    secret: bool,
) Error!Computed {
    const op: ir.Op = switch (v.op) {
        .add_ovf_s, .add_trap_s => .add,
        .add_ovf_u, .add_trap_u => .add,
        .sub_ovf_s, .sub_trap_s => .sub,
        .sub_ovf_u, .sub_trap_u => .sub,
        .mul_ovf_s, .mul_trap_s => .mul,
        .mul_ovf_u, .mul_trap_u => .mul,
        else => return error.Unsupported,
    };
    const signed = switch (v.op) {
        .add_ovf_s,
        .add_trap_s,
        .sub_ovf_s,
        .sub_trap_s,
        .mul_ovf_s,
        .mul_trap_s,
        => true,
        else => false,
    };
    const lhs_rep = try l.repOf(v.operands[0]);
    const rhs_rep = try l.repOf(v.operands[1]);
    if (bits <= l.limbBits()) {
        if (lhs_rep.vals.len != 1 or rhs_rep.vals.len != 1) return error.Unsupported;
        const lhs = lhs_rep.vals[0];
        const rhs = rhs_rep.vals[0];
        const width = lhs.ty.bits;
        const new_ty = try l.intType(width);
        const i1_ty = try l.intType(1);
        if (op == .mul) {
            const mul = try promotedMulOverflow(l, lhs, rhs, bits, signed, loc);
            return .{
                .result = try l.alloc.dupe(*Value, &.{mul.result}),
                .overflow = mul.overflow,
            };
        }

        const raw = try l.emit(op, new_ty, &.{ lhs, rhs }, .{}, .none, loc, secret);
        const result = try maskValue(l, raw, new_ty, bits, loc);
        var overflow: *Value = undefined;
        if (!signed) {
            if (op == .add) {
                overflow = try l.emit(.icmp, i1_ty, &.{ result, lhs }, .{}, .{ .cmp = .ult }, loc, false);
            } else {
                overflow = try l.emit(.icmp, i1_ty, &.{ lhs, rhs }, .{}, .{ .cmp = .ult }, loc, false);
            }
        } else {
            overflow = try signedOverflow(l, op, lhs, rhs, result, bits, loc);
        }
        return .{
            .result = try l.alloc.dupe(*Value, &.{result}),
            .overflow = overflow,
        };
    }

    if (lhs_rep.vals.len != l.wideSlotCount(bits) or rhs_rep.vals.len != lhs_rep.vals.len) {
        return error.Unsupported;
    }
    const lhs = lhs_rep.vals;
    const rhs = rhs_rep.vals;
    if (op == .mul) {
        return wideMulOverflow(l, lhs, rhs, bits, signed, loc);
    }

    const result = if (op == .add)
        try wide_arith.wideAdd(l, lhs, rhs, bits, loc)
    else
        try wide_arith.wideSub(l, lhs, rhs, bits, loc);
    var overflow: *Value = undefined;
    if (!signed) {
        if (op == .add) {
            overflow = try wide_arith.wideUnsignedLess(l, result, lhs, loc);
        } else {
            overflow = try wide_arith.wideUnsignedLess(l, lhs, rhs, loc);
        }
    } else {
        const sa = try wide_ops.wideSign(l, .{ .vals = lhs }, bits, loc);
        const sb = try wide_ops.wideSign(l, .{ .vals = rhs }, bits, loc);
        const sr = try wide_ops.wideSign(l, .{ .vals = result }, bits, loc);
        const same = try boolNot(l, try boolXor(l, sa, sb, loc), loc);
        const changed = try boolXor(l, sr, sa, loc);
        overflow = if (op == .add)
            try boolAnd(l, same, changed, loc)
        else
            try boolAnd(l, try boolXor(l, sa, sb, loc), changed, loc);
    }
    return .{ .result = result, .overflow = overflow };
}

fn flagged(l: anytype, v: *Value, ty: *const Type, loc: ?ir.SourceLoc, secret: bool) Error!Computed {
    const op: ir.Op = switch (v.op) {
        .add_trap_s => .add_ovf_s,
        .add_trap_u => .add_ovf_u,
        .sub_trap_s => .sub_ovf_s,
        .sub_trap_u => .sub_ovf_u,
        .mul_trap_s => .mul_ovf_s,
        .mul_trap_u => .mul_ovf_u,
        else => return error.Unsupported,
    };
    const lhs = try l.repOf(v.operands[0]);
    const rhs = try l.repOf(v.operands[1]);
    if (lhs.vals.len != 1 or rhs.vals.len != 1) return error.Unsupported;

    const flag_ty = try l.intType(1);
    const tuple_ty = try l.tupleType(&.{ ty, flag_ty });
    const checked_op = try l.emit(op, tuple_ty, &.{ lhs.vals[0], rhs.vals[0] }, .{}, .none, loc, secret);
    const result = try l.emitExtract(checked_op, ty, 0, loc, secret);
    const overflow = try l.emitExtract(checked_op, flag_ty, 1, loc, secret);
    return .{
        .result = try l.alloc.dupe(*Value, &.{result}),
        .overflow = overflow,
    };
}

// NOTE: the backend reads overflow from the flags of its own arithmetic.
fn usesFlags(config: anytype, bits: u16) bool {
    return config.arch == .x86_64 and (bits == 32 or bits == 64);
}

pub fn rewriteOverflow(l: anytype, v: *Value, loc: ?ir.SourceLoc, secret: bool) Error!void {
    const orig_ty = v.ty;
    if (!orig_ty.isTuple() or orig_ty.elems.len != 2) return error.Unsupported;
    const result_ty = orig_ty.elems[0];
    if (!result_ty.isInt()) return error.Unsupported;
    if (usesFlags(l.config, result_ty.bits)) return l.defaultValue(v, orig_ty, loc, secret);

    const computed = try compute(l, v, result_ty.bits, loc, secret);
    computed.result[0].name = v.name;
    try l.setOverflowTuple(v.id, computed.result, result_ty, computed.overflow);
}

pub fn rewriteTrap(l: anytype, v: *Value, loc: ?ir.SourceLoc, secret: bool) Error!void {
    const orig_ty = v.ty;
    if (!orig_ty.isInt()) return error.Unsupported;
    const bits = orig_ty.bits;
    const computed = if (usesFlags(l.config, bits))
        try flagged(l, v, orig_ty, loc, secret)
    else
        try compute(l, v, bits, loc, secret);
    const one = try wide_arith.emitI1Const(l, true, loc);
    const check = try l.emit(.check_bounds, try l.voidType(), &.{ computed.overflow, one }, .{}, .none, loc, false);
    check.trap_code = v.trap_code;
    computed.result[0].name = v.name;
    l.reps[v.id] = .{
        .ty = l.origType(v.id),
        .bits = bits,
        .vals = computed.result,
    };
}

pub fn rewriteCheckBounds(l: anytype, v: *Value, loc: ?ir.SourceLoc) Error!void {
    const lhs_orig = l.origType(v.operands[0].id);
    const rhs_orig = l.origType(v.operands[1].id);
    if (!lhs_orig.isInt() or !rhs_orig.isInt()) return error.Unsupported;
    if (!lhs_orig.eql(rhs_orig)) return error.Unsupported;
    const bits = lhs_orig.bits;
    const lhs_rep = try l.repOf(v.operands[0]);
    const rhs_rep = try l.repOf(v.operands[1]);
    const void_ty = try l.voidType();

    if (l.isWideBits(bits)) {
        if (lhs_rep.vals.len != l.wideSlotCount(bits) or rhs_rep.vals.len != lhs_rep.vals.len) {
            return error.Unsupported;
        }
        const less = try wide_arith.wideUnsignedLess(l, lhs_rep.vals, rhs_rep.vals, loc);
        const bad = try boolNot(l, less, loc);
        const one = try wide_arith.emitI1Const(l, true, loc);
        v.operands = try l.ctx().alloc.dupe(*Value, &.{ bad, one });
        v.ty = void_ty;
        try l.func.appendInst(l.block, v);
        try l.setSingle(v.id, v, void_ty);
        return;
    }

    if (!isLegalWidth(bits, l.config)) {
        if (lhs_rep.vals.len != 1 or rhs_rep.vals.len != 1) return error.Unsupported;
        const ty = lhs_rep.vals[0].ty;
        const lhs_masked = try maskValue(l, lhs_rep.vals[0], ty, bits, loc);
        const rhs_masked = try maskValue(l, rhs_rep.vals[0], ty, bits, loc);
        v.operands = try l.ctx().alloc.dupe(*Value, &.{ lhs_masked, rhs_masked });
        v.ty = void_ty;
        try l.func.appendInst(l.block, v);
        try l.setSingle(v.id, v, void_ty);
        return;
    }

    if (lhs_rep.vals.len != 1 or rhs_rep.vals.len != 1) return error.Unsupported;
    v.operands = try l.ctx().alloc.dupe(*Value, &.{ lhs_rep.vals[0], rhs_rep.vals[0] });
    v.ty = void_ty;
    try l.func.appendInst(l.block, v);
    try l.setSingle(v.id, v, void_ty);
}

pub fn lowerNullChecks(func: *ir.Function) !bool {
    var changed = false;
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            if (value.op != .check_null) continue;

            var cursor = Cursor{ .func = func, .block = block, .before = value, .loc = value.source_loc };
            const word = try cursor.intType(8);
            const zero = try cursor.constant(word, 0);
            const address = try cursor.emit(.bitcast, word, &.{value.operands[0]}, .none);
            value.op = .check_bounds;
            value.operands = try func.module.ctx.alloc.dupe(*ir.Value, &.{ zero, address });
            changed = true;
        }
    }
    return changed;
}
