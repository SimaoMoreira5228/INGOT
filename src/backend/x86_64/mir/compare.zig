const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const encode = @import("x86_64_gen");
const mir_isel = @import("isel.zig");
const ops = @import("ops.zig");
const memory_operand = @import("memory_operand.zig");
const bit_test = @import("bit_test.zig");
const imm32Of = ops.imm32Of;

// NOTE: `test` of a register with itself sets the flags a compare with zero would, and is shorter.
fn compareImmediate(ctx: anytype, reg: encode.Reg, imm: i32, bits: u16) !void {
    const short = std.math.cast(i8, imm) != null;
    if (bits == 32) {
        if (imm == 0) return encode.encode_TEST32rr(ctx.enc, reg, reg);
        if (short) return encode.encode_CMP32ri8(ctx.enc, reg, imm);
        return encode.encode_CMP32ri32(ctx.enc, reg, imm);
    }
    if (imm == 0) return encode.encode_TEST64rr(ctx.enc, reg, reg);
    if (short) return encode.encode_CMP64ri8(ctx.enc, reg, imm);
    try encode.encode_CMP64ri32(ctx.enc, reg, imm);
}

pub fn emitIcmpFlags(ctx: anytype, inst: mir.Inst) !encode.Condition {
    const pred = switch (inst.extra) {
        .cmp => |p| p,
        else => return error.Unsupported,
    };
    if (ctx.tested) |mask| return bit_test.emit(ctx, inst, mask);
    if (ctx.folded) |load| {
        if (std.mem.findScalar(mir.VReg, inst.operands, load.dst.?) != null) {
            return memory_operand.emitCompare(ctx, inst, load);
        }
    }

    const lhs = inst.operands[0];
    const signed = pred == .slt or pred == .sle or pred == .sgt or pred == .sge;
    const lhs_ty = ctx.func.vregs[lhs].ty;
    const narrow_signed = signed and lhs_ty.kind == .int and lhs_ty.bits < 64;
    const word = lhs_ty.kind == .int and lhs_ty.bits == 32;

    if (inst.imm_operand == .rhs) {
        _ = try mir_isel.requirePattern(.icmp, 64, pred, &.{.CMP64ri32});
        // NOTE: a 32-bit compare reads the sign itself; narrower values have to be extended first.
        const bits: u16 = if (word) 32 else 64;
        const extends = narrow_signed and !word;
        const held = if (extends) null else try ctx.gprLocation(lhs);
        const reg = held orelse encode.Reg.rax;
        if (extends) {
            try ctx.loadSigned(lhs, .rax, lhs_ty.bits);
        } else if (held == null) {
            try ctx.loadRaw(lhs, .rax);
        }
        try compareImmediate(ctx, reg, imm32Of(inst.imm), bits);
    } else {
        _ = try mir_isel.requirePattern(.icmp, 64, pred, &.{.CMP64rr});
        const rhs = inst.operands[1];
        if (narrow_signed and lhs_ty.bits < 32) {
            try ctx.loadSigned(lhs, .rax, lhs_ty.bits);
            try ctx.loadSigned(rhs, .rcx, lhs_ty.bits);
            try encode.encode_CMP64rr(ctx.enc, .rax, .rcx);
        } else {
            const lreg = (try ctx.gprLocation(lhs)) orelse blk: {
                try ctx.loadRaw(lhs, .rax);
                break :blk .rax;
            };
            if (try ctx.gprLocation(rhs)) |rreg| {
                if (narrow_signed or word) {
                    try encode.encode_CMP32rr(ctx.enc, lreg, rreg);
                } else {
                    try encode.encode_CMP64rr(ctx.enc, lreg, rreg);
                }
            } else {
                const slot = try ops.slotAddr(ctx, rhs);
                if (narrow_signed or word) {
                    try encode.encode_CMP32rm(ctx.enc, lreg, slot);
                } else {
                    try encode.encode_CMP64rm(ctx.enc, lreg, slot);
                }
            }
        }
    }

    return switch (pred) {
        .eq => .e,
        .ne => .ne,
        .ult => .b,
        .ule => .be,
        .ugt => .a,
        .uge => .ae,
        .slt => .l,
        .sle => .le,
        .sgt => .g,
        .sge => .ge,
        else => error.Unsupported,
    };
}

