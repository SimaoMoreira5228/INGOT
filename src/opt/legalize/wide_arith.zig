const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const Value = ir.Value;
const Error = error{Unsupported} || std.mem.Allocator.Error;

pub fn wideMaskTop(l: anytype, limbs: []*Value, bits: u16, loc: ?ir.SourceLoc) Error![]*Value {
    const limb = l.limbBits();
    const rem = bits % limb;
    if (rem == 0) return limbs;
    const limb_ty = try l.limbType();
    const mask: u64 = (@as(u64, 1) << @intCast(rem)) - 1;
    const mask_const = try l.emitConstInt(limb_ty, @intCast(mask), loc);
    const out = try l.alloc.dupe(*Value, limbs);
    out[out.len - 1] = try l.emit(.and_, limb_ty, &.{ out[out.len - 1], mask_const }, .{}, .none, loc, false);
    return out;
}

pub fn wideZero(l: anytype, bits: u16, loc: ?ir.SourceLoc) Error![]*Value {
    const limb_ty = try l.limbType();
    const count = l.wideSlotCount(bits);
    const out = try l.alloc.alloc(*Value, count);
    for (out) |*slot| slot.* = try l.emitConstInt(limb_ty, 0, loc);
    return out;
}

pub fn boolToLimb(l: anytype, cond: *Value, loc: ?ir.SourceLoc) Error!*Value {
    const limb_ty = try l.limbType();
    return l.emit(.zext, limb_ty, &.{cond}, .{}, .none, loc, false);
}

pub fn emitBool(l: anytype, op: ir.Op, a: *Value, b: *Value, loc: ?ir.SourceLoc) Error!*Value {
    const i1_ty = try l.intType(1);
    return l.emit(op, i1_ty, &.{ a, b }, .{}, .none, loc, false);
}

pub fn emitI1Const(l: anytype, value: bool, loc: ?ir.SourceLoc) Error!*Value {
    const i1_ty = try l.intType(1);
    return l.emitConstInt(i1_ty, if (value) 1 else 0, loc);
}

pub fn wideAdd(l: anytype, a: []*Value, b: []*Value, bits: u16, loc: ?ir.SourceLoc) Error![]*Value {
    const limb_ty = try l.limbType();
    const k = l.wideSlotCount(bits);
    const out = try l.alloc.alloc(*Value, k);
    var carry: ?*Value = null;
    for (0..k) |i| {
        const s1 = try l.emit(.add, limb_ty, &.{ a[i], b[i] }, .{}, .none, loc, false);
        const c1 = try l.emit(.icmp, try l.intType(1), &.{ s1, a[i] }, .{}, .{ .cmp = .ult }, loc, false);
        const c1_num = try boolToLimb(l, c1, loc);
        if (carry) |cin| {
            const s2 = try l.emit(.add, limb_ty, &.{ s1, cin }, .{}, .none, loc, false);
            const c2 = try l.emit(.icmp, try l.intType(1), &.{ s2, s1 }, .{}, .{ .cmp = .ult }, loc, false);
            const c2_num = try boolToLimb(l, c2, loc);
            out[i] = s2;
            carry = try l.emit(.add, limb_ty, &.{ c1_num, c2_num }, .{}, .none, loc, false);
        } else {
            out[i] = s1;
            carry = c1_num;
        }
    }
    return wideMaskTop(l, out, bits, loc);
}

pub fn wideSub(l: anytype, a: []*Value, b: []*Value, bits: u16, loc: ?ir.SourceLoc) Error![]*Value {
    const limb_ty = try l.limbType();
    const i1_ty = try l.intType(1);
    const k = l.wideSlotCount(bits);
    const out = try l.alloc.alloc(*Value, k);
    var borrow: ?*Value = null;
    for (0..k) |i| {
        const d1 = try l.emit(.sub, limb_ty, &.{ a[i], b[i] }, .{}, .none, loc, false);
        const b1 = try l.emit(.icmp, i1_ty, &.{ a[i], b[i] }, .{}, .{ .cmp = .ult }, loc, false);
        const b1_num = try boolToLimb(l, b1, loc);
        if (borrow) |bin| {
            const d2 = try l.emit(.sub, limb_ty, &.{ d1, bin }, .{}, .none, loc, false);
            const b2 = try l.emit(.icmp, i1_ty, &.{ d1, bin }, .{}, .{ .cmp = .ult }, loc, false);
            const b2_num = try boolToLimb(l, b2, loc);
            out[i] = d2;
            borrow = try l.emit(.add, limb_ty, &.{ b1_num, b2_num }, .{}, .none, loc, false);
        } else {
            out[i] = d1;
            borrow = b1_num;
        }
    }
    return wideMaskTop(l, out, bits, loc);
}

