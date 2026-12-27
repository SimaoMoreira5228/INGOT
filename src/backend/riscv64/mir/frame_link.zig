const std = @import("std");
const encode = @import("riscv64_gen");
const abi = @import("../abi.zig");
const Error = @import("../types.zig").Error;

const R = encode.Regs;

// NOTE: unwinders expect a kept `s0` at the top of the frame, so it cannot address a frame whose `sp` moves.
pub const dynamic_base = R.s11;

pub const link_bytes = 16;

pub fn setFramePointer(ctx: anytype) !void {
    if (!ctx.hardening.keep_frame_pointer) return ctx.emitMoveGpr(R.s0, R.sp);
    if (ctx.total_frame <= 2047) {
        try encode.encode_ADDI(ctx.enc, R.s0, R.sp, @intCast(ctx.total_frame));
        return;
    }
    try ctx.loadImm(ctx.prologue_scratch, ctx.total_frame);
    try encode.encode_ADD(ctx.enc, R.s0, R.sp, ctx.prologue_scratch);
}

fn subtractFrame(ctx: anytype, dst: encode.Reg, scratch: encode.Reg) !void {
    if (ctx.total_frame <= 2048) {
        try encode.encode_ADDI(ctx.enc, dst, R.s0, @intCast(-@as(i64, ctx.total_frame)));
        return;
    }
    try ctx.loadImm(scratch, ctx.total_frame);
    try encode.encode_SUB(ctx.enc, dst, R.s0, scratch);
}

pub fn returnToSaveArea(ctx: anytype, scratch: encode.Reg) !void {
    if (!ctx.hardening.keep_frame_pointer) return ctx.emitMoveGpr(R.sp, R.s0);
    if (ctx.dynamic) return ctx.emitMoveGpr(R.sp, dynamic_base);
    try subtractFrame(ctx, R.sp, scratch);
}

fn mentions(regs: []const encode.Reg, wanted: encode.Reg) bool {
    return std.mem.indexOfScalar(encode.Reg, regs, wanted) != null;
}

fn passes(conv: *const abi.Convention, wanted: encode.Reg) bool {
    return mentions(conv.args, wanted) or mentions(conv.returns_gpr, wanted);
}

pub fn checkConvention(conv: *const abi.Convention, keep_frame_pointer: bool, dynamic: bool) Error!void {
    if (!keep_frame_pointer) return;
    if (passes(conv, R.s0)) return error.Unsupported;
    if (dynamic and passes(conv, dynamic_base)) return error.Unsupported;
}

pub fn restoreDynamicBase(ctx: anytype, conv: *const abi.Convention) !void {
    if (!ctx.hardening.keep_frame_pointer or !ctx.dynamic) return;
    if (abi.preservedHasGpr(conv.preserved, dynamic_base)) return;
    try subtractFrame(ctx, dynamic_base, dynamic_base);
}
