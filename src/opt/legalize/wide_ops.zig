const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const wide_arith = @import("wide_arith.zig");
const Value = ir.Value;
const Error = error{Unsupported} || std.mem.Allocator.Error;

pub fn wideShiftLeftOne(l: anytype, a: []*Value, insert_bit: *Value, bits: u16, loc: ?ir.SourceLoc) Error![]*Value {
    const limb_ty = try l.limbType();
    const one = try l.limbConst(1, loc);
    const sixty_three = try l.limbConst(63, loc);
    const out = try l.alloc.alloc(*Value, a.len);
    for (a, 0..) |value, i| {
        var shifted = try l.emit(.shl, limb_ty, &.{ value, one }, .{}, .none, loc, false);
        if (i > 0) {
            const carry = try l.emit(.lshr, limb_ty, &.{ a[i - 1], sixty_three }, .{}, .none, loc, false);
            shifted = try l.emit(.or_, limb_ty, &.{ shifted, carry }, .{}, .none, loc, false);
        } else {
            shifted = try l.emit(.or_, limb_ty, &.{ shifted, insert_bit }, .{}, .none, loc, false);
        }
        out[i] = shifted;
    }
    return wide_arith.wideMaskTop(l, out, bits, loc);
}

pub fn wideDivModUnsigned(
    l: anytype,
    a: []*Value,
    b: []*Value,
    bits: u16,
    loc: ?ir.SourceLoc,
) Error!struct { q: []*Value, r: []*Value } {
    const limb_ty = try l.limbType();
    const one_limb = try l.limbConst(1, loc);
    const count = l.wideSlotCount(bits);
    var q = try l.alloc.alloc(*Value, count);
    var r = try l.alloc.alloc(*Value, count);
    for (0..count) |i| {
        q[i] = try l.limbConst(0, loc);
        r[i] = try l.limbConst(0, loc);
    }
    var bit_pos: u32 = bits;
    while (bit_pos > 0) {
        bit_pos -= 1;
        const limb_index: usize = @intCast(bit_pos / l.limbBits());
        const shift: u16 = @intCast(bit_pos % l.limbBits());
        const shift_const = try l.limbConst(shift, loc);
        const shifted_bit = try l.emit(.and_, limb_ty, &.{ try l.emit(.lshr, limb_ty, &.{ a[limb_index], shift_const }, .{}, .none, loc, false), one_limb }, .{}, .none, loc, false);
        const shifted_r = try wideShiftLeftOne(l, r, shifted_bit, bits, loc);
        const lt = try wide_arith.wideUnsignedLess(l, shifted_r, b, loc);
        const ge = try wide_arith.wideBoolNot(l, lt, loc);
        const diff = try wide_arith.wideSub(l, shifted_r, b, bits, loc);
        r = try wide_arith.selectWide(l, ge, diff, shifted_r, loc);
        const q_index: usize = @intCast(bit_pos / l.limbBits());
        const q_shift: u16 = @intCast(bit_pos % l.limbBits());
        const bit_value = try l.limbConst(@as(u64, 1) << @intCast(q_shift), loc);
        const candidate = try l.emit(.or_, limb_ty, &.{ q[q_index], bit_value }, .{}, .none, loc, false);
        const new_q = try l.alloc.dupe(*Value, q);
        new_q[q_index] = try l.emit(.select, limb_ty, &.{ ge, candidate, q[q_index] }, .{}, .none, loc, false);
        q = new_q;
    }
    return .{ .q = q, .r = r };
}

