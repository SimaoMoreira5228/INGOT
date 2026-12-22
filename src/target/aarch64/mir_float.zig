const mir = @import("../../mir/mir.zig");
const encode = @import("aarch64_gen");
const mir_isel = @import("mir_isel.zig");

const R = encode.Regs;

fn emitBinaryForm(ctx: anytype, id: encode.InstId, rd: encode.FReg, rn: encode.FReg, rm: encode.FReg) !void {
    switch (id) {
        .FADD32rr => try encode.encode_FADD32rr(ctx.enc, rd, rn, rm),
        .FADD64rr => try encode.encode_FADD64rr(ctx.enc, rd, rn, rm),
        .FSUB32rr => try encode.encode_FSUB32rr(ctx.enc, rd, rn, rm),
        .FSUB64rr => try encode.encode_FSUB64rr(ctx.enc, rd, rn, rm),
        .FMUL32rr => try encode.encode_FMUL32rr(ctx.enc, rd, rn, rm),
        .FMUL64rr => try encode.encode_FMUL64rr(ctx.enc, rd, rn, rm),
        .FDIV32rr => try encode.encode_FDIV32rr(ctx.enc, rd, rn, rm),
        .FDIV64rr => try encode.encode_FDIV64rr(ctx.enc, rd, rn, rm),
        else => return error.Unsupported,
    }
}

fn floatBinaryId(op: mir.Op, bits: u16) !encode.InstId {
    const expected: []const encode.InstId = switch (op) {
        .fadd => if (bits == 32) &.{.FADD32rr} else &.{.FADD64rr},
        .fsub => if (bits == 32) &.{.FSUB32rr} else &.{.FSUB64rr},
        .fmul => if (bits == 32) &.{.FMUL32rr} else &.{.FMUL64rr},
        .fdiv => if (bits == 32) &.{.FDIV32rr} else &.{.FDIV64rr},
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
        try ctx.storeXmm(dst, out);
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
        try ctx.storeXmm(dst, out);
    }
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
    const expected: []const encode.InstId = if (bits == 32) &.{.FCMP32} else &.{.FCMP64};
    const id = try mir_isel.requirePattern(.fcmp, bits, null, expected);

    const lreg: encode.FReg = if (try ctx.fprLocation(lhs)) |reg| reg else blk: {
        try ctx.loadFloat(lhs, 0);
        break :blk 0;
    };
    const rreg: encode.FReg = if (try ctx.fprLocation(rhs)) |reg| reg else blk: {
        const scratch: encode.FReg = if (lreg == 0) 1 else 0;
        try ctx.loadFloat(rhs, scratch);
        break :blk scratch;
    };
    switch (id) {
        .FCMP32 => try encode.encode_FCMP32(ctx.enc, lreg, rreg),
        .FCMP64 => try encode.encode_FCMP64(ctx.enc, lreg, rreg),
        else => return error.Unsupported,
    }

    const out_reg: encode.Reg = (try ctx.gprLocation(dst)) orelse R.x16;
    switch (pred) {
        .eq, .oeq => try ctx.emitCset(out_reg, .eq),
        .ne => try ctx.emitCset(out_reg, .ne),
        .one => {
            const scratch: encode.Reg = if (out_reg == R.x16) R.x17 else R.x16;
            try ctx.emitCset(out_reg, .ne);
            try ctx.emitCset(scratch, .vc);
            try encode.encode_AND32rr(ctx.enc, out_reg, out_reg, scratch);
        },
        .olt => try ctx.emitCset(out_reg, .mi),
        .ole => try ctx.emitCset(out_reg, .ls),
        .ogt => try ctx.emitCset(out_reg, .gt),
        .oge => try ctx.emitCset(out_reg, .ge),
        .ord => try ctx.emitCset(out_reg, .vc),
        .uno => try ctx.emitCset(out_reg, .vs),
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
        .sitofp => if (dst_bits == 32) &.{.SCVTF32} else &.{.SCVTF64},
        .uitofp => if (dst_bits == 32) &.{.UCVTF32} else &.{.UCVTF64},
        else => return error.Unsupported,
    };
    const id = try mir_isel.requirePattern(inst.op, dst_bits, null, expected);
    try ctx.loadRaw(src, R.x16);
    if (inst.op == .sitofp) {
        try ctx.signExtend64(R.x16, src_bits);
    }
    const out: encode.FReg = (try ctx.fprLocation(dst)) orelse 0;
    switch (id) {
        .SCVTF32 => try encode.encode_SCVTF32(ctx.enc, out, R.x16),
        .SCVTF64 => try encode.encode_SCVTF64(ctx.enc, out, R.x16),
        .UCVTF32 => try encode.encode_UCVTF32(ctx.enc, out, R.x16),
        .UCVTF64 => try encode.encode_UCVTF64(ctx.enc, out, R.x16),
        else => return error.Unsupported,
    }
    if (try ctx.fprLocation(dst) == null) {
        try ctx.storeXmm(dst, out);
    }
}

pub fn emitFloatToInt(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const src_bits = ctx.func.vregs[src].ty.bits;
    const dst_bits = inst.ty.bits;
    if (src_bits != 32 and src_bits != 64) return error.Unsupported;
    const expected: []const encode.InstId = switch (inst.op) {
        .fptosi => if (src_bits == 32) &.{.FCVTZSS} else &.{.FCVTZSD},
        .fptoui => if (src_bits == 32) &.{.FCVTZUS} else &.{.FCVTZUD},
        else => return error.Unsupported,
    };
    const id = try mir_isel.requirePattern(inst.op, src_bits, null, expected);
    try ctx.loadFloat(src, 0);
    const out_reg: encode.Reg = (try ctx.gprLocation(dst)) orelse R.x16;
    switch (id) {
        .FCVTZSS => try encode.encode_FCVTZSS(ctx.enc, out_reg, 0),
        .FCVTZSD => try encode.encode_FCVTZSD(ctx.enc, out_reg, 0),
        .FCVTZUS => try encode.encode_FCVTZUS(ctx.enc, out_reg, 0),
        .FCVTZUD => try encode.encode_FCVTZUD(ctx.enc, out_reg, 0),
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
        .fpext => &.{.FCVTS2D},
        .fptrunc => &.{.FCVTD2S},
        else => return error.Unsupported,
    };
    const id = try mir_isel.requirePattern(inst.op, src_bits, null, expected);
    if (id == .FCVTS2D and (src_bits != 32 or dst_bits != 64)) return error.Unsupported;
    if (id == .FCVTD2S and (src_bits != 64 or dst_bits != 32)) return error.Unsupported;
    const lreg: encode.FReg = if (try ctx.fprLocation(src)) |reg| reg else blk: {
        try ctx.loadFloat(src, 0);
        break :blk 0;
    };
    const out: encode.FReg = (try ctx.fprLocation(dst)) orelse 0;
    switch (id) {
        .FCVTS2D => try encode.encode_FCVTS2D(ctx.enc, out, lreg),
        .FCVTD2S => try encode.encode_FCVTD2S(ctx.enc, out, lreg),
        else => return error.Unsupported,
    }
    if (try ctx.fprLocation(dst) == null) {
        try ctx.storeXmm(dst, out);
    }
}
