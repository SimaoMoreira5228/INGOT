const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const wide_arith = @import("wide_arith.zig");
const wide_ops = @import("wide_ops.zig");
const Value = ir.Value;
const Type = types.Type;
const promote = @import("promote.zig");
const Error = promote.Error;
const fromI64 = promote.fromI64;
const maskBits = promote.maskBits;
const maskValue = promote.maskValue;
const maxLegalWidth = promote.maxLegalWidth;
const nextLegalWidth = promote.nextLegalWidth;
const toI64 = promote.toI64;

pub fn signExtensionInfo(
    l: anytype,
    v: *Value,
    from_bits: u16,
    loc: ?ir.SourceLoc,
) !struct { value: *Value, sign: *Value } {
    const i64_ty = try l.intType(64);
    const i1_ty = try l.intType(1);
    const u = try toI64(l, v, loc);
    const sign_mask_value: u64 = @as(u64, 1) << @intCast(from_bits - 1);
    const sign_mask = try l.emitConstInt(i64_ty, @intCast(sign_mask_value), loc);
    const masked = try l.emit(.and_, i64_ty, &.{ u, sign_mask }, .{}, .none, loc, false);
    const zero = try l.emitConstInt(i64_ty, 0, loc);
    const sign = try l.emit(.icmp, i1_ty, &.{ masked, zero }, .{}, .{ .cmp = .ne }, loc, false);
    return .{ .value = u, .sign = sign };
}

pub fn signExtendPromoted(
    l: anytype,
    v: *Value,
    from_bits: u16,
    to_bits: u16,
    to_ty: *const Type,
    loc: ?ir.SourceLoc,
) !*Value {
    const i64_ty = try l.intType(64);
    const u = try toI64(l, v, loc);
    const shift = 64 - from_bits;
    const shift_const = try l.emitConstInt(i64_ty, @intCast(shift), loc);
    const left = try l.emit(.shl, i64_ty, &.{ u, shift_const }, .{}, .none, loc, false);
    const extended = try l.emit(.ashr, i64_ty, &.{ left, shift_const }, .{}, .none, loc, false);
    if (to_bits == 64) return extended;
    return fromI64(l, extended, to_ty, loc);
}

pub fn convertIntValue(
    l: anytype,
    v: *Value,
    from_bits: u16,
    to_bits: u16,
    op: ir.Op,
    loc: ?ir.SourceLoc,
) !*Value {
    const target_width = nextLegalWidth(to_bits, l.config) orelse return error.Unsupported;
    if (target_width > (maxLegalWidth(l.config) orelse 0)) return error.Unsupported;
    const target_ty = try l.intType(target_width);
    const i64_ty = try l.intType(64);
    if (op == .sext) {
        const info = try signExtensionInfo(l, v, from_bits, loc);
        const low = info.value;
        const high_mask: u64 = maskBits(to_bits) & ~maskBits(from_bits);
        const high_const = try l.emitConstInt(i64_ty, @intCast(high_mask), loc);
        const zero = try l.emitConstInt(i64_ty, 0, loc);
        const fill = try l.emit(.select, i64_ty, &.{ info.sign, high_const, zero }, .{}, .none, loc, false);
        const combined = try l.emit(.or_, i64_ty, &.{ low, fill }, .{}, .none, loc, false);
        const narrowed = try fromI64(l, combined, target_ty, loc);
        if (to_bits < target_width) return maskValue(l, narrowed, target_ty, to_bits, loc);
        return narrowed;
    }
    const u = try toI64(l, v, loc);
    var low = u;
    if (to_bits < 64) {
        const mask_const = try l.emitConstInt(i64_ty, @intCast(maskBits(to_bits)), loc);
        low = try l.emit(.and_, i64_ty, &.{ u, mask_const }, .{}, .none, loc, false);
    }
    const narrowed = try fromI64(l, low, target_ty, loc);
    if (to_bits < target_width) return maskValue(l, narrowed, target_ty, to_bits, loc);
    return narrowed;
}

