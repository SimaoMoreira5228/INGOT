const mir = @import("../../mir/mir.zig");
const encode = @import("riscv64_gen");
const mir_isel = @import("mir_isel.zig");

const R = encode.Regs;

fn emitBinaryForm(ctx: anytype, id: encode.InstId, rd: encode.FReg, rn: encode.FReg, rm: encode.FReg) !void {
    switch (id) {
        .FADD32 => try encode.encode_FADD32(ctx.enc, rd, rn, rm),
        .FADD64 => try encode.encode_FADD64(ctx.enc, rd, rn, rm),
        .FSUB32 => try encode.encode_FSUB32(ctx.enc, rd, rn, rm),
        .FSUB64 => try encode.encode_FSUB64(ctx.enc, rd, rn, rm),
        .FMUL32 => try encode.encode_FMUL32(ctx.enc, rd, rn, rm),
        .FMUL64 => try encode.encode_FMUL64(ctx.enc, rd, rn, rm),
        .FDIV32 => try encode.encode_FDIV32(ctx.enc, rd, rn, rm),
        .FDIV64 => try encode.encode_FDIV64(ctx.enc, rd, rn, rm),
        else => return error.Unsupported,
    }
}

fn floatBinaryId(op: mir.Op, bits: u16) !encode.InstId {
    const expected: []const encode.InstId = switch (op) {
        .fadd => if (bits == 32) &.{.FADD32} else &.{.FADD64},
        .fsub => if (bits == 32) &.{.FSUB32} else &.{.FSUB64},
        .fmul => if (bits == 32) &.{.FMUL32} else &.{.FMUL64},
        .fdiv => if (bits == 32) &.{.FDIV32} else &.{.FDIV64},
        else => return error.Unsupported,
    };
    return mir_isel.requirePattern(op, bits, null, expected);
}

pub fn emitFloatBinary(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const bits = inst.ty.bits;
    if (bits != 32 and bits != 64) return error.Unsupported;
    const id = try floatBinaryId(inst.op, bits);
    const lhs = inst.operands[0];
    const rhs = inst.operands[1];

    const lreg: encode.FReg = if (try ctx.fprLocation(lhs)) |reg| reg else blk: {
        try ctx.loadFloat(lhs, 0);
        break :blk 0;
    };
    const rreg: encode.FReg = if (try ctx.fprLocation(rhs)) |reg| reg else blk: {
        const scratch: encode.FReg = if (lreg == 0) 1 else 0;
        try ctx.loadFloat(rhs, scratch);
        break :blk scratch;
    };
    const out: encode.FReg = (try ctx.fprLocation(dst)) orelse 0;

    try emitBinaryForm(ctx, id, out, lreg, rreg);
    if (try ctx.fprLocation(dst) == null) {
        try ctx.storeFloat(dst, out);
    }
}

pub fn emitFloatUnary(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const bits = inst.ty.bits;
    if (bits != 32 and bits != 64) return error.Unsupported;
    const expected: []const encode.InstId = switch (inst.op) {
        .fneg => if (bits == 32) &.{.FNEG32} else &.{.FNEG64},
        .fabs => if (bits == 32) &.{.FABS32} else &.{.FABS64},
        else => return error.Unsupported,
    };
    const id = try mir_isel.requirePattern(inst.op, bits, null, expected);
    const src = inst.operands[0];
    const lreg: encode.FReg = if (try ctx.fprLocation(src)) |reg| reg else blk: {
        try ctx.loadFloat(src, 0);
        break :blk 0;
    };
    const out: encode.FReg = (try ctx.fprLocation(dst)) orelse 0;
    switch (id) {
        .FNEG32 => try encode.encode_FNEG32(ctx.enc, out, lreg),
        .FNEG64 => try encode.encode_FNEG64(ctx.enc, out, lreg),
        .FABS32 => try encode.encode_FABS32(ctx.enc, out, lreg),
        .FABS64 => try encode.encode_FABS64(ctx.enc, out, lreg),
        else => return error.Unsupported,
    }
    if (try ctx.fprLocation(dst) == null) {
        try ctx.storeFloat(dst, out);
    }
}

