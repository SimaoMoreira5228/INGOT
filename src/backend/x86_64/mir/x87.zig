const mir = @import("../../../mir/mod.zig");
const encode = @import("x86_64_gen");

// NOTE: an `x87` value lives in a stack slot. Each instruction here loads its operands onto the x87 stack and
// leaves it empty again, as calls require.

const two_63_bits = 0x5f000000;
const two_64_bits = 0x5f800000;
// NOTE: the rounding control bits of the x87 control word that truncate toward zero.
const round_toward_zero = 0x0c00;

fn slot(ctx: anytype, vreg: mir.VReg) !encode.AddrMode {
    if (try ctx.locationOf(vreg) != .slot) return error.Unsupported;
    return .{ .base = ctx.base, .disp = try ctx.valueDisp(vreg) };
}

fn destination(ctx: anytype, inst: mir.Inst) !encode.AddrMode {
    return slot(ctx, inst.dst orelse return error.MissingSlot);
}

fn push(ctx: anytype, vreg: mir.VReg) !void {
    try encode.encode_FLD80m(ctx.enc, try slot(ctx, vreg));
}

// NOTE: writes the ten bytes of the value and leaves the six after them alone, as gcc does.
pub fn emitStore(ctx: anytype, value: mir.VReg, address: encode.AddrMode) !void {
    try push(ctx, value);
    try encode.encode_FSTP80m(ctx.enc, address);
}

pub fn emitBinary(ctx: anytype, inst: mir.Inst) !void {
    try push(ctx, inst.operands[0]);
    try push(ctx, inst.operands[1]);
    switch (inst.op) {
        .fadd => try encode.encode_FADDP(ctx.enc),
        .fsub => try encode.encode_FSUBP(ctx.enc),
        .fmul => try encode.encode_FMULP(ctx.enc),
        .fdiv => try encode.encode_FDIVP(ctx.enc),
        else => return error.Unsupported,
    }
    try encode.encode_FSTP80m(ctx.enc, try destination(ctx, inst));
}

pub fn emitUnary(ctx: anytype, inst: mir.Inst) !void {
    try push(ctx, inst.operands[0]);
    switch (inst.op) {
        .fneg => try encode.encode_FCHS(ctx.enc),
        .fabs => try encode.encode_FABS(ctx.enc),
        else => return error.Unsupported,
    }
    try encode.encode_FSTP80m(ctx.enc, try destination(ctx, inst));
}

// NOTE: leaves the flags as `ucomisd lhs, rhs` would.
pub fn emitCompare(ctx: anytype, lhs: mir.VReg, rhs: mir.VReg) !void {
    try push(ctx, rhs);
    try push(ctx, lhs);
    try encode.encode_FUCOMIP(ctx.enc);
    try encode.encode_FDROP(ctx.enc);
}

pub fn emitExtend(ctx: anytype, inst: mir.Inst) !void {
    const source = inst.operands[0];
    const out = try destination(ctx, inst);
    try ctx.loadFloat(source, 0);
    if (ctx.func.vregs[source].ty.bits == 32) {
        try encode.encode_MOVSSmr(ctx.enc, 0, out);
        try encode.encode_FLD32m(ctx.enc, out);
    } else {
        try encode.encode_MOVSDmr(ctx.enc, 0, out);
        try encode.encode_FLD64m(ctx.enc, out);
    }
    try encode.encode_FSTP80m(ctx.enc, out);
}

pub fn emitTruncate(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const scratch = encode.AddrMode{ .base = ctx.base, .disp = try ctx.scratchDisp(0) };
    try push(ctx, inst.operands[0]);
    if (inst.ty.bits == 32) {
        try encode.encode_FSTP32m(ctx.enc, scratch);
        try encode.encode_MOVSSrm(ctx.enc, 0, scratch);
    } else {
        try encode.encode_FSTP64m(ctx.enc, scratch);
        try encode.encode_MOVSDrm(ctx.enc, 0, scratch);
    }
    try ctx.storeXmm(dst, 0);
}

