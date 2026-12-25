const std = @import("std");
const encode = @import("x86_64_gen");
const mir_isel = @import("mir/isel.zig");
const abi = @import("abi.zig");
const Guard = @import("../../mir/frame/hardening.zig").Guard;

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

const thread_guard_offset: i32 = 0x28;

fn emitLoadGuard(ctx: anytype, reg: encode.Reg, guard: Guard) !void {
    switch (guard) {
        .thread_pointer => {
            _ = try mir_isel.requireInst(.MOV64rm_fs);
            try encode.encode_XOR32rr(ctx.enc, reg, reg);
            try encode.encode_MOV64rm_fs(ctx.enc, reg, .{ .base = reg, .disp = thread_guard_offset });
        },
        .symbol => |symbol| {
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
            try encode.encode_MOV64rm(ctx.enc, reg, .{ .base = reg, .disp = 0 });
        },
    }
}

pub fn emitCanaryInit(ctx: anytype, guard: Guard, base: encode.Reg, disp: i32) !void {
    try emitLoadGuard(ctx, .rax, guard);
    try encode.encode_MOV64mr(ctx.enc, .rax, .{ .base = base, .disp = disp });
}

pub fn emitCanaryCheck(ctx: anytype, guard: Guard, base: encode.Reg, disp: i32) !void {
    try encode.encode_MOV64rm(ctx.enc, .r11, .{ .base = base, .disp = disp });
    try emitLoadGuard(ctx, .r10, guard);
    try encode.encode_CMP64rr(ctx.enc, .r11, .r10);
    const ok = try ctx.newLabel();
    try ctx.emitJcc(.e, ok);
    _ = try mir_isel.requireInst(.UD2);
    try encode.encode_UD2(ctx.enc);
    try ctx.bindLabel(ok);
}

fn zeroFromRax(ctx: anytype, bytes: u32) !void {
    if (bytes == 0) return;
    _ = try mir_isel.requireInst(.XOR32rr);
    try encode.encode_XOR32rr(ctx.enc, .rdx, .rdx);

    const qwords = bytes / 8;
    if (qwords > 0) {
        try encode.encode_MOV32ri(ctx.enc, .rcx, @intCast(qwords));
        const loop = try ctx.newLabel();
        try ctx.bindLabel(loop);
        try encode.encode_MOV64mr(ctx.enc, .rdx, .{ .base = .rax, .disp = 0 });
        try encode.encode_ADD64ri32(ctx.enc, .rax, 8);
        try encode.encode_SUB64ri32(ctx.enc, .rcx, 1);
        try ctx.emitJcc(.ne, loop);
    }

    const tail = bytes % 8;
    if (tail > 0) {
        try encode.encode_MOV32ri(ctx.enc, .rcx, @intCast(tail));
        const loop = try ctx.newLabel();
        try ctx.bindLabel(loop);
        try encode.encode_MOV8mr(ctx.enc, .rdx, .{ .base = .rax, .disp = 0 });
        try encode.encode_ADD64ri32(ctx.enc, .rax, 1);
        try encode.encode_SUB64ri32(ctx.enc, .rcx, 1);
        try ctx.emitJcc(.ne, loop);
    }
}

pub fn emitZeroMemoryPreserve(ctx: anytype, base: encode.Reg, bytes: u32) !void {
    if (bytes == 0) return;
    if (base != .rax) {
        try encode.encode_MOV64rr(ctx.enc, .rax, base);
    }
    try zeroFromRax(ctx, bytes);
}

pub fn emitZeroMemoryFromRax(ctx: anytype, bytes: u32) !void {
    try zeroFromRax(ctx, bytes);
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

fn preservedHasXmm(preserved: []const abi.Preserved, xmm: u8) bool {
    for (preserved) |item| {
        switch (item) {
            .xmm => |candidate| if (candidate == xmm) return true,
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
    const gprs = [_]encode.Reg{ .rax, .rcx, .rdx, .rsi, .rdi, .r8, .r9, .r10, .r11 };
    for (gprs) |reg| {
        if (keeps(keep_gprs, @backingInt(reg))) continue;
        if (preservedHasGpr(preserved, reg)) continue;
        try encode.encode_XOR32rr(ctx.enc, reg, reg);
    }
    var xmm: u8 = 0;
    while (xmm < 16) : (xmm += 1) {
        if (keeps(keep_fprs, xmm)) continue;
        if (preservedHasXmm(preserved, xmm)) continue;
        try encode.encode_XORPSrr(ctx.enc, xmm, xmm);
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
