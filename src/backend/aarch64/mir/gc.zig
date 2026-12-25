const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const encode = @import("aarch64_gen");
const mir_isel = @import("isel.zig");
const custom_calls = @import("../custom_calls.zig");

const R = encode.Regs;

fn loadActiveFlag(ctx: anytype, dst: encode.Reg, symbol: []const u8) !void {
    _ = try mir_isel.requireInst(.ADRP);
    const adrp_offset = ctx.enc.len();
    try encode.encode_ADRP(ctx.enc, dst, 0, 0);
    if (adrp_offset > std.math.maxInt(u32)) return error.OutputTooLarge;
    try ctx.relocs.append(ctx.gpa, .{
        .offset = @intCast(adrp_offset),
        .symbol = symbol,
        .kind = .adr_prel_pg_hi21,
        .addend = 0,
    });

    _ = try mir_isel.requireInst(.ADD64ri);
    const add_offset = ctx.enc.len();
    try encode.encode_ADD64ri(ctx.enc, dst, dst, 0);
    if (add_offset > std.math.maxInt(u32)) return error.OutputTooLarge;
    try ctx.relocs.append(ctx.gpa, .{
        .offset = @intCast(add_offset),
        .symbol = symbol,
        .kind = .add_abs_lo12_nc,
        .addend = 0,
    });

    _ = try mir_isel.requireInst(.LDR64rt);
    try encode.encode_LDR64rt(ctx.enc, dst, dst, 0);
}

fn emitRuntimeCall(ctx: anytype, symbol: []const u8) !void {
    _ = try mir_isel.requireOpName("call", 1, &.{.BL});
    try custom_calls.emitCallSymbol(ctx, symbol);
}

pub fn emitLoadRef(ctx: anytype, inst: mir.Inst) !void {
    const strategy = ctx.func.gc_strategy orelse return error.Unsupported;
    const hooks = strategy.load orelse return error.Unsupported;
    const dst = inst.dst orelse return error.MissingSlot;
    const ptr = inst.operands[0];
    _ = try mir_isel.requireOpName("load.i64", 1, &.{.LDR64rt});
    try ctx.loadRaw(ptr, R.x0);
    try loadActiveFlag(ctx, R.x16, hooks.flag);

    const slow = try ctx.newLabel();
    const done = try ctx.newLabel();
    _ = try mir_isel.requireInst(.CBNZ);
    try ctx.emitCbnz(R.x16, slow);
    try encode.encode_LDR64rt(ctx.enc, R.x0, R.x0, 0);
    try ctx.emitJmp(done);
    try ctx.bindLabel(slow);
    try emitRuntimeCall(ctx, hooks.function);
    try ctx.stackmap.record(ctx.enc.len());
    try ctx.bindLabel(done);
    try ctx.storeRaw(dst, R.x0);
}

pub fn emitStoreRef(ctx: anytype, inst: mir.Inst) !void {
    const strategy = ctx.func.gc_strategy orelse return error.Unsupported;
    const hooks = strategy.store orelse return error.Unsupported;
    const ptr = inst.operands[0];
    const value = inst.operands[1];
    _ = try mir_isel.requireOpName("store.i64", 2, &.{.STR64rt});
    try ctx.loadRaw(ptr, R.x0);
    try ctx.loadRaw(value, R.x1);
    try loadActiveFlag(ctx, R.x16, hooks.flag);

    const slow = try ctx.newLabel();
    const done = try ctx.newLabel();
    _ = try mir_isel.requireInst(.CBNZ);
    try ctx.emitCbnz(R.x16, slow);
    try encode.encode_STR64rt(ctx.enc, R.x1, R.x0, 0);
    try ctx.emitJmp(done);
    try ctx.bindLabel(slow);
    try emitRuntimeCall(ctx, hooks.function);
    try ctx.stackmap.record(ctx.enc.len());
    try ctx.bindLabel(done);
}