pub fn mulHilo(l: anytype, x: *Value, y: *Value, loc: ?ir.SourceLoc) Error![2]*Value {
    const limb_ty = try l.limbType();
    if (limb_ty.bits != 64) return error.Unsupported;
    const low = try l.emit(.mul, limb_ty, &.{ x, y }, .{}, .none, loc, false);
    const high = try l.emit(.umulh, limb_ty, &.{ x, y }, .{}, .none, loc, false);
    return .{ low, high };
}

fn isZeroLimb(v: *const Value) bool {
    return v.op == .const_int and !v.secret and ir.intConstToU64(v.extra.int_const) == 0;
}

pub fn wideMul(l: anytype, a: []*Value, b: []*Value, bits: u16, loc: ?ir.SourceLoc) Error![]*Value {
    const limb_ty = try l.limbType();
    const k = l.wideSlotCount(bits);
    const out = try l.alloc.alloc(*Value, k);
    for (out) |*slot| slot.* = try l.emitConstInt(limb_ty, 0, loc);
    for (0..k) |i| {
        var carry: ?*Value = null;
        for (0..k - i) |j| {
            const index = i + j;
            // NOTE: nothing reads the high half or the carry out of the top limb.
            const top = index == k - 1;
            var terms: [2]?*Value = .{ null, carry };
            carry = null;
            // NOTE: a zero extended operand has zero high limbs.
            if (!isZeroLimb(a[i]) and !isZeroLimb(b[j])) {
                terms[0] = try l.emit(.mul, limb_ty, &.{ a[i], b[j] }, .{}, .none, loc, false);
                if (!top) carry = try l.emit(.umulh, limb_ty, &.{ a[i], b[j] }, .{}, .none, loc, false);
            }
            for (terms) |found| {
                const term = found orelse continue;
                if (isZeroLimb(out[index])) {
                    out[index] = term;
                    continue;
                }
                const sum = try l.emit(.add, limb_ty, &.{ out[index], term }, .{}, .none, loc, false);
                if (!top) {
                    const over = try l.emit(.icmp, try l.intType(1), &.{ sum, out[index] }, .{}, .{ .cmp = .ult }, loc, false);
                    const one = try boolToLimb(l, over, loc);
                    carry = if (carry) |c| try l.emit(.add, limb_ty, &.{ c, one }, .{}, .none, loc, false) else one;
                }
                out[index] = sum;
            }
        }
    }
    return wideMaskTop(l, out, bits, loc);
}

// NOTE: a known amount picks its source limbs here, with no select per limb at run time.
fn wideShiftConstant(l: anytype, op: ir.Op, source: []*Value, sign_fill: *Value, amount: u64, loc: ?ir.SourceLoc) Error![]*Value {
    const limb_ty = try l.limbType();
    const k = source.len;
    const word: usize = @intCast(@min(amount / 64, k));
    const bit = amount % 64;
    const out = try l.alloc.alloc(*Value, k);
    for (out, 0..) |*slot, i| {
        const near: ?usize = if (op == .shl)
            (if (i >= word) i - word else null)
        else
            (if (i + word < k) i + word else null);
        const main = if (near) |n| source[n] else sign_fill;
        if (bit == 0) {
            slot.* = main;
            continue;
        }
        const far: ?*Value = if (op == .shl)
            (if (i > word) source[i - word - 1] else null)
        else if (i + word + 1 < k)
            source[i + word + 1]
        else if (op == .ashr)
            sign_fill
        else
            null;
        const main_op: ir.Op = if (op == .shl) .shl else .lshr;
        const far_op: ir.Op = if (op == .shl) .lshr else .shl;
        var value: ?*Value = null;
        if (!isZeroLimb(main)) {
            value = try l.emit(main_op, limb_ty, &.{ main, try l.limbConst(bit, loc) }, .{}, .none, loc, false);
        }
        if (far) |other| {
            if (!isZeroLimb(other)) {
                const moved = try l.emit(far_op, limb_ty, &.{ other, try l.limbConst(64 - bit, loc) }, .{}, .none, loc, false);
                value = if (value) |v| try l.emit(.or_, limb_ty, &.{ v, moved }, .{}, .none, loc, false) else moved;
            }
        }
        slot.* = value orelse try l.emitConstInt(limb_ty, 0, loc);
    }
    return out;
}

