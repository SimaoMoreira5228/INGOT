const std = @import("std");
const encode = @import("x86_64_gen");
const mir_isel = @import("mir_isel.zig");

pub fn emitStackProbe(ctx: anytype, bytes: u32, counter: encode.Reg, zero: encode.Reg) !void {
    try encode.encode_MOV32ri(ctx.enc, counter, bytes);
    try encode.encode_XOR32rr(ctx.enc, zero, zero);
    const loop = try ctx.newLabel();
    const final = try ctx.newLabel();
    try ctx.bindLabel(loop);
    try encode.encode_CMP64ri32(ctx.enc, counter, 4096);
    try ctx.emitJcc(.be, final);
    try encode.encode_SUB64ri32(ctx.enc, .rsp, 4096);
    try encode.encode_MOV64mr(ctx.enc, zero, .{ .base = .rsp, .disp = 0 });
    try encode.encode_SUB64ri32(ctx.enc, counter, 4096);
    try ctx.emitJmp(loop);
    try ctx.bindLabel(final);
    try encode.encode_SUB64rr(ctx.enc, .rsp, counter);
    try encode.encode_MOV64mr(ctx.enc, zero, .{ .base = .rsp, .disp = 0 });
}

pub fn emitLoadGuardAddress(ctx: anytype, reg: encode.Reg, symbol: []const u8) !void {
    _ = try mir_isel.requireInst(.LEA64rip);
    try encode.encode_LEA64rip(ctx.enc, reg, 0);
    const field = ctx.enc.len() - 4;
    if (field > std.math.maxInt(u32)) return error.OutputTooLarge;
    try ctx.relocs.append(ctx.gpa, .{
        .offset = @intCast(field),
        .symbol = symbol,
        .kind = .pc32,
        .addend = -4,
    });
}

pub fn emitCanaryInit(ctx: anytype, symbol: []const u8, base: encode.Reg, disp: i32) !void {
    try emitLoadGuardAddress(ctx, .rax, symbol);
    try encode.encode_MOV64rm(ctx.enc, .rax, .{ .base = .rax, .disp = 0 });
    try encode.encode_MOV64mr(ctx.enc, .rax, .{ .base = base, .disp = disp });
}

pub fn emitCanaryCheck(ctx: anytype, symbol: []const u8, base: encode.Reg, disp: i32) !void {
    try encode.encode_MOV64rm(ctx.enc, .r11, .{ .base = base, .disp = disp });
    try emitLoadGuardAddress(ctx, .r10, symbol);
    try encode.encode_MOV64rm(ctx.enc, .r10, .{ .base = .r10, .disp = 0 });
    try encode.encode_CMP64rr(ctx.enc, .r11, .r10);
    const ok = try ctx.newLabel();
    try ctx.emitJcc(.e, ok);
    _ = try mir_isel.requireInst(.UD2);
    try encode.encode_UD2(ctx.enc);
    try ctx.bindLabel(ok);
}
