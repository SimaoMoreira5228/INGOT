const std = @import("std");
const encode = @import("aarch64_gen");
const mir_isel = @import("mir_isel.zig");
const move_imm = @import("move_imm.zig");
const frame_layout = @import("../../mir/frame/layout.zig");

const R = encode.Regs;

pub fn emitStackProbe(ctx: anytype, bytes: u32, counter: encode.Reg) !void {
    const pages = bytes / 4096;
    const remainder = bytes % 4096;
    if (pages > 0) {
        move_imm.emit(ctx.enc, counter, pages) catch return error.InvalidImmediate;
        const loop = try ctx.newLabel();
        try ctx.bindLabel(loop);
        try encode.encode_SUB64riLsl12(ctx.enc, R.sp, R.sp, 1);
        try encode.encode_STR64rt(ctx.enc, R.xzr, R.sp, 0);
        try encode.encode_SUB64ri(ctx.enc, counter, counter, 1);
        try ctx.emitCbnz(counter, loop);
    }
    if (remainder > 0) {
        try encode.encode_SUB64ri(ctx.enc, R.sp, R.sp, @intCast(remainder));
        try encode.encode_STR64rt(ctx.enc, R.xzr, R.sp, 0);
    }
}

pub fn emitLoadGuardAddress(ctx: anytype, reg: encode.Reg, symbol: []const u8) !void {
    _ = try mir_isel.requireInst(.ADRP);
    const adrp_offset = ctx.enc.len();
    try encode.encode_ADRP(ctx.enc, reg, 0, 0);
    if (adrp_offset > std.math.maxInt(u32)) return error.OutputTooLarge;
    try ctx.relocs.append(ctx.gpa, .{
        .offset = @intCast(adrp_offset),
        .symbol = symbol,
        .kind = .adr_prel_pg_hi21,
        .addend = 0,
    });
    const add_offset = ctx.enc.len();
    try encode.encode_ADD64ri(ctx.enc, reg, reg, 0);
    if (add_offset > std.math.maxInt(u32)) return error.OutputTooLarge;
    try ctx.relocs.append(ctx.gpa, .{
        .offset = @intCast(add_offset),
        .symbol = symbol,
        .kind = .add_abs_lo12_nc,
        .addend = 0,
    });
}

fn emitCanaryCompare(ctx: anytype, symbol: []const u8) !void {
    try emitLoadGuardAddress(ctx, R.x17, symbol);
    try encode.encode_LDR64rt(ctx.enc, R.x17, R.x17, 0);
    try encode.encode_CMP64rr(ctx.enc, R.x16, R.x17);
    const ok = try ctx.newLabel();
    try ctx.emitBcc(.eq, ok);
    _ = try mir_isel.requireInst(.BRK);
    try encode.encode_BRK(ctx.enc, 1);
    try ctx.bindLabel(ok);
}

pub fn emitMirCanaryInit(ctx: anytype, symbol: []const u8) !void {
    if (ctx.frame.canary_disp == frame_layout.no_disp) return;
    try emitLoadGuardAddress(ctx, R.x16, symbol);
    try encode.encode_LDR64rt(ctx.enc, R.x16, R.x16, 0);
    try ctx.storeSlotGprUsing(R.x16, ctx.frame.canary_disp, R.x17);
}

pub fn emitMirCanaryCheck(ctx: anytype, symbol: []const u8) !void {
    if (ctx.frame.canary_disp == frame_layout.no_disp) return;
    try ctx.loadSlotGprUsing(R.x16, ctx.frame.canary_disp, R.x17);
    try emitCanaryCompare(ctx, symbol);
}

pub fn emitLegacyCanaryInit(ctx: anytype, symbol: []const u8, offset: u32) !void {
    try emitLoadGuardAddress(ctx, R.x16, symbol);
    try encode.encode_LDR64rt(ctx.enc, R.x16, R.x16, 0);
    try ctx.storeSlotAtScratch(offset, R.x16, R.x30);
}

pub fn emitLegacyCanaryCheck(ctx: anytype, symbol: []const u8, offset: u32) !void {
    try ctx.loadSlotAtScratch(offset, R.x16, R.x30);
    try emitCanaryCompare(ctx, symbol);
}