pub fn singleSign(l: anytype, v: *Value, bits: u16, loc: ?ir.SourceLoc) Error!*Value {
    const i64_ty = try l.limbType();
    const i1_ty = try l.intType(1);
    const u = try toI64(l, v, loc);
    const mask_const = try l.limbConst(@as(u64, 1) << @intCast(bits - 1), loc);
    const masked = try l.emit(.and_, i64_ty, &.{ u, mask_const }, .{}, .none, loc, false);
    const zero = try l.emitConstInt(i64_ty, 0, loc);
    return l.emit(.icmp, i1_ty, &.{ masked, zero }, .{}, .{ .cmp = .ne }, loc, false);
}

pub fn convertValue(
    l: anytype,
    source: anytype,
    from_bits: u16,
    to_bits: u16,
    op: ir.Op,
    loc: ?ir.SourceLoc,
) Error![]*Value {
    if (source.vals.len != l.leafCountForType(source.ty)) {
        if (source.ty.isInt() and source.bits != from_bits) return error.Unsupported;
    }
    const limb_bits = l.limbBits();
    if (from_bits <= limb_bits and to_bits <= limb_bits) {
        if (source.vals.len != 1) return error.Unsupported;
        const result = try convertIntValue(l, source.vals[0], from_bits, to_bits, op, loc);
        return l.alloc.dupe(*Value, &.{result});
    }
    const limb_ty = try l.limbType();
    if (to_bits <= limb_bits) {
        if (source.vals.len == 0) return error.Unsupported;
        const low = source.vals[0];
        if (op != .trunc) return error.Unsupported;
        var low64 = low;
        if (to_bits < limb_bits) {
            const mask_const = try l.limbConst(maskBits(to_bits), loc);
            low64 = try l.emit(.and_, limb_ty, &.{ low, mask_const }, .{}, .none, loc, false);
        }
        const target_width = nextLegalWidth(to_bits, l.config) orelse return error.Unsupported;
        if (target_width > limb_bits) return error.Unsupported;
        const target_ty = try l.intType(target_width);
        const narrowed = try fromI64(l, low64, target_ty, loc);
        if (to_bits < target_width) {
            const adjusted = try maskValue(l, narrowed, target_ty, to_bits, loc);
            return l.alloc.dupe(*Value, &.{adjusted});
        }
        return l.alloc.dupe(*Value, &.{narrowed});
    }
    const target_count = l.wideSlotCount(to_bits);
    const out = try l.alloc.alloc(*Value, target_count);
    const zero = try l.emitConstInt(limb_ty, 0, loc);
    const all_ones = try l.limbConst(std.math.maxInt(u64), loc);
    if (from_bits <= limb_bits) {
        if (source.vals.len != 1) return error.Unsupported;
        const source_val = source.vals[0];
        if (op == .sext) {
            const sign = try singleSign(l, source_val, from_bits, loc);
            const fill = try l.emit(.select, limb_ty, &.{ sign, all_ones, zero }, .{}, .none, loc, false);
            if (from_bits < limb_bits) {
                const high_mask: u64 = ~maskBits(from_bits);
                const high_const = try l.limbConst(high_mask, loc);
                const high_fill = try l.emit(.select, limb_ty, &.{ sign, high_const, zero }, .{}, .none, loc, false);
                const low = try toI64(l, source_val, loc);
                out[0] = try l.emit(.or_, limb_ty, &.{ low, high_fill }, .{}, .none, loc, false);
            } else {
                out[0] = source_val;
            }
            for (1..target_count) |i| out[i] = fill;
        } else if (op == .zext) {
            out[0] = try toI64(l, source_val, loc);
            for (1..target_count) |i| out[i] = zero;
        } else {
            return error.Unsupported;
        }
    } else {
        if (source.vals.len != l.wideSlotCount(from_bits)) return error.Unsupported;
        const source_count = source.vals.len;
        var sign: *Value = zero;
        if (op == .sext) sign = try wide_ops.wideSign(l, source, from_bits, loc);
        const fill = if (op == .sext)
            try l.emit(.select, limb_ty, &.{ sign, all_ones, zero }, .{}, .none, loc, false)
        else
            zero;
        for (0..target_count) |j| {
            if (j < source_count) {
                var value = source.vals[j];
                if (op == .sext and j == source_count - 1) {
                    const rem = from_bits % l.limbBits();
                    if (rem != 0) {
                        const high_mask: u64 = ~((@as(u64, 1) << @intCast(rem)) - 1);
                        const high_const = try l.limbConst(high_mask, loc);
                        const high_fill = try l.emit(.select, limb_ty, &.{ sign, high_const, zero }, .{}, .none, loc, false);
                        value = try l.emit(.or_, limb_ty, &.{ value, high_fill }, .{}, .none, loc, false);
                    }
                }
                out[j] = value;
            } else {
                out[j] = fill;
            }
        }
    }
    return wide_arith.wideMaskTop(l, out, to_bits, loc);
}