pub fn wideBitwise(l: anytype, op: ir.Op, a: []*Value, b: []*Value, bits: u16, loc: ?ir.SourceLoc) Error![]*Value {
    const limb_ty = try l.limbType();
    const k = l.wideSlotCount(bits);
    const out = try l.alloc.alloc(*Value, k);
    for (0..k) |i| out[i] = try l.emit(op, limb_ty, &.{ a[i], b[i] }, .{}, .none, loc, false);
    return wideMaskTop(l, out, bits, loc);
}

pub fn wideBitNot(l: anytype, a: *Value, loc: ?ir.SourceLoc) Error!*Value {
    const limb_ty = try l.limbType();
    const one = try l.limbConst(std.math.maxInt(u64), loc);
    return l.emit(.xor, limb_ty, &.{ a, one }, .{}, .none, loc, false);
}

pub fn wideShift(l: anytype, op: ir.Op, a: []*Value, shift_limbs: []*Value, bits: u16, loc: ?ir.SourceLoc) Error![]*Value {
    const limb_ty = try l.limbType();
    const i1_ty = try l.intType(1);
    const k = l.wideSlotCount(bits);
    const sh = shift_limbs[0];
    const zero = try l.emitConstInt(limb_ty, 0, loc);

    var sign_fill: *Value = zero;
    var source = a;
    if (op == .ashr) {
        const rem = bits % l.limbBits();
        const top_index = k - 1;
        const sign_pos: u16 = if (rem == 0) l.limbBits() - 1 else rem - 1;
        const sign_mask: u64 = @as(u64, 1) << @intCast(sign_pos);
        const sign_mask_const = try l.limbConst(sign_mask, loc);
        const masked = try l.emit(.and_, limb_ty, &.{ a[top_index], sign_mask_const }, .{}, .none, loc, false);
        const negative = try l.emit(.icmp, i1_ty, &.{ masked, zero }, .{}, .{ .cmp = .ne }, loc, false);
        const all_ones = try l.limbConst(std.math.maxInt(u64), loc);
        sign_fill = try l.emit(.select, limb_ty, &.{ negative, all_ones, zero }, .{}, .none, loc, false);
        if (rem != 0) {
            const high_mask: u64 = ~((@as(u64, 1) << @intCast(rem)) - 1);
            const high_mask_const = try l.limbConst(high_mask, loc);
            const fill = try l.emit(.and_, limb_ty, &.{ sign_fill, high_mask_const }, .{}, .none, loc, false);
            const extended = try l.alloc.dupe(*Value, a);
            extended[top_index] = try l.emit(.or_, limb_ty, &.{ a[top_index], fill }, .{}, .none, loc, false);
            source = extended;
        }
    }

    if (sh.op == .const_int and !sh.secret) {
        if (ir.intConstToU64(sh.extra.int_const)) |amount| {
            const fill = if (op == .ashr) sign_fill else zero;
            return wideMaskTop(l, try wideShiftConstant(l, op, source, fill, amount, loc), bits, loc);
        }
    }

    const shift6 = try l.limbConst(6, loc);
    const shift63 = try l.limbConst(63, loc);
    const shift64 = try l.limbConst(64, loc);
    const word = try l.emit(.lshr, limb_ty, &.{ sh, shift6 }, .{}, .none, loc, false);
    const bit = try l.emit(.and_, limb_ty, &.{ sh, shift63 }, .{}, .none, loc, false);
    const bit_is_zero = try l.emit(.icmp, i1_ty, &.{ bit, zero }, .{}, .{ .cmp = .eq }, loc, false);
    const raw_inverse = try l.emit(.sub, limb_ty, &.{ shift64, bit }, .{}, .none, loc, false);
    const inverse = try l.emit(.select, limb_ty, &.{ bit_is_zero, zero, raw_inverse }, .{}, .none, loc, false);

    const out = try l.alloc.alloc(*Value, k);
    for (0..k) |i| {
        var acc: *Value = if (op == .ashr) sign_fill else zero;
        for (0..k) |w| {
            const cond = try l.emit(.icmp, i1_ty, &.{ word, try l.limbConst(w, loc) }, .{}, .{ .cmp = .eq }, loc, false);
            var candidate: *Value = zero;
            switch (op) {
                .shl => {
                    if (w <= i) {
                        const src_index = i - w;
                        const left = try l.emit(.shl, limb_ty, &.{ source[src_index], bit }, .{}, .none, loc, false);
                        var right: *Value = zero;
                        if (src_index > 0) {
                            const inv_nonzero = try l.emit(.icmp, i1_ty, &.{ bit_is_zero, try emitI1Const(l, false, loc) }, .{}, .{ .cmp = .eq }, loc, false);
                            const shifted = try l.emit(.lshr, limb_ty, &.{ source[src_index - 1], inverse }, .{}, .none, loc, false);
                            right = try l.emit(.select, limb_ty, &.{ inv_nonzero, shifted, zero }, .{}, .none, loc, false);
                        }
                        candidate = try l.emit(.or_, limb_ty, &.{ left, right }, .{}, .none, loc, false);
                    }
                },
                .lshr => {
                    if (i + w < k) {
                        const src_index = i + w;
                        const right = try l.emit(.lshr, limb_ty, &.{ source[src_index], bit }, .{}, .none, loc, false);
                        var left: *Value = zero;
                        if (src_index + 1 < k) {
                            const inv_nonzero = try l.emit(.icmp, i1_ty, &.{ bit_is_zero, try emitI1Const(l, false, loc) }, .{}, .{ .cmp = .eq }, loc, false);
                            const shifted = try l.emit(.shl, limb_ty, &.{ source[src_index + 1], inverse }, .{}, .none, loc, false);
                            left = try l.emit(.select, limb_ty, &.{ inv_nonzero, shifted, zero }, .{}, .none, loc, false);
                        }
                        candidate = try l.emit(.or_, limb_ty, &.{ right, left }, .{}, .none, loc, false);
                    }
                },
                .ashr => {
                    const src_index = i + w;
                    const low = if (src_index < k) source[src_index] else sign_fill;
                    const high = if (src_index + 1 < k) source[src_index + 1] else sign_fill;
                    const right = try l.emit(.lshr, limb_ty, &.{ low, bit }, .{}, .none, loc, false);
                    const inv_nonzero = try l.emit(.icmp, i1_ty, &.{ bit_is_zero, try emitI1Const(l, false, loc) }, .{}, .{ .cmp = .eq }, loc, false);
                    const shifted = try l.emit(.shl, limb_ty, &.{ high, inverse }, .{}, .none, loc, false);
                    const left = try l.emit(.select, limb_ty, &.{ inv_nonzero, shifted, zero }, .{}, .none, loc, false);
                    candidate = try l.emit(.or_, limb_ty, &.{ right, left }, .{}, .none, loc, false);
                },
                else => return error.Unsupported,
            }
            acc = try l.emit(.select, limb_ty, &.{ cond, candidate, acc }, .{}, .none, loc, false);
        }
        out[i] = acc;
    }
    return wideMaskTop(l, out, bits, loc);
}