fn fcmpPatternPred(pred: mir.CmpPred) !mir.CmpPred {
    return switch (pred) {
        .eq, .oeq, .ne, .ord, .uno => .oeq,
        .one, .olt, .ogt => .olt,
        .ole, .oge => .ole,
        else => error.Unsupported,
    };
}

fn fcmpExpectedId(pred: mir.CmpPred, bits: u16) !encode.InstId {
    return switch (pred) {
        .eq, .oeq, .ne, .ord, .uno => if (bits == 32) .FEQ32 else .FEQ64,
        .one, .olt, .ogt => if (bits == 32) .FLT32 else .FLT64,
        .ole, .oge => if (bits == 32) .FLE32 else .FLE64,
        else => error.Unsupported,
    };
}

pub fn emitFcmp(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const pred = switch (inst.extra) {
        .cmp => |p| p,
        else => return error.Unsupported,
    };
    const lhs = inst.operands[0];
    const rhs = inst.operands[1];
    const bits = ctx.func.vregs[lhs].ty.bits;
    if (bits != 32 and bits != 64) return error.Unsupported;
    const pattern_pred = try fcmpPatternPred(pred);
    const expected_id = try fcmpExpectedId(pred, bits);
    const expected: []const encode.InstId = switch (expected_id) {
        .FEQ32 => &.{.FEQ32},
        .FEQ64 => &.{.FEQ64},
        .FLT32 => &.{.FLT32},
        .FLT64 => &.{.FLT64},
        .FLE32 => &.{.FLE32},
        .FLE64 => &.{.FLE64},
        else => return error.Unsupported,
    };
    const id = try mir_isel.requirePattern(.fcmp, bits, pattern_pred, expected);
    _ = try mir_isel.requireInst(.XORI);
    _ = try mir_isel.requireInst(.OR);
    _ = try mir_isel.requireInst(.AND);

    const lreg: encode.FReg = if (try ctx.fprLocation(lhs)) |reg| reg else blk: {
        try ctx.loadFloat(lhs, 0);
        break :blk 0;
    };
    const rreg: encode.FReg = if (try ctx.fprLocation(rhs)) |reg| reg else blk: {
        const scratch: encode.FReg = if (lreg == 0) 1 else 0;
        try ctx.loadFloat(rhs, scratch);
        break :blk scratch;
    };
    const out_reg: encode.Reg = (try ctx.gprLocation(dst)) orelse R.t0;

    switch (pred) {
        .eq, .oeq => switch (id) {
            .FEQ32 => try encode.encode_FEQ32(ctx.enc, out_reg, lreg, rreg),
            .FEQ64 => try encode.encode_FEQ64(ctx.enc, out_reg, lreg, rreg),
            else => return error.Unsupported,
        },
        .ne => {
            switch (id) {
                .FEQ32 => try encode.encode_FEQ32(ctx.enc, out_reg, lreg, rreg),
                .FEQ64 => try encode.encode_FEQ64(ctx.enc, out_reg, lreg, rreg),
                else => return error.Unsupported,
            }
            try encode.encode_XORI(ctx.enc, out_reg, out_reg, 1);
        },
        .one => {
            switch (id) {
                .FLT32 => {
                    try encode.encode_FLT32(ctx.enc, out_reg, lreg, rreg);
                    try encode.encode_FLT32(ctx.enc, R.t1, rreg, lreg);
                },
                .FLT64 => {
                    try encode.encode_FLT64(ctx.enc, out_reg, lreg, rreg);
                    try encode.encode_FLT64(ctx.enc, R.t1, rreg, lreg);
                },
                else => return error.Unsupported,
            }
            try encode.encode_OR(ctx.enc, out_reg, out_reg, R.t1);
        },
        .olt => switch (id) {
            .FLT32 => try encode.encode_FLT32(ctx.enc, out_reg, lreg, rreg),
            .FLT64 => try encode.encode_FLT64(ctx.enc, out_reg, lreg, rreg),
            else => return error.Unsupported,
        },
        .ole => switch (id) {
            .FLE32 => try encode.encode_FLE32(ctx.enc, out_reg, lreg, rreg),
            .FLE64 => try encode.encode_FLE64(ctx.enc, out_reg, lreg, rreg),
            else => return error.Unsupported,
        },
        .ogt => switch (id) {
            .FLT32 => try encode.encode_FLT32(ctx.enc, out_reg, rreg, lreg),
            .FLT64 => try encode.encode_FLT64(ctx.enc, out_reg, rreg, lreg),
            else => return error.Unsupported,
        },
        .oge => switch (id) {
            .FLE32 => try encode.encode_FLE32(ctx.enc, out_reg, rreg, lreg),
            .FLE64 => try encode.encode_FLE64(ctx.enc, out_reg, rreg, lreg),
            else => return error.Unsupported,
        },
        .ord, .uno => {
            switch (id) {
                .FEQ32 => {
                    try encode.encode_FEQ32(ctx.enc, out_reg, lreg, lreg);
                    try encode.encode_FEQ32(ctx.enc, R.t1, rreg, rreg);
                },
                .FEQ64 => {
                    try encode.encode_FEQ64(ctx.enc, out_reg, lreg, lreg);
                    try encode.encode_FEQ64(ctx.enc, R.t1, rreg, rreg);
                },
                else => return error.Unsupported,
            }
            try encode.encode_AND(ctx.enc, out_reg, out_reg, R.t1);
            if (pred == .uno) {
                try encode.encode_XORI(ctx.enc, out_reg, out_reg, 1);
            }
        },
        else => return error.Unsupported,
    }
    if (try ctx.gprLocation(dst) == null) {
        try ctx.storeRaw(dst, out_reg);
    }
}

