const mir = @import("../../../mir/mod.zig");
const encode = @import("x86_64_gen");
const mir_isel = @import("isel.zig");
const ops = @import("ops.zig");
const imm32Of = ops.imm32Of;

pub fn emitIcmpFlags(ctx: anytype, inst: mir.Inst) !encode.Condition {
    const pred = switch (inst.extra) {
        .cmp => |p| p,
        else => return error.Unsupported,
    };
    const lhs = inst.operands[0];
    const signed = pred == .slt or pred == .sle or pred == .sgt or pred == .sge;
    const lhs_ty = ctx.func.vregs[lhs].ty;
    const narrow_signed = signed and lhs_ty.kind == .int and lhs_ty.bits < 64;

    if (inst.imm_operand == .rhs) {
        _ = try mir_isel.requirePattern(.icmp, 64, pred, &.{.CMP64ri32});
        if (narrow_signed) {
            try ctx.loadRaw(lhs, .rax);
            try ctx.signExtend64(.rax, lhs_ty.bits);
            try encode.encode_CMP64ri32(ctx.enc, .rax, imm32Of(inst.imm));
        } else if (try ctx.gprLocation(lhs)) |lreg| {
            try encode.encode_CMP64ri32(ctx.enc, lreg, imm32Of(inst.imm));
        } else {
            try ctx.loadRaw(lhs, .rax);
            try encode.encode_CMP64ri32(ctx.enc, .rax, imm32Of(inst.imm));
        }
    } else {
        _ = try mir_isel.requirePattern(.icmp, 64, pred, &.{.CMP64rr});
        const rhs = inst.operands[1];
        if (narrow_signed and lhs_ty.bits < 32) {
            try ctx.loadRaw(lhs, .rax);
            try ctx.loadRaw(rhs, .rcx);
            try ctx.signExtend64(.rax, lhs_ty.bits);
            try ctx.signExtend64(.rcx, lhs_ty.bits);
            try encode.encode_CMP64rr(ctx.enc, .rax, .rcx);
        } else {
            const lreg = (try ctx.gprLocation(lhs)) orelse blk: {
                try ctx.loadRaw(lhs, .rax);
                break :blk .rax;
            };
            // NOTE: a signed 32-bit compare reads only the low halves, which need no extension.
            if (try ctx.gprLocation(rhs)) |rreg| {
                if (narrow_signed) {
                    try encode.encode_CMP32rr(ctx.enc, lreg, rreg);
                } else {
                    try encode.encode_CMP64rr(ctx.enc, lreg, rreg);
                }
            } else {
                const slot = try ops.slotAddr(ctx, rhs);
                if (narrow_signed) {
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

    if (try ctx.gprLocation(dst)) |dreg| {
        try ctx.loadRaw(src, dreg);
        switch (inst.op) {
            .sext => try ctx.signExtend64(dreg, src_ty.bits),
            .zext, .trunc => {},
            else => return error.Unsupported,
        }
        if (inst.op != .zext) {
            try ctx.canonicalizeReg(dreg, inst.ty.bits);
        }
        return;
    }

    try ctx.loadRaw(src, .rax);
    switch (inst.op) {
        .sext => try ctx.signExtend64(.rax, src_ty.bits),
        .zext, .trunc => {},
        else => return error.Unsupported,
    }
    if (inst.op != .zext) {
        try ctx.canonicalizeRax(inst.ty.bits);
    }
    try ctx.storeRaw(dst, .rax);
}

pub fn emitBitcast(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const src_ty = ctx.func.vregs[src].ty;
    if (inst.ty.isVector()) {
        const out_xmm = try ctx.xmmLocation(dst) orelse 0;
        try ctx.loadVector(src, out_xmm);
        if (try ctx.xmmLocation(dst) == null) try ctx.storeVector(dst, out_xmm);
        return;
    }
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