pub fn wideBoolNot(l: anytype, v: *Value, loc: ?ir.SourceLoc) Error!*Value {
    return emitBool(l, .xor, v, try emitI1Const(l, true, loc), loc);
}

pub fn wideEqual(l: anytype, a: []*Value, b: []*Value, loc: ?ir.SourceLoc) Error!*Value {
    const i1_ty = try l.intType(1);
    var acc = try l.emit(.icmp, i1_ty, &.{ a[0], b[0] }, .{}, .{ .cmp = .eq }, loc, false);
    for (1..a.len) |i| {
        const next = try l.emit(.icmp, i1_ty, &.{ a[i], b[i] }, .{}, .{ .cmp = .eq }, loc, false);
        acc = try l.emit(.and_, i1_ty, &.{ acc, next }, .{}, .none, loc, false);
    }
    return acc;
}

pub fn wideUnsignedLess(l: anytype, a: []*Value, b: []*Value, loc: ?ir.SourceLoc) Error!*Value {
    const i1_ty = try l.intType(1);
    var acc = try l.emit(.icmp, i1_ty, &.{ a[0], b[0] }, .{}, .{ .cmp = .ult }, loc, false);
    for (1..a.len) |i| {
        const lt = try l.emit(.icmp, i1_ty, &.{ a[i], b[i] }, .{}, .{ .cmp = .ult }, loc, false);
        const eq = try l.emit(.icmp, i1_ty, &.{ a[i], b[i] }, .{}, .{ .cmp = .eq }, loc, false);
        const lower = try l.emit(.and_, i1_ty, &.{ eq, acc }, .{}, .none, loc, false);
        acc = try l.emit(.or_, i1_ty, &.{ lt, lower }, .{}, .none, loc, false);
    }
    return acc;
}