pub fn emitFromInt(ctx: anytype, inst: mir.Inst) !void {
    const source = inst.operands[0];
    const bits = ctx.func.vregs[source].ty.bits;
    const out = try destination(ctx, inst);
    try ctx.loadRaw(source, .rax);
    if (inst.op == .sitofp) try ctx.signExtend64(.rax, bits);
    try encode.encode_MOV64mr(ctx.enc, .rax, out);
    try encode.encode_FILD64m(ctx.enc, out);

    // NOTE: `fild` reads a signed integer, so one with the top bit set comes out 2^64 too low.
    if (inst.op == .uitofp and bits == 64) {
        const done = try ctx.newLabel();
        try encode.encode_TEST64rr(ctx.enc, .rax, .rax);
        try ctx.emitJcc(.ns, done);
        try encode.encode_MOV32ri(ctx.enc, .rax, two_64_bits);
        try encode.encode_MOV32mr(ctx.enc, .rax, out);
        try encode.encode_FADD32m(ctx.enc, out);
        try ctx.bindLabel(done);
    }
    try encode.encode_FSTP80m(ctx.enc, out);
}

// NOTE: `fisttp` needs SSE3, so the rounding mode is changed around `fistp` instead.
pub fn emitToInt(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const source = inst.operands[0];
    const saved = encode.AddrMode{ .base = ctx.base, .disp = try ctx.scratchDisp(0) };
    const truncating = encode.AddrMode{ .base = ctx.base, .disp = try ctx.scratchDisp(2) };
    const result = encode.AddrMode{ .base = ctx.base, .disp = try ctx.scratchDisp(8) };

    try encode.encode_FNSTCWm(ctx.enc, saved);
    try encode.encode_MOVZX32m16(ctx.enc, .rax, saved);
    try encode.encode_OR32ri32(ctx.enc, .rax, round_toward_zero);
    try encode.encode_MOV16mr(ctx.enc, .rax, truncating);
    try encode.encode_FLDCWm(ctx.enc, truncating);

    if (inst.op == .fptoui and inst.ty.bits == 64) {
        const small = try ctx.newLabel();
        const done = try ctx.newLabel();
        try encode.encode_MOV32ri(ctx.enc, .rax, two_63_bits);
        try encode.encode_MOV32mr(ctx.enc, .rax, result);
        try encode.encode_FLD32m(ctx.enc, result);
        try push(ctx, source);
        try encode.encode_FUCOMIP(ctx.enc);
        try encode.encode_FDROP(ctx.enc);
        try ctx.emitJcc(.b, small);

        try push(ctx, source);
        try encode.encode_FSUB32m(ctx.enc, result);
        try encode.encode_FISTP64m(ctx.enc, result);
        try encode.encode_MOV64ri(ctx.enc, .rax, 0x8000000000000000);
        try encode.encode_XOR64rm(ctx.enc, .rax, result);
        try ctx.emitJmp(done);

        try ctx.bindLabel(small);
        try push(ctx, source);
        try encode.encode_FISTP64m(ctx.enc, result);
        try encode.encode_MOV64rm(ctx.enc, .rax, result);
        try ctx.bindLabel(done);
    } else {
        try push(ctx, source);
        try encode.encode_FISTP64m(ctx.enc, result);
        try encode.encode_MOV64rm(ctx.enc, .rax, result);
    }

    try encode.encode_FLDCWm(ctx.enc, saved);
    try ctx.canonicalizeRax(inst.ty.bits);
    try ctx.storeRaw(dst, .rax);
}

pub fn emitSelect(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const done = try ctx.newLabel();
    try ctx.loadRaw(inst.operands[0], .rax);
    try ctx.loadVector(inst.operands[2], 0);
    try encode.encode_TEST64rr(ctx.enc, .rax, .rax);
    try ctx.emitJcc(.e, done);
    try ctx.loadVector(inst.operands[1], 0);
    try ctx.bindLabel(done);
    try ctx.storeVector(dst, 0);
}

pub fn pushReturn(ctx: anytype, value: mir.VReg) !void {
    try push(ctx, value);
}

// NOTE: the callee leaves its result in `st0`, which has to be popped even when nothing reads it.
pub fn popCallResult(ctx: anytype, dst: mir.VReg) !void {
    if (ctx.alloc.locations[dst] == .unused) {
        try encode.encode_FDROP(ctx.enc);
        return;
    }
    try encode.encode_FSTP80m(ctx.enc, try slot(ctx, dst));
}