pub fn rewriteIntCompare(l: anytype, v: *Value, loc: ?ir.SourceLoc) !void {
    const operand_ty = l.origType(v.operands[0].id);
    const bits = operand_ty.bits;
    if (l.isWideBits(bits)) return wide_ops.rewriteWideCompare(l, v, loc);
    const width = nextLegalWidth(bits, l.config) orelse return error.Unsupported;
    if (width > (maxLegalWidth(l.config) orelse 0)) return error.Unsupported;
    const new_ty = try l.intType(width);
    const i1_ty = try l.intType(1);
    const lhs_rep = try l.repOf(v.operands[0]);
    const rhs_rep = try l.repOf(v.operands[1]);
    if (lhs_rep.vals.len != 1 or rhs_rep.vals.len != 1) return error.Unsupported;
    const lhs = lhs_rep.vals[0];
    const rhs = rhs_rep.vals[0];
    const pred = switch (v.extra) {
        .cmp => |p| p,
        else => return error.Unsupported,
    };
    const signed = pred == .slt or pred == .sle or pred == .sgt or pred == .sge;
    var cmp_lhs = lhs;
    var cmp_rhs = rhs;
    if (signed) {
        cmp_lhs = try signExtendPromoted(l, lhs, bits, width, new_ty, loc);
        cmp_rhs = try signExtendPromoted(l, rhs, bits, width, new_ty, loc);
    }
    v.ty = i1_ty;
    v.operands = try l.ctx().alloc.dupe(*Value, &.{ cmp_lhs, cmp_rhs });
    v.flags = .{};
    v.extra = .{ .cmp = pred };
    try l.func.appendInst(l.block, v);
    try l.setSingle(v.id, v, operand_ty);
}

pub fn rewriteIntConversion(l: anytype, v: *Value, loc: ?ir.SourceLoc) !void {
    const source = v.operands[0];
    const from_bits = l.origType(source.id).bits;
    const to_bits = l.origType(v.id).bits;
    const source_rep = try l.repOf(source);
    const vals = try convertValue(l, source_rep, from_bits, to_bits, v.op, loc);
    if (vals.len > 0) {
        vals[0].name = v.name;
        vals[0].source_loc = loc;
    }
    l.reps[v.id] = .{
        .ty = l.origType(v.id),
        .bits = to_bits,
        .vals = vals,
    };
}

pub fn rewritePointerAdd(l: anytype, v: *Value, loc: ?ir.SourceLoc) !void {
    const offset_ty = l.origType(v.operands[1].id);
    const bits = offset_ty.bits;
    const base_rep = try l.repOf(v.operands[0]);
    const offset_rep = try l.repOf(v.operands[1]);
    if (base_rep.vals.len != 1 or offset_rep.vals.len == 0) return error.Unsupported;
    var signed_offset = offset_rep.vals[0];
    if (!l.isWideBits(bits)) {
        const width = nextLegalWidth(bits, l.config) orelse return error.Unsupported;
        if (width > (maxLegalWidth(l.config) orelse 0)) return error.Unsupported;
        const new_ty = try l.intType(width);
        if (offset_rep.vals.len != 1) return error.Unsupported;
        signed_offset = try signExtendPromoted(l, offset_rep.vals[0], bits, width, new_ty, loc);
    }
    v.operands = try l.ctx().alloc.dupe(*Value, &.{ base_rep.vals[0], signed_offset });
    try l.func.appendInst(l.block, v);
    try l.setSingle(v.id, v, v.ty);
}