pub fn wideDivRem(l: anytype, v: *Value, bits: u16, loc: ?ir.SourceLoc, secret: bool) Error![]*Value {
    _ = secret;
    const a = (try l.repOf(v.operands[0])).vals;
    const b = (try l.repOf(v.operands[1])).vals;
    const count = l.wideSlotCount(bits);
    if (a.len != count or b.len != count) return error.Unsupported;
    const signed = v.op == .sdiv or v.op == .srem or v.op == .sdiv_safe or v.op == .srem_safe;
    const is_rem = v.op == .urem or v.op == .srem or v.op == .urem_safe or v.op == .srem_safe;
    const is_safe = v.op == .udiv_safe or v.op == .sdiv_safe or v.op == .urem_safe or v.op == .srem_safe;
    const zeros = try l.alloc.alloc(*Value, count);
    for (zeros) |*slot| slot.* = try l.limbConst(0, loc);
    var result: []*Value = undefined;
    if (!signed) {
        const dm = try wideDivModUnsigned(l, a, b, bits, loc);
        result = if (is_rem) dm.r else dm.q;
        if (is_safe) {
            const zero_divisor = try wide_arith.wideEqual(l, b, zeros, loc);
            result = try wide_arith.selectWide(l, zero_divisor, zeros, result, loc);
        }
    } else {
        const sign_a = try wideSign(l, .{ .ty = l.origType(v.operands[0].id), .bits = bits, .vals = a }, bits, loc);
        const sign_b = try wideSign(l, .{ .ty = l.origType(v.operands[1].id), .bits = bits, .vals = b }, bits, loc);
        const abs_a = try wide_arith.selectWide(l, sign_a, try wide_arith.wideNeg(l, a, bits, loc), a, loc);
        const abs_b = try wide_arith.selectWide(l, sign_b, try wide_arith.wideNeg(l, b, bits, loc), b, loc);
        const dm = try wideDivModUnsigned(l, abs_a, abs_b, bits, loc);
        const negate = if (is_rem)
            sign_a
        else
            try l.emit(.xor, try l.intType(1), &.{ sign_a, sign_b }, .{}, .none, loc, false);
        const negated = try wide_arith.wideNeg(l, if (is_rem) dm.r else dm.q, bits, loc);
        result = try wide_arith.selectWide(l, negate, negated, if (is_rem) dm.r else dm.q, loc);
        if (is_safe) {
            const zero_divisor = try wide_arith.wideEqual(l, b, zeros, loc);
            const all_ones = try wide_arith.wideAllOnesConst(l, bits, loc);
            const is_neg_one = try wide_arith.wideEqual(l, b, all_ones, loc);
            const min_const = try l.alloc.alloc(*Value, count);
            const min_limb = count - 1;
            const rem = bits % l.limbBits();
            const min_pos: u16 = if (rem == 0) l.limbBits() - 1 else rem - 1;
            for (min_const, 0..) |*slot, i| {
                if (i == min_limb) {
                    slot.* = try l.limbConst(@as(u64, 1) << @intCast(min_pos), loc);
                } else {
                    slot.* = try l.limbConst(0, loc);
                }
            }
            const is_min = try wide_arith.wideEqual(l, a, min_const, loc);
            const overflow = try l.emit(.and_, try l.intType(1), &.{ is_min, is_neg_one }, .{}, .none, loc, false);
            const bad1 = try l.emit(.or_, try l.intType(1), &.{ zero_divisor, overflow }, .{}, .none, loc, false);
            result = try wide_arith.selectWide(l, bad1, zeros, result, loc);
        }
    }
    return result;
}

pub fn wideSign(l: anytype, rep: anytype, bits: u16, loc: ?ir.SourceLoc) Error!*Value {
    const i64_ty = try l.limbType();
    const i1_ty = try l.intType(1);
    const top = rep.vals[rep.vals.len - 1];
    const rem = bits % l.limbBits();
    const pos: u16 = if (rem == 0) l.limbBits() - 1 else rem - 1;
    const mask_const = try l.limbConst(@as(u64, 1) << @intCast(pos), loc);
    const masked = try l.emit(.and_, i64_ty, &.{ top, mask_const }, .{}, .none, loc, false);
    const zero = try l.emitConstInt(i64_ty, 0, loc);
    return l.emit(.icmp, i1_ty, &.{ masked, zero }, .{}, .{ .cmp = .ne }, loc, false);
}

pub fn rewriteWideCompare(l: anytype, v: *Value, loc: ?ir.SourceLoc) Error!void {
    const operand_ty = l.origType(v.operands[0].id);
    const bits = operand_ty.bits;
    const lhs_rep = try l.repOf(v.operands[0]);
    const rhs_rep = try l.repOf(v.operands[1]);
    if (lhs_rep.vals.len == 0 or lhs_rep.vals.len != rhs_rep.vals.len) return error.Unsupported;
    const pred = switch (v.extra) {
        .cmp => |p| p,
        else => return error.Unsupported,
    };
    const result = try wide_arith.wideCompare(l, pred, lhs_rep.vals, rhs_rep.vals, bits, loc);
    result.name = v.name;
    l.reps[v.id] = .{
        .ty = l.origType(v.id),
        .bits = 1,
        .vals = try l.alloc.dupe(*Value, &.{result}),
    };
}

