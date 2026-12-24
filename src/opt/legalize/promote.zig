const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const wide_arith = @import("wide_arith.zig");
const wide_ops = @import("wide_ops.zig");
const checked = @import("checked.zig");
const float_convert = @import("float_convert.zig");
const Value = ir.Value;
const Type = types.Type;
const Error = error{Unsupported} || std.mem.Allocator.Error;

fn isLegalWidth(bits: u16, config: anytype) bool {
    for (config.legal_widths) |width| {
        if (width == bits) return true;
    }
    return false;
}

fn typeNeedsLegalization(ty: *const Type, config: anytype) bool {
    if (ty.isInt()) {
        for (config.legal_widths) |width| {
            if (width == ty.bits) return false;
        }
        return true;
    }
    if (ty.isTuple()) {
        for (ty.elems) |elem| {
            if (typeNeedsLegalization(elem, config)) return true;
        }
    }
    return false;
}

fn nextLegalWidth(bits: u16, config: anytype) ?u16 {
    var best: ?u16 = null;
    for (config.legal_widths) |width| {
        if (width < bits) continue;
        if (best == null or width < best.?) best = width;
    }
    return best;
}

fn maxLegalWidth(config: anytype) ?u16 {
    var best: u16 = 0;
    for (config.legal_widths) |width| {
        if (width > best) best = width;
    }
    if (best == 0) return null;
    return best;
}

pub fn maskBits(bits: u16) u64 {
    if (bits >= 64) return std.math.maxInt(u64);
    return (@as(u64, 1) << @intCast(bits)) - 1;
}

pub fn maskValue(l: anytype, v: *Value, result_ty: *const Type, bits: u16, loc: ?ir.SourceLoc) !*Value {
    const mask = maskBits(bits);
    const mask_const = try l.emitConstInt(result_ty, @intCast(mask), loc);
    return l.emit(.and_, result_ty, &.{ v, mask_const }, .{}, .none, loc, false);
}

pub fn toI64(l: anytype, v: *Value, loc: ?ir.SourceLoc) !*Value {
    const ty = v.ty;
    if (!ty.isInt()) return error.Unsupported;
    if (ty.bits == 64) return v;
    const i64_ty = try l.intType(64);
    return l.emit(.zext, i64_ty, &.{v}, .{}, .none, loc, false);
}

pub fn fromI64(l: anytype, v: *Value, ty: *const Type, loc: ?ir.SourceLoc) !*Value {
    if (ty.bits == 64) return v;
    return l.emit(.trunc, ty, &.{v}, .{}, .none, loc, false);
}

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

fn isCheckedOverflow(op: ir.Op) bool {
    return switch (op) {
        .add_ovf_s,
        .add_ovf_u,
        .sub_ovf_s,
        .sub_ovf_u,
        .mul_ovf_s,
        .mul_ovf_u,
        => true,
        else => false,
    };
}

fn isCheckedTrap(op: ir.Op) bool {
    return switch (op) {
        .add_trap_s,
        .add_trap_u,
        .sub_trap_s,
        .sub_trap_u,
        .mul_trap_s,
        .mul_trap_u,
        => true,
        else => false,
    };
}