pub fn emitIcmp(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const cond = try emitIcmpFlags(ctx, inst);
    _ = try mir_isel.requireInst(.SETccReg);
    _ = try mir_isel.requireCast(.zext, 8, 32, &.{.MOVZX32r8});

    if (try ctx.gprLocation(dst)) |dreg| {
        try encode.encode_SETccReg(ctx.enc, cond, dreg);
        try encode.encode_MOVZX32r8(ctx.enc, dreg, dreg);
        return;
    }

    try encode.encode_SETccReg(ctx.enc, cond, .rax);
    try encode.encode_MOVZX32r8(ctx.enc, .rax, .rax);
    try ctx.storeRaw(dst, .rax);
}

pub fn emitIntCast(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const src_ty = ctx.func.vregs[src].ty;
    const src_bits = src_ty.bits;
    const dst_bits = inst.ty.bits;
    if (inst.op == .sext and dst_bits == 32 and (src_bits == 8 or src_bits == 16)) {
        return emitSignExtend32(ctx, dst, src, src_bits);
    }
    const expected: []const encode.InstId = switch (inst.op) {
        .sext => switch (src_bits) {
            1 => &.{.SHL64ri8},
            8 => &.{.MOVSX64r8},
            16 => &.{.MOVSX64r16},
            32 => &.{.MOVSXD64},
            else => return error.Unsupported,
        },
        .zext => switch (src_bits) {
            1 => &.{.AND32ri8},
            8 => &.{.MOVZX32r8},
            16 => &.{.MOVZX32r16},
            32 => &.{.MOV32rr},
            64 => &.{.MOV64rr},
            else => return error.Unsupported,
        },
        .trunc => switch (dst_bits) {
            1 => &.{.AND32ri8},
            8 => &.{.MOVZX32r8},
            16 => &.{.MOVZX32r16},
            32 => &.{.MOV32rr},
            else => return error.Unsupported,
        },
        else => return error.Unsupported,
    };
    _ = try mir_isel.requireCast(inst.op, src_bits, dst_bits, expected);

    const out = (try ctx.gprLocation(dst)) orelse .rax;
    switch (inst.op) {
        .sext => try ctx.loadSigned(src, out, src_bits),
        .zext => try ctx.loadRaw(src, out),
        .trunc => if (inst.drops_zeros) {
            try ctx.loadRaw(src, out);
        } else {
            try ctx.loadCanonical(src, out, dst_bits);
        },
        else => return error.Unsupported,
    }
    // NOTE: the sign bits above a narrow result are cleared again.
    if (inst.op == .sext) try ctx.canonicalizeReg(out, dst_bits);
    if (try ctx.gprLocation(dst) == null) try ctx.storeRaw(dst, .rax);
}

fn emitSignExtend32(ctx: anytype, dst: mir.VReg, src: mir.VReg, src_bits: u16) !void {
    const source = (try ctx.gprLocation(src)) orelse blk: {
        try ctx.loadRaw(src, .rax);
        break :blk .rax;
    };
    const out = (try ctx.gprLocation(dst)) orelse .rax;
    if (src_bits == 8) {
        _ = try mir_isel.requireCast(.sext, 8, 32, &.{.MOVSX32r8});
        try encode.encode_MOVSX32r8(ctx.enc, out, source);
    } else {
        _ = try mir_isel.requireCast(.sext, 16, 32, &.{.MOVSX32r16});
        try encode.encode_MOVSX32r16(ctx.enc, out, source);
    }
    if (try ctx.gprLocation(dst) == null) try ctx.storeRaw(dst, .rax);
}

pub fn emitBitcast(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const src_ty = ctx.func.vregs[src].ty;
    const bits: u16 = if (inst.ty.isPointer()) 64 else inst.ty.bits;
    if (src_ty.isFloat()) {
        const expected: []const encode.InstId = if (bits == 32) &.{.MOVDXmmGpr32} else &.{.MOVQXmmGpr64};
        _ = try mir_isel.requireBitcast(false, bits, expected);
    } else {
        _ = try mir_isel.requireInst(.MOV64rr);
    }
    if (inst.ty.isFloat()) {
        const expected: []const encode.InstId = if (bits == 32) &.{.MOVDGprXmm32} else &.{.MOVQGprXmm64};
        _ = try mir_isel.requireBitcast(true, bits, expected);
    }
    if (try ctx.gprLocation(dst)) |dreg| {
        try ctx.loadRaw(src, dreg);
        return;
    }
    try ctx.loadRaw(src, .rax);
    try ctx.storeRaw(dst, .rax);
}