pub fn rewriteWideOperation(l: anytype, v: *Value, bits: u16, loc: ?ir.SourceLoc, secret: bool) Error!void {
    const limb_ty = try l.limbType();
    switch (v.op) {
        .const_int => {
            const bytes = switch (v.extra) {
                .int_const => |b| b,
                else => return error.Unsupported,
            };
            const count = l.wideSlotCount(bits);
            const out = try l.alloc.alloc(*Value, count);
            for (0..count) |i| {
                var value: u64 = 0;
                for (0..8) |b| {
                    const index = i * 8 + b;
                    if (index < bytes.len) {
                        value |= @as(u64, bytes[index]) << @intCast(b * 8);
                    }
                }
                out[i] = try l.limbConst(value, loc);
            }
            const masked = try wide_arith.wideMaskTop(l, out, bits, loc);
            l.reps[v.id] = .{
                .ty = l.origType(v.id),
                .bits = bits,
                .vals = masked,
            };
        },
        .add, .sub, .mul, .and_, .or_, .xor => {
            const lhs = (try l.repOf(v.operands[0])).vals;
            const rhs = (try l.repOf(v.operands[1])).vals;
            if (lhs.len != l.wideSlotCount(bits) or rhs.len != lhs.len) return error.Unsupported;
            const result = switch (v.op) {
                .add => try wide_arith.wideAdd(l, lhs, rhs, bits, loc),
                .sub => try wide_arith.wideSub(l, lhs, rhs, bits, loc),
                .mul => try wide_arith.wideMul(l, lhs, rhs, bits, loc),
                .and_, .or_, .xor => try wide_arith.wideBitwise(l, v.op, lhs, rhs, bits, loc),
                else => unreachable,
            };
            l.reps[v.id] = .{
                .ty = l.origType(v.id),
                .bits = bits,
                .vals = result,
            };
        },
        .shl, .lshr, .ashr => {
            const lhs = (try l.repOf(v.operands[0])).vals;
            const rhs = (try l.repOf(v.operands[1])).vals;
            if (lhs.len != l.wideSlotCount(bits) or rhs.len != lhs.len) return error.Unsupported;
            const result = try wide_arith.wideShift(l, v.op, lhs, rhs, bits, loc);
            l.reps[v.id] = .{
                .ty = l.origType(v.id),
                .bits = bits,
                .vals = result,
            };
        },
        .udiv, .sdiv, .urem, .srem, .udiv_safe, .sdiv_safe, .urem_safe, .srem_safe => {
            const result = try wideDivRem(l, v, bits, loc, secret);
            l.reps[v.id] = .{
                .ty = l.origType(v.id),
                .bits = bits,
                .vals = result,
            };
        },
        .select => {
            const cond_rep = try l.repOf(v.operands[0]);
            const true_rep = try l.repOf(v.operands[1]);
            const false_rep = try l.repOf(v.operands[2]);
            if (cond_rep.vals.len != 1) return error.Unsupported;
            if (true_rep.vals.len != l.wideSlotCount(bits) or false_rep.vals.len != true_rep.vals.len) return error.Unsupported;
            const out = try l.alloc.alloc(*Value, true_rep.vals.len);
            for (0..out.len) |i| {
                out[i] = try l.emit(.select, limb_ty, &.{ cond_rep.vals[0], true_rep.vals[i], false_rep.vals[i] }, .{}, .none, loc, secret);
            }
            l.reps[v.id] = .{
                .ty = l.origType(v.id),
                .bits = bits,
                .vals = try wide_arith.wideMaskTop(l, out, bits, loc),
            };
        },
        .freeze => {
            const operand = try l.repOf(v.operands[0]);
            if (operand.vals.len != l.wideSlotCount(bits)) return error.Unsupported;
            const out = try l.alloc.alloc(*Value, operand.vals.len);
            for (0..out.len) |i| {
                out[i] = try l.emit(.freeze, limb_ty, &.{operand.vals[i]}, .{}, .none, loc, secret);
            }
            l.reps[v.id] = .{
                .ty = l.origType(v.id),
                .bits = bits,
                .vals = try wide_arith.wideMaskTop(l, out, bits, loc),
            };
        },
        .load => {
            const ptr_rep = try l.repOf(v.operands[0]);
            if (ptr_rep.vals.len != 1) return error.Unsupported;
            const memory_extra = v.extra;
            const count = l.wideSlotCount(bits);
            const out = try l.alloc.alloc(*Value, count);
            for (0..count) |i| {
                var address = ptr_rep.vals[0];
                if (i > 0) {
                    const offset = try l.limbConst(@as(u64, i) * 8, loc);
                    const ptr_ty = l.origType(v.operands[0].id);
                    const add = try l.emit(.ptradd, ptr_ty, &.{ address, offset }, .{}, .none, loc, false);
                    address = add;
                }
                out[i] = try l.emit(.load, limb_ty, &.{address}, .{}, memory_extra, loc, secret);
            }
            l.reps[v.id] = .{
                .ty = l.origType(v.id),
                .bits = bits,
                .vals = try wide_arith.wideMaskTop(l, out, bits, loc),
            };
        },
        else => return error.Unsupported,
    }
}

pub fn rewriteWideStore(l: anytype, v: *Value, bits: u16, loc: ?ir.SourceLoc) Error!void {
    const ptr_rep = try l.repOf(v.operands[0]);
    const value_rep = try l.repOf(v.operands[1]);
    if (ptr_rep.vals.len != 1) return error.Unsupported;
    if (value_rep.vals.len != l.wideSlotCount(bits)) return error.Unsupported;
    const memory_extra = v.extra;
    const count = value_rep.vals.len;
    for (0..count) |i| {
        var address = ptr_rep.vals[0];
        if (i > 0) {
            const offset = try l.limbConst(@as(u64, i) * 8, loc);
            const ptr_ty = l.origType(v.operands[0].id);
            address = try l.emit(.ptradd, ptr_ty, &.{ address, offset }, .{}, .none, loc, false);
        }
        _ = try l.emit(.store, try l.voidType(), &.{ address, value_rep.vals[i] }, .{}, memory_extra, loc, false);
    }
    l.reps[v.id] = .{
        .ty = l.origType(v.id),
        .bits = 0,
        .vals = try l.alloc.alloc(*Value, 0),
    };
}
