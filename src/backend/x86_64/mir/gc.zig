const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const encode = @import("x86_64_gen");
const mir_isel = @import("isel.zig");
const custom_calls = @import("../custom_calls.zig");

fn loadActiveFlag(ctx: anytype, dst: encode.Reg, symbol: []const u8) !void {
    _ = try mir_isel.requireOpName("global_addr", 1, &.{.LEA64rip});
    try encode.encode_LEA64rip(ctx.enc, dst, 0);
    const field = ctx.enc.len() - 4;
    if (field > std.math.maxInt(u32)) return error.OutputTooLarge;
    try ctx.relocs.append(ctx.gpa, .{
        .offset = @intCast(field),
        .symbol = symbol,
        .kind = .pc32,
        .addend = -4,
    });
    _ = try mir_isel.requireOpName("load.i64", 1, &.{.MOV64rm});
    try encode.encode_MOV64rm(ctx.enc, dst, .{ .base = dst, .disp = 0 });
}

fn emitRuntimeCall(ctx: anytype, symbol: []const u8) !void {
    _ = try mir_isel.requireOpName("call", 1, &.{.CALLrel32});
    try ctx.leaveYmm(false);
    try custom_calls.emitCallSymbol(ctx, symbol);
}

pub fn emitLoadRef(ctx: anytype, inst: mir.Inst) !void {
    const strategy = ctx.func.gc_strategy orelse return error.Unsupported;
    const hooks = strategy.load orelse return error.Unsupported;
    const dst = inst.dst orelse return error.MissingSlot;
    const ptr = inst.operands[0];
    _ = try mir_isel.requireOpName("load.i64", 1, &.{.MOV64rm});
    try ctx.loadRaw(ptr, .rdi);
    try loadActiveFlag(ctx, .rcx, hooks.flag);
    _ = try mir_isel.requireInst(.TEST64rr);
    try encode.encode_TEST64rr(ctx.enc, .rcx, .rcx);

    const slow = try ctx.newLabel();
    const done = try ctx.newLabel();
    try ctx.emitJcc(.ne, slow);
    try encode.encode_MOV64rm(ctx.enc, .rax, .{ .base = .rdi, .disp = 0 });
    try ctx.emitJmp(done);
    try ctx.bindLabel(slow);
    try emitRuntimeCall(ctx, hooks.function);
    try ctx.stackmap.record(ctx.enc.len());
    try ctx.bindLabel(done);
    try ctx.storeRaw(dst, .rax);
}

pub fn emitStoreRef(ctx: anytype, inst: mir.Inst) !void {
    const strategy = ctx.func.gc_strategy orelse return error.Unsupported;
    const hooks = strategy.store orelse return error.Unsupported;
    const ptr = inst.operands[0];
    const value = inst.operands[1];
    _ = try mir_isel.requireOpName("store.i64", 2, &.{.MOV64mr});
    try ctx.loadRaw(ptr, .rdi);
    try ctx.loadRaw(value, .rsi);
    try loadActiveFlag(ctx, .rcx, hooks.flag);
    _ = try mir_isel.requireInst(.TEST64rr);
    try encode.encode_TEST64rr(ctx.enc, .rcx, .rcx);

    const slow = try ctx.newLabel();
    const done = try ctx.newLabel();
    try ctx.emitJcc(.ne, slow);
    try encode.encode_MOV64mr(ctx.enc, .rsi, .{ .base = .rdi, .disp = 0 });
    try ctx.emitJmp(done);
    try ctx.bindLabel(slow);
    try emitRuntimeCall(ctx, hooks.function);
    try ctx.stackmap.record(ctx.enc.len());
    try ctx.bindLabel(done);
}
