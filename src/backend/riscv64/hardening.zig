const std = @import("std");
const encode = @import("riscv64_gen");
const abi = @import("abi.zig");

const R = encode.Regs;
const F = encode.FRegs;

pub fn emitZeroMemory(ctx: anytype, base: encode.Reg, bytes: u32) !void {
    if (bytes == 0) return;
    try encode.encode_ADDI(ctx.enc, R.t1, base, 0);

    const qwords = bytes / 8;
    if (qwords > 0) {
        try ctx.loadImm(R.t2, qwords);
        const loop = try ctx.newLabel();
        try ctx.bindLabel(loop);
        try encode.encode_SD(ctx.enc, R.zero, R.t1, 0);
        try encode.encode_ADDI(ctx.enc, R.t1, R.t1, 8);
        try encode.encode_ADDI(ctx.enc, R.t2, R.t2, -1);
        try ctx.emitBranch(.ne, R.t2, R.zero, loop);
    }

    const tail = bytes % 8;
    if (tail > 0) {
        try ctx.loadImm(R.t2, tail);
        const loop = try ctx.newLabel();
        try ctx.bindLabel(loop);
        try encode.encode_SB(ctx.enc, R.zero, R.t1, 0);
        try encode.encode_ADDI(ctx.enc, R.t1, R.t1, 1);
        try encode.encode_ADDI(ctx.enc, R.t2, R.t2, -1);
        try ctx.emitBranch(.ne, R.t2, R.zero, loop);
    }
}

pub fn emitClearCallClobbered(
    ctx: anytype,
    keep_gprs: u32,
    keep_fprs: u32,
) !void {
    if (!ctx.hardening.clear_call_clobbered) return;

    const gprs = [_]encode.Reg{
        R.t0, R.t1, R.t2, R.t3, R.t4, R.t5, R.t6,
        R.a0, R.a1, R.a2, R.a3, R.a4, R.a5, R.a6,
        R.a7,
    };
    for (gprs) |reg| {
        if (keeps(keep_gprs, reg)) continue;
        if (abi.preservedHasGpr(ctx.obligations, reg)) continue;
        try encode.encode_ADDI(ctx.enc, reg, R.zero, 0);
    }

    const fprs = [_]encode.FReg{
        F.ft0, F.ft1, F.ft2,  F.ft3,  F.ft4, F.ft5, F.ft6, F.ft7,
        F.fa0, F.fa1, F.fa2,  F.fa3,  F.fa4, F.fa5, F.fa6, F.fa7,
        F.ft8, F.ft9, F.ft10, F.ft11,
    };
    for (fprs) |fpr| {
        if (keeps(keep_fprs, fpr)) continue;
        if (abi.preservedHasFpr(ctx.obligations, fpr)) continue;
        try encode.encode_FMV_D_X(ctx.enc, fpr, R.zero);
    }
}

pub fn registerBit(register: anytype) u32 {
    if (@typeInfo(@TypeOf(register)) == .optional) {
        return if (register) |present| registerBit(present) else 0;
    }
    const index: u5 = switch (@typeInfo(@TypeOf(register))) {
        .@"enum" => @intCast(@backingInt(register)),
        else => @intCast(register),
    };
    return @as(u32, 1) << index;
}

fn keeps(mask: u32, index: anytype) bool {
    return mask & registerBit(index) != 0;
}