pub fn emitIntToFloat(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const src_bits = ctx.func.vregs[src].ty.bits;
    const dst_bits = inst.ty.bits;
    if (dst_bits != 32 and dst_bits != 64) return error.Unsupported;
    const expected: []const encode.InstId = switch (inst.op) {
        .sitofp => if (dst_bits == 32) &.{.FCVT_S_L} else &.{.FCVT_D_L},
        .uitofp => if (dst_bits == 32) &.{.FCVT_S_LU} else &.{.FCVT_D_LU},
        else => return error.Unsupported,
    };
    const id = try mir_isel.requirePattern(inst.op, dst_bits, null, expected);
    try ctx.loadRaw(src, R.t0);
    if (inst.op == .sitofp and src_bits < 64) {
        try ctx.signExtend64(R.t0, src_bits);
    }
    const out: encode.FReg = (try ctx.fprLocation(dst)) orelse 0;
    switch (id) {
        .FCVT_S_L => try encode.encode_FCVT_S_L(ctx.enc, out, R.t0),
        .FCVT_D_L => try encode.encode_FCVT_D_L(ctx.enc, out, R.t0),
        .FCVT_S_LU => try encode.encode_FCVT_S_LU(ctx.enc, out, R.t0),
        .FCVT_D_LU => try encode.encode_FCVT_D_LU(ctx.enc, out, R.t0),
        else => return error.Unsupported,
    }
    if (try ctx.fprLocation(dst) == null) {
        try ctx.storeFloat(dst, out);
    }
}