pub fn wideSignedLess(l: anytype, a: []*Value, b: []*Value, bits: u16, loc: ?ir.SourceLoc) Error!*Value {
    const limb_ty = try l.limbType();
    const i1_ty = try l.intType(1);
    const rem = bits % l.limbBits();
    const sign_pos: u16 = if (rem == 0) l.limbBits() - 1 else rem - 1;
    const sign_mask = try l.limbConst(@as(u64, 1) << @intCast(sign_pos), loc);
    const zero = try l.emitConstInt(limb_ty, 0, loc);
    const top = a.len - 1;
    const ma = try l.emit(.and_, limb_ty, &.{ a[top], sign_mask }, .{}, .none, loc, false);
    const mb = try l.emit(.and_, limb_ty, &.{ b[top], sign_mask }, .{}, .none, loc, false);
    const na = try l.emit(.icmp, i1_ty, &.{ ma, zero }, .{}, .{ .cmp = .ne }, loc, false);
    const nb = try l.emit(.icmp, i1_ty, &.{ mb, zero }, .{}, .{ .cmp = .ne }, loc, false);
    const lt_u = try wideUnsignedLess(l, a, b, loc);
    const diff = try l.emit(.xor, i1_ty, &.{ na, nb }, .{}, .none, loc, false);
    const neg_diff = try l.emit(.and_, i1_ty, &.{ na, diff }, .{}, .none, loc, false);
    const same_sign = try wideBoolNot(l, diff, loc);
    const pos_diff = try l.emit(.and_, i1_ty, &.{ lt_u, same_sign }, .{}, .none, loc, false);
    return l.emit(.or_, i1_ty, &.{ neg_diff, pos_diff }, .{}, .none, loc, false);
}

pub fn wideCompare(l: anytype, pred: ir.CmpPred, a: []*Value, b: []*Value, bits: u16, loc: ?ir.SourceLoc) Error!*Value {
    const i1_ty = try l.intType(1);
    const eq = try wideEqual(l, a, b, loc);
    switch (pred) {
        .eq => return eq,
        .ne => return wideBoolNot(l, eq, loc),
        .ult => return wideUnsignedLess(l, a, b, loc),
        .ule => {
            const lt = try wideUnsignedLess(l, a, b, loc);
            return l.emit(.or_, i1_ty, &.{ lt, eq }, .{}, .none, loc, false);
        },
        .ugt => return wideUnsignedLess(l, b, a, loc),
        .uge => {
            const lt = try wideUnsignedLess(l, b, a, loc);
            return l.emit(.or_, i1_ty, &.{ lt, eq }, .{}, .none, loc, false);
        },
        .slt => return wideSignedLess(l, a, b, bits, loc),
        .sle => {
            const lt = try wideSignedLess(l, a, b, bits, loc);
            return l.emit(.or_, i1_ty, &.{ lt, eq }, .{}, .none, loc, false);
        },
        .sgt => return wideSignedLess(l, b, a, bits, loc),
        .sge => {
            const lt = try wideSignedLess(l, b, a, bits, loc);
            return l.emit(.or_, i1_ty, &.{ lt, eq }, .{}, .none, loc, false);
        },
        else => return error.Unsupported,
    }
}

pub fn wideAllOnesConst(l: anytype, bits: u16, loc: ?ir.SourceLoc) Error![]*Value {
    const count = l.wideSlotCount(bits);
    const out = try l.alloc.alloc(*Value, count);
    for (out) |*slot| slot.* = try l.limbConst(std.math.maxInt(u64), loc);
    return wideMaskTop(l, out, bits, loc);
}

pub fn wideOneConst(l: anytype, bits: u16, loc: ?ir.SourceLoc) Error![]*Value {
    const count = l.wideSlotCount(bits);
    const out = try l.alloc.alloc(*Value, count);
    for (out, 0..) |*slot, i| slot.* = try l.limbConst(if (i == 0) 1 else 0, loc);
    return out;
}

pub fn wideNeg(l: anytype, a: []*Value, bits: u16, loc: ?ir.SourceLoc) Error![]*Value {
    const limb_ty = try l.limbType();
    const inverted = try l.alloc.alloc(*Value, a.len);
    const ones = try l.limbConst(std.math.maxInt(u64), loc);
    for (a, 0..) |value, i| {
        inverted[i] = try l.emit(.xor, limb_ty, &.{ value, ones }, .{}, .none, loc, false);
    }
    const one = try wideOneConst(l, bits, loc);
    return wideAdd(l, inverted, one, bits, loc);
}

pub fn selectWide(l: anytype, cond: *Value, if_true: []*Value, if_false: []*Value, loc: ?ir.SourceLoc) Error![]*Value {
    const limb_ty = try l.limbType();
    const out = try l.alloc.alloc(*Value, if_true.len);
    for (0..out.len) |i| {
        out[i] = try l.emit(.select, limb_ty, &.{ cond, if_true[i], if_false[i] }, .{}, .none, loc, false);
    }
    return out;
}
