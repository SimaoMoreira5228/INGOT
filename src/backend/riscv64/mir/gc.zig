const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const encode = @import("riscv64_gen");
const mir_isel = @import("isel.zig");

const R = encode.Regs;

fn emitSymbolAddress(ctx: anytype, reg: encode.Reg, symbol: []const u8) !void {
    _ = try mir_isel.requireInst(.AUIPC);
    const auipc_offset = ctx.enc.len();
    if (auipc_offset > std.math.maxInt(u32)) return error.OutputTooLarge;
    try encode.encode_AUIPC(ctx.enc, reg, 0);
    try ctx.relocs.append(ctx.gpa, .{
        .offset = @intCast(auipc_offset),
        .symbol = symbol,
        .kind = .riscv_pcrel_hi20,
        .addend = 0,
    });

    _ = try mir_isel.requireInst(.ADDI);
    const add_offset = ctx.enc.len();
    if (add_offset > std.math.maxInt(u32)) return error.OutputTooLarge;
    try encode.encode_ADDI(ctx.enc, reg, reg, 0);
    try ctx.relocs.append(ctx.gpa, .{
        .offset = @intCast(add_offset),
        .symbol = symbol,
        .kind = .riscv_pcrel_lo12_i,
        .addend = 0,
        .anchor = @intCast(auipc_offset),
    });
}

fn loadActiveFlag(ctx: anytype, reg: encode.Reg, symbol: []const u8) !void {
    try emitSymbolAddress(ctx, reg, symbol);
    _ = try mir_isel.requireInst(.LD);
    try encode.encode_LD(ctx.enc, reg, reg, 0);
}

fn emitRuntimeCall(ctx: anytype, symbol: []const u8) !void {
    _ = try mir_isel.requireInst(.AUIPC);
    const offset = ctx.enc.len();
    if (offset > std.math.maxInt(u32)) return error.OutputTooLarge;
    try encode.encode_AUIPC(ctx.enc, R.ra, 0);
    try ctx.relocs.append(ctx.gpa, .{
        .offset = @intCast(offset),
        .symbol = symbol,
        .kind = .riscv_call_plt,
        .addend = 0,
    });
    _ = try mir_isel.requireInst(.JALR);
    try encode.encode_JALR(ctx.enc, R.ra, R.ra, 0);
}

pub fn emitLoadRef(ctx: anytype, inst: mir.Inst) !void {
    const strategy = ctx.func.gc_strategy orelse return error.Unsupported;
    const hooks = strategy.load orelse return error.Unsupported;
    const dst = inst.dst orelse return error.MissingSlot;
    const ptr = inst.operands[0];
    _ = try mir_isel.requireOpName("load.i64", 1, &.{.LD});
    try ctx.loadRaw(ptr, R.a0);
    try loadActiveFlag(ctx, R.t0, hooks.flag);

    const slow = try ctx.newLabel();
    const done = try ctx.newLabel();
    try ctx.emitBranch(.ne, R.t0, R.zero, slow);
    try encode.encode_LD(ctx.enc, R.a0, R.a0, 0);
    try ctx.emitJmp(done);
    try ctx.bindLabel(slow);
    try emitRuntimeCall(ctx, hooks.function);
    try ctx.stackmap.record(ctx.enc.len());
    try ctx.bindLabel(done);
    try ctx.storeRaw(dst, R.a0);
}

pub fn emitStoreRef(ctx: anytype, inst: mir.Inst) !void {
    const strategy = ctx.func.gc_strategy orelse return error.Unsupported;
    const hooks = strategy.store orelse return error.Unsupported;
    const ptr = inst.operands[0];
    const value = inst.operands[1];
    _ = try mir_isel.requireOpName("store.i64", 2, &.{.SD});
    try ctx.loadRaw(ptr, R.a0);
    try ctx.loadRaw(value, R.a1);
    try loadActiveFlag(ctx, R.t0, hooks.flag);

    const slow = try ctx.newLabel();
    const done = try ctx.newLabel();
    try ctx.emitBranch(.ne, R.t0, R.zero, slow);
    try encode.encode_SD(ctx.enc, R.a1, R.a0, 0);
    try ctx.emitJmp(done);
    try ctx.bindLabel(slow);
    try emitRuntimeCall(ctx, hooks.function);
    try ctx.stackmap.record(ctx.enc.len());
    try ctx.bindLabel(done);
}