pub fn emitFloatToInt(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const src_bits = ctx.func.vregs[src].ty.bits;
    const dst_bits = inst.ty.bits;
    if (src_bits != 32 and src_bits != 64) return error.Unsupported;
    if (dst_bits != 1 and dst_bits != 8 and dst_bits != 16 and dst_bits != 32 and dst_bits != 64) {
        return error.Unsupported;
    }
    const wide = dst_bits == 64;
    const expected_id: encode.InstId = switch (inst.op) {
        .fptosi => if (wide)
            (if (src_bits == 32) .FCVT_L_S_RTZ else .FCVT_L_D_RTZ)
        else
            (if (src_bits == 32) .FCVT_W_S_RTZ else .FCVT_W_D_RTZ),
        .fptoui => if (wide)
            (if (src_bits == 32) .FCVT_LU_S_RTZ else .FCVT_LU_D_RTZ)
        else
            (if (src_bits == 32) .FCVT_WU_S_RTZ else .FCVT_WU_D_RTZ),
        else => return error.Unsupported,
    };
    const expected: []const encode.InstId = switch (expected_id) {
        .FCVT_L_S_RTZ => &.{.FCVT_L_S_RTZ},
        .FCVT_L_D_RTZ => &.{.FCVT_L_D_RTZ},
        .FCVT_LU_S_RTZ => &.{.FCVT_LU_S_RTZ},
        .FCVT_LU_D_RTZ => &.{.FCVT_LU_D_RTZ},
        .FCVT_W_S_RTZ => &.{.FCVT_W_S_RTZ},
        .FCVT_W_D_RTZ => &.{.FCVT_W_D_RTZ},
        .FCVT_WU_S_RTZ => &.{.FCVT_WU_S_RTZ},
        .FCVT_WU_D_RTZ => &.{.FCVT_WU_D_RTZ},
        else => return error.Unsupported,
    };
    const id = try mir_isel.requirePattern(inst.op, src_bits, null, expected);
    try ctx.loadFloat(src, 0);
    const out_reg: encode.Reg = (try ctx.gprLocation(dst)) orelse R.t0;
    switch (id) {
        .FCVT_L_S_RTZ => try encode.encode_FCVT_L_S_RTZ(ctx.enc, out_reg, 0),
        .FCVT_L_D_RTZ => try encode.encode_FCVT_L_D_RTZ(ctx.enc, out_reg, 0),
        .FCVT_LU_S_RTZ => try encode.encode_FCVT_LU_S_RTZ(ctx.enc, out_reg, 0),
        .FCVT_LU_D_RTZ => try encode.encode_FCVT_LU_D_RTZ(ctx.enc, out_reg, 0),
        .FCVT_W_S_RTZ => try encode.encode_FCVT_W_S_RTZ(ctx.enc, out_reg, 0),
        .FCVT_W_D_RTZ => try encode.encode_FCVT_W_D_RTZ(ctx.enc, out_reg, 0),
        .FCVT_WU_S_RTZ => try encode.encode_FCVT_WU_S_RTZ(ctx.enc, out_reg, 0),
        .FCVT_WU_D_RTZ => try encode.encode_FCVT_WU_D_RTZ(ctx.enc, out_reg, 0),
        else => return error.Unsupported,
    }
    try ctx.canonicalizeReg(out_reg, dst_bits);
    if (try ctx.gprLocation(dst) == null) {
        try ctx.storeRaw(dst, out_reg);
    }
}

pub fn emitFloatCast(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const src_bits = ctx.func.vregs[src].ty.bits;
    const dst_bits = inst.ty.bits;
    if (src_bits != 32 and src_bits != 64) return error.Unsupported;
    const expected: []const encode.InstId = switch (inst.op) {
        .fpext => &.{.FCVT_D_S},
        .fptrunc => &.{.FCVT_S_D},
        else => return error.Unsupported,
    };
    const id = try mir_isel.requirePattern(inst.op, src_bits, null, expected);
    if (id == .FCVT_D_S and (src_bits != 32 or dst_bits != 64)) return error.Unsupported;
    if (id == .FCVT_S_D and (src_bits != 64 or dst_bits != 32)) return error.Unsupported;
    const lreg: encode.FReg = if (try ctx.fprLocation(src)) |reg| reg else blk: {
        try ctx.loadFloat(src, 0);
        break :blk 0;
    };
    const out: encode.FReg = (try ctx.fprLocation(dst)) orelse 0;
    switch (id) {
        .FCVT_D_S => try encode.encode_FCVT_D_S(ctx.enc, out, lreg),
        .FCVT_S_D => try encode.encode_FCVT_S_D(ctx.enc, out, lreg),
        else => return error.Unsupported,
    }
    if (try ctx.fprLocation(dst) == null) {
        try ctx.storeFloat(dst, out);
    }
}
