const std = @import("std");
const encode = @import("aarch64_gen");
const mir_isel = @import("mir/isel.zig");
const mir_memory = @import("mir/memory.zig");
const move_imm = @import("move_imm.zig");
const frame_layout = @import("../../mir/frame/layout.zig");
const Guard = @import("../../mir/frame/hardening.zig").Guard;
const abi = @import("abi.zig");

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

pub fn emitLoadGuardAddress(ctx: anytype, reg: encode.Reg, guard: Guard) !void {
    const symbol = switch (guard) {
        .symbol => |name| name,
        .thread_pointer => return error.Unsupported,
    };
    if (ctx.pic) return mir_memory.emitGotLoad(ctx, reg, symbol);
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

fn emitCanaryCompare(ctx: anytype, guard: Guard) !void {
    try emitLoadGuardAddress(ctx, R.x17, guard);
    try encode.encode_LDR64rt(ctx.enc, R.x17, R.x17, 0);
    try encode.encode_CMP64rr(ctx.enc, R.x16, R.x17);
    const ok = try ctx.newLabel();
    try ctx.emitBcc(.eq, ok);
    _ = try mir_isel.requireInst(.BRK);
    try encode.encode_BRK(ctx.enc, 1);
    try ctx.bindLabel(ok);
}

pub fn emitMirCanaryInit(ctx: anytype, guard: Guard) !void {
    if (ctx.frame.canary_disp == frame_layout.no_disp) return;
    try emitLoadGuardAddress(ctx, R.x16, guard);
    try encode.encode_LDR64rt(ctx.enc, R.x16, R.x16, 0);
    try ctx.storeSlotGprUsing(R.x16, ctx.frame.canary_disp, R.x17);
}

pub fn emitMirCanaryCheck(ctx: anytype, guard: Guard) !void {
    if (ctx.frame.canary_disp == frame_layout.no_disp) return;
    try ctx.loadSlotGprUsing(R.x16, ctx.frame.canary_disp, R.x17);
    try emitCanaryCompare(ctx, guard);
}

pub fn emitLegacyCanaryInit(ctx: anytype, guard: Guard, offset: u32) !void {
    try emitLoadGuardAddress(ctx, R.x16, guard);
    try encode.encode_LDR64rt(ctx.enc, R.x16, R.x16, 0);
    try ctx.storeSlotAtScratch(offset, R.x16, R.x30);
}

pub fn emitLegacyCanaryCheck(ctx: anytype, guard: Guard, offset: u32) !void {
    try ctx.loadSlotAtScratch(offset, R.x16, R.x30);
    try emitCanaryCompare(ctx, guard);
}

pub fn emitZeroMemory(ctx: anytype, base: encode.Reg, bytes: u32) !void {
    if (bytes == 0) return;
    try encode.encode_ORR64rr(ctx.enc, R.x8, base, base);
    try encode.encode_ORR64rr(ctx.enc, R.x17, R.xzr, R.xzr);

    const qwords = bytes / 8;
    if (qwords > 0) {
        move_imm.emit(ctx.enc, R.x16, qwords) catch return error.InvalidImmediate;
        const loop = try ctx.newLabel();
        try ctx.bindLabel(loop);
        try encode.encode_STR64rt(ctx.enc, R.x17, R.x8, 0);
        try encode.encode_ADD64ri(ctx.enc, R.x8, R.x8, 8);
        try encode.encode_SUB64ri(ctx.enc, R.x16, R.x16, 1);
        try ctx.emitCbnz(R.x16, loop);
    }

    const tail = bytes % 8;
    if (tail > 0) {
        move_imm.emit(ctx.enc, R.x16, tail) catch return error.InvalidImmediate;
        const loop = try ctx.newLabel();
        try ctx.bindLabel(loop);
        try encode.encode_STR8rt(ctx.enc, R.x17, R.x8, 0);
        try encode.encode_ADD64ri(ctx.enc, R.x8, R.x8, 1);
        try encode.encode_SUB64ri(ctx.enc, R.x16, R.x16, 1);
        try ctx.emitCbnz(R.x16, loop);
    }
}

fn preservedHasGpr(preserved: []const abi.Preserved, reg: encode.Reg) bool {
    for (preserved) |item| {
        switch (item) {
            .gpr => |candidate| if (candidate == reg) return true,
            else => {},
        }
    }
    return false;
}

fn preservedHasFpr(preserved: []const abi.Preserved, fpr: encode.FReg) bool {
    for (preserved) |item| {
        switch (item) {
            .fpr => |candidate| if (candidate == fpr) return true,
            else => {},
        }
    }
    return false;
}

pub fn emitClearCallClobbered(
    ctx: anytype,
    keep_gprs: u32,
    keep_fprs: u32,
    preserved: []const abi.Preserved,
) !void {
    if (!ctx.hardening.clear_call_clobbered) return;

    var reg_index: u8 = 0;
    while (reg_index < 18) : (reg_index += 1) {
        const reg: encode.Reg = @intCast(reg_index);
        if (keeps(keep_gprs, reg)) continue;
        if (preservedHasGpr(preserved, reg)) continue;
        try encode.encode_ORR64rr(ctx.enc, reg, R.xzr, R.xzr);
    }

    var fpr_index: u8 = 0;
    while (fpr_index < 32) : (fpr_index += 1) {
        if (fpr_index >= 8 and fpr_index < 16) continue;
        const fpr: encode.FReg = @intCast(fpr_index);
        if (keeps(keep_fprs, fpr)) continue;
        if (preservedHasFpr(preserved, fpr)) continue;
        try encode.encode_FMOVDGpr(ctx.enc, fpr, R.xzr);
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