pub fn rewriteValue(l: anytype, v: *Value) !void {
    const orig_ty = v.ty;
    const loc = v.source_loc;
    const secret = v.secret;

    if (v.op == .extract) {
        const source = v.operands[0];
        if (source.id < l.tuple_reps.len) {
            if (l.tuple_reps[source.id]) |tr| {
                const index = switch (v.extra) {
                    .extract_index => |i| i,
                    else => return error.Unsupported,
                };
                if (index >= tr.ranges.len) return error.Unsupported;
                const range = tr.ranges[index];
                const vals = try l.alloc.alloc(*Value, range.len);
                for (0..range.len) |i| vals[i] = tr.flat[range.start + i];
                l.reps[v.id] = .{
                    .ty = l.origType(v.id),
                    .bits = range.bits,
                    .vals = vals,
                };
                return;
            }
        }
    }
    if (isCheckedOverflow(v.op)) {
        try checked.rewriteOverflow(l, v, loc, secret);
        return;
    }
    if (isCheckedTrap(v.op)) {
        try checked.rewriteTrap(l, v, loc, secret);
        return;
    }
    if (v.op == .check_bounds) {
        try checked.rewriteCheckBounds(l, v, loc);
        return;
    }
    if (v.op == .store) {
        const value_ty = l.origType(v.operands[1].id);
        if (value_ty.isInt() and l.isWideBits(value_ty.bits)) {
            try wide_ops.rewriteWideStore(l, v, value_ty.bits, loc);
            return;
        }
    }
    if (v.op == .alloca) {
        const info = switch (v.extra) {
            .alloca => |a| a,
            else => return error.Unsupported,
        };
        if (info.elem_ty.isInt() and l.isWideBits(info.elem_ty.bits)) {
            const limb_ty = try l.limbType();
            const k = l.wideSlotCount(info.elem_ty.bits);
            var count_value: u64 = 1;
            if (v.operands.len == 1) {
                const count_rep = try l.repOf(v.operands[0]);
                if (count_rep.vals.len != 1 or count_rep.vals[0].op != .const_int) return error.Unsupported;
                const bytes = switch (count_rep.vals[0].extra) {
                    .int_const => |b| b,
                    else => return error.Unsupported,
                };
                count_value = ir.intConstToU64(bytes) orelse return error.Unsupported;
            } else if (v.operands.len != 0) {
                return error.Unsupported;
            }
            const total = std.math.mul(u64, count_value, k) catch return error.Unsupported;
            if (total > std.math.maxInt(u32)) return error.Unsupported;
            const count_const = try l.emitConstInt(limb_ty, @intCast(total), loc);
            var copy = info;
            copy.elem_ty = limb_ty;
            v.extra = .{ .alloca = copy };
            v.operands = try l.ctx().alloc.dupe(*Value, &.{count_const});
            try l.func.appendInst(l.block, v);
            try l.setSingle(v.id, v, v.ty);
            return;
        }
    }

    if (orig_ty.isTuple()) {
        if (typeNeedsLegalization(orig_ty, l.config)) return error.Unsupported;
        if (v.op == .extract) {
            const source = v.operands[0];
            if (source.ty.isTuple()) {
                v.operands = try l.ctx().alloc.dupe(*Value, &.{source});
                try l.func.appendInst(l.block, v);
                try l.setSingle(v.id, v, orig_ty);
                return;
            }
        }
        try l.defaultValue(v, orig_ty, loc, secret);
        return;
    }

    if (v.op == .icmp) {
        const operand_ty = l.origType(v.operands[0].id);
        if (operand_ty.isInt() and !isLegalWidth(operand_ty.bits, l.config)) {
            try rewriteIntCompare(l, v, loc);
            return;
        }
    }
    if (v.op == .sext or v.op == .zext or v.op == .trunc) {
        const source_ty = l.origType(v.operands[0].id);
        if ((source_ty.isInt() and !isLegalWidth(source_ty.bits, l.config)) or
            (orig_ty.isInt() and !isLegalWidth(orig_ty.bits, l.config)))
        {
            try rewriteIntConversion(l, v, loc);
            return;
        }
    }
    if (v.op == .ptradd or v.op == .ref_derive) {
        const offset_ty = l.origType(v.operands[1].id);
        if (offset_ty.isInt() and !isLegalWidth(offset_ty.bits, l.config)) {
            try rewritePointerAdd(l, v, loc);
            return;
        }
    }
    if (v.op == .sitofp or v.op == .uitofp) {
        const source = v.operands[0];
        const source_ty = l.origType(source.id);
        const src_bits = source_ty.bits;
        if (source_ty.isInt() and l.isWideBits(src_bits)) {
            try float_convert.rewriteIntToFloat(l, v, src_bits, loc, secret);
            return;
        }
        if (source_ty.isInt() and !isLegalWidth(src_bits, l.config)) {
            const src_w = nextLegalWidth(src_bits, l.config) orelse return error.Unsupported;
            if (src_w > (maxLegalWidth(l.config) orelse 0)) return error.Unsupported;
            const src_rep = try l.repOf(source);
            if (src_rep.vals.len != 1) return error.Unsupported;
            const src_ty = try l.intType(src_w);
            const operand = if (v.op == .sitofp)
                try signExtendPromoted(l, src_rep.vals[0], src_bits, src_w, src_ty, loc)
            else
                src_rep.vals[0];
            v.operands = try l.ctx().alloc.dupe(*Value, &.{operand});
            v.flags = .{};
            try l.func.appendInst(l.block, v);
            try l.setSingle(v.id, v, orig_ty);
            return;
        }
    }
    if (v.op == .fptosi or v.op == .fptoui) {
        if (!orig_ty.isInt()) return error.Unsupported;
        if (l.isWideBits(orig_ty.bits)) {
            try float_convert.rewriteFloatToInt(l, v, orig_ty.bits, loc, secret);
            return;
        }
        if (!isLegalWidth(orig_ty.bits, l.config)) {
            const bits = orig_ty.bits;
            const width = nextLegalWidth(bits, l.config) orelse return error.Unsupported;
            if (width > (maxLegalWidth(l.config) orelse 0)) return error.Unsupported;
            const new_ty = try l.intType(width);
            const source = v.operands[0];
            const source_rep = try l.repOf(source);
            if (source_rep.vals.len != 1) return error.Unsupported;
            const raw = try l.emit(v.op, new_ty, &.{source_rep.vals[0]}, .{}, .none, loc, secret);
            const mask_const = try l.emitConstInt(new_ty, @intCast(maskBits(bits)), loc);
            v.op = .and_;
            v.ty = new_ty;
            v.operands = try l.ctx().alloc.dupe(*Value, &.{ raw, mask_const });
            v.flags = .{};
            v.extra = .none;
            try l.func.appendInst(l.block, v);
            try l.setSingle(v.id, v, v.ty);
            return;
        }
    }
    if (v.op == .bitcast) {
        const source_ty = l.origType(v.operands[0].id);
        if ((source_ty.isInt() and !isLegalWidth(source_ty.bits, l.config)) or
            (orig_ty.isInt() and !isLegalWidth(orig_ty.bits, l.config)))
        {
            if (source_ty.isInt() and orig_ty.isInt() and source_ty.bits == orig_ty.bits) {
                const source_rep = try l.repOf(v.operands[0]);
                if (source_rep.vals.len != 1) return error.Unsupported;
                l.reps[v.id] = .{
                    .ty = orig_ty,
                    .bits = orig_ty.bits,
                    .vals = try l.alloc.dupe(*Value, &.{source_rep.vals[0]}),
                };
                return;
            }
            return error.Unsupported;
        }
    }
    if (!orig_ty.isInt() or isLegalWidth(orig_ty.bits, l.config)) {
        try l.defaultValue(v, orig_ty, loc, secret);
        return;
    }

    const bits = orig_ty.bits;
    if (l.isWideBits(bits)) {
        try wide_ops.rewriteWideOperation(l, v, bits, loc, secret);
        return;
    }
    const width = nextLegalWidth(bits, l.config) orelse return error.Unsupported;
    if (width > (maxLegalWidth(l.config) orelse 0)) return error.Unsupported;

    const new_ty = try l.intType(width);
    const i1_ty = try l.intType(1);

    switch (v.op) {
        .const_int => {
            const bytes = switch (v.extra) {
                .int_const => |b| b,
                else => return error.Unsupported,
            };
            const owned = ir.canonicalIntConst(l.ctx().alloc, new_ty, bytes) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Unsupported,
            };
            v.ty = new_ty;
            v.operands = &.{};
            v.flags = .{};
            v.extra = .{ .int_const = owned };
            try l.func.appendInst(l.block, v);
            try l.setSingle(v.id, v, v.ty);
        },
        .add, .sub, .mul, .and_, .or_, .xor => {
            const lhs = (try l.repOf(v.operands[0])).vals[0];
            const rhs = (try l.repOf(v.operands[1])).vals[0];
            if (v.op == .and_ or v.op == .or_ or v.op == .xor) {
                v.ty = new_ty;
                v.operands = try l.ctx().alloc.dupe(*Value, &.{ lhs, rhs });
                v.flags = .{};
                v.extra = .none;
                try l.func.appendInst(l.block, v);
                try l.setSingle(v.id, v, v.ty);
                return;
            }
            const raw = try l.emit(v.op, new_ty, &.{ lhs, rhs }, .{}, .none, loc, secret);
            const mask_const = try l.emitConstInt(new_ty, @intCast(maskBits(bits)), loc);
            v.op = .and_;
            v.ty = new_ty;
            v.operands = try l.ctx().alloc.dupe(*Value, &.{ raw, mask_const });
            v.flags = .{};
            v.extra = .none;
            v.trap_code = 0;
            try l.func.appendInst(l.block, v);
            try l.setSingle(v.id, v, v.ty);
        },
        .udiv, .urem, .udiv_safe, .urem_safe => {
            const lhs = (try l.repOf(v.operands[0])).vals[0];
            const rhs = (try l.repOf(v.operands[1])).vals[0];
            const raw = try l.emit(v.op, new_ty, &.{ lhs, rhs }, .{}, .none, loc, secret);
            const mask_const = try l.emitConstInt(new_ty, @intCast(maskBits(bits)), loc);
            v.op = .and_;
            v.ty = new_ty;
            v.operands = try l.ctx().alloc.dupe(*Value, &.{ raw, mask_const });
            v.flags = .{};
            v.extra = .none;
            try l.func.appendInst(l.block, v);
            try l.setSingle(v.id, v, v.ty);
        },
        .sdiv, .srem, .sdiv_safe, .srem_safe => {
            const lhs = (try l.repOf(v.operands[0])).vals[0];
            const rhs = (try l.repOf(v.operands[1])).vals[0];
            const signed_lhs = try signExtendPromoted(l, lhs, bits, width, new_ty, loc);
            const signed_rhs = try signExtendPromoted(l, rhs, bits, width, new_ty, loc);
            const raw = try l.emit(v.op, new_ty, &.{ signed_lhs, signed_rhs }, .{}, .none, loc, secret);
            var result = raw;
            if (v.op == .sdiv_safe or v.op == .srem_safe) {
                const min_const = try l.emitConstInt(new_ty, @intCast(@as(u64, 1) << @intCast(bits - 1)), loc);
                const neg_one_const = try l.emitConstInt(new_ty, @intCast(maskBits(bits)), loc);
                const is_min = try l.emit(.icmp, i1_ty, &.{ lhs, min_const }, .{}, .{ .cmp = .eq }, loc, false);
                const is_neg_one = try l.emit(.icmp, i1_ty, &.{ rhs, neg_one_const }, .{}, .{ .cmp = .eq }, loc, false);
                const both = try l.emit(.and_, i1_ty, &.{ is_min, is_neg_one }, .{}, .none, loc, false);
                const zero = try l.emitConstInt(new_ty, 0, loc);
                result = try l.emit(.select, new_ty, &.{ both, zero, raw }, .{}, .none, loc, secret);
            }
            const mask_const = try l.emitConstInt(new_ty, @intCast(maskBits(bits)), loc);
            v.op = .and_;
            v.ty = new_ty;
            v.operands = try l.ctx().alloc.dupe(*Value, &.{ result, mask_const });
            v.flags = .{};
            v.extra = .none;
            try l.func.appendInst(l.block, v);
            try l.setSingle(v.id, v, v.ty);
        },
        .shl, .lshr => {
            const lhs = (try l.repOf(v.operands[0])).vals[0];
            const rhs = (try l.repOf(v.operands[1])).vals[0];
            const raw = try l.emit(v.op, new_ty, &.{ lhs, rhs }, .{}, .none, loc, secret);
            const mask_const = try l.emitConstInt(new_ty, @intCast(maskBits(bits)), loc);
            v.op = .and_;
            v.ty = new_ty;
            v.operands = try l.ctx().alloc.dupe(*Value, &.{ raw, mask_const });
            v.flags = .{};
            v.extra = .none;
            try l.func.appendInst(l.block, v);
            try l.setSingle(v.id, v, v.ty);
        },
        .ashr => {
            const lhs = (try l.repOf(v.operands[0])).vals[0];
            const rhs = (try l.repOf(v.operands[1])).vals[0];
            const signed_lhs = try signExtendPromoted(l, lhs, bits, width, new_ty, loc);
            const raw = try l.emit(.ashr, new_ty, &.{ signed_lhs, rhs }, .{}, .none, loc, secret);
            const mask_const = try l.emitConstInt(new_ty, @intCast(maskBits(bits)), loc);
            v.op = .and_;
            v.ty = new_ty;
            v.operands = try l.ctx().alloc.dupe(*Value, &.{ raw, mask_const });
            v.flags = .{};
            v.extra = .none;
            try l.func.appendInst(l.block, v);
            try l.setSingle(v.id, v, v.ty);
        },
        .icmp => {
            const lhs = (try l.repOf(v.operands[0])).vals[0];
            const rhs = (try l.repOf(v.operands[1])).vals[0];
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
            try l.setSingle(v.id, v, orig_ty);
        },
        .sext, .zext, .trunc => {
            const source = v.operands[0];
            const from_bits = l.origType(source.id).bits;
            const from_rep = try l.repOf(source);
            if (from_rep.vals.len != 1) return error.Unsupported;
            const result = try convertIntValue(l, from_rep.vals[0], from_bits, bits, v.op, loc);
            result.name = v.name;
            result.source_loc = loc;
            l.reps[v.id] = .{ .ty = orig_ty, .bits = bits, .vals = try l.ctx().alloc.dupe(*Value, &.{result}) };
        },
        .select => {
            const cond = (try l.repOf(v.operands[0])).vals[0];
            const if_true = (try l.repOf(v.operands[1])).vals[0];
            const if_false = (try l.repOf(v.operands[2])).vals[0];
            v.ty = new_ty;
            v.operands = try l.ctx().alloc.dupe(*Value, &.{ cond, if_true, if_false });
            v.flags = .{};
            try l.func.appendInst(l.block, v);
            try l.setSingle(v.id, v, v.ty);
        },
        .freeze => {
            const operand = (try l.repOf(v.operands[0])).vals[0];
            v.ty = new_ty;
            v.operands = try l.ctx().alloc.dupe(*Value, &.{operand});
            v.flags = .{};
            try l.func.appendInst(l.block, v);
            try l.setSingle(v.id, v, v.ty);
        },
        .ptradd, .ref_derive => {
            const base = (try l.repOf(v.operands[0])).vals[0];
            const offset_rep = try l.repOf(v.operands[1]);
            if (offset_rep.vals.len != 1) return error.Unsupported;
            const signed_offset = try signExtendPromoted(l, offset_rep.vals[0], bits, width, new_ty, loc);
            v.operands = try l.ctx().alloc.dupe(*Value, &.{ base, signed_offset });
            try l.func.appendInst(l.block, v);
            try l.setSingle(v.id, v, orig_ty);
        },
        .load => {
            const ptr = (try l.repOf(v.operands[0])).vals[0];
            const memory_extra = v.extra;
            const raw = try l.emit(.load, new_ty, &.{ptr}, .{}, memory_extra, loc, secret);
            const mask_const = try l.emitConstInt(new_ty, @intCast(maskBits(bits)), loc);
            v.op = .and_;
            v.ty = new_ty;
            v.operands = try l.ctx().alloc.dupe(*Value, &.{ raw, mask_const });
            v.flags = .{};
            v.extra = .none;
            try l.func.appendInst(l.block, v);
            try l.setSingle(v.id, v, v.ty);
        },
        .store => {
            const ptr = (try l.repOf(v.operands[0])).vals[0];
            const value_rep = try l.repOf(v.operands[1]);
            if (value_rep.vals.len != 1) return error.Unsupported;
            const new_value_ty = new_ty;
            const stored = value_rep.vals[0];
            if (!stored.ty.eql(new_value_ty)) return error.Unsupported;
            v.ty = try l.voidType();
            v.operands = try l.ctx().alloc.dupe(*Value, &.{ ptr, stored });
            try l.func.appendInst(l.block, v);
            try l.setSingle(v.id, v, orig_ty);
        },
        .fptosi, .fptoui => {
            const source = v.operands[0];
            const source_rep = try l.repOf(source);
            if (source_rep.vals.len != 1) return error.Unsupported;
            const raw = try l.emit(v.op, new_ty, &.{source_rep.vals[0]}, .{}, .none, loc, secret);
            const mask_const = try l.emitConstInt(new_ty, @intCast(maskBits(bits)), loc);
            v.op = .and_;
            v.ty = new_ty;
            v.operands = try l.ctx().alloc.dupe(*Value, &.{ raw, mask_const });
            v.flags = .{};
            v.extra = .none;
            try l.func.appendInst(l.block, v);
            try l.setSingle(v.id, v, v.ty);
        },
        .sitofp, .uitofp => {
            const source = v.operands[0];
            const source_rep = try l.repOf(source);
            if (source_rep.vals.len != 1) return error.Unsupported;
            var operand = source_rep.vals[0];
            if (v.op == .sitofp) {
                operand = try signExtendPromoted(l, operand, source.ty.bits, 64, try l.intType(64), loc);
            } else {
                const i64_ty = try l.intType(64);
                _ = i64_ty;
                operand = try toI64(l, operand, loc);
            }
            v.ty = orig_ty;
            v.operands = try l.ctx().alloc.dupe(*Value, &.{operand});
            v.flags = .{};
            try l.func.appendInst(l.block, v);
            try l.setSingle(v.id, v, orig_ty);
        },
        else => return error.Unsupported,
    }
}
