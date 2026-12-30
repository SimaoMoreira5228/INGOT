const std = @import("std");
const report_emit = @import("report.zig");
const mir = @import("../../../mir/mod.zig");
const encode = @import("x86_64_gen");
const mir_config = @import("config.zig");
const arg_places = @import("../../../mir/arg_places.zig");
const mir_call = @import("call.zig");
const mir_x87 = @import("x87.zig");
const mir_isel = @import("isel.zig");
const conventions = @import("conventions.zig");
const hardening = @import("../hardening.zig");

const no_disp = @import("../../../mir/frame/layout.zig").no_disp;
const anchor_size = 16;

pub fn emitCanaryInit(ctx: anytype) !void {
    if (ctx.frame.canary_disp == no_disp) return;
    const guard = ctx.guard orelse return error.MissingSlot;
    try hardening.emitCanaryInit(ctx, guard, ctx.base, ctx.frame.canary_disp);
}

pub fn emitCanaryCheck(ctx: anytype) !void {
    if (ctx.frame.canary_disp == no_disp) return;
    const guard = ctx.guard orelse return error.MissingSlot;
    try hardening.emitCanaryCheck(ctx, guard, ctx.base, ctx.frame.canary_disp);
}

pub fn prepareTailCall(ctx: anytype) !void {
    if (!ctx.plan.isFast(ctx.current_block)) {
        try emitCanaryCheck(ctx);
        try conventions.restoreRegisters(ctx);
    }
}

pub fn linksFrame(ctx: anytype) bool {
    return ctx.hardening.keep_frame_pointer or ctx.conventions.realignment() != null;
}

// NOTE: a linked frame pushes `rbp` first and apart from the rest, so that it holds the entry `sp`.
fn pushedRegister(ctx: anytype, index: usize) !?encode.Reg {
    if (!ctx.alloc.callee_used[index]) return null;
    const reg = try mir_config.regFromId(mir_config.callee_gprs[index]);
    if (reg == .rbp and linksFrame(ctx)) return null;
    return reg;
}

pub fn pushedBytes(ctx: anytype) !u32 {
    var bytes: u32 = 0;
    for (0..mir_config.callee_gprs.len) |index| {
        if (try pushedRegister(ctx, index) != null) bytes += 8;
    }
    return bytes;
}

pub fn savedBytes(ctx: anytype) !u32 {
    const link_bytes: u32 = if (linksFrame(ctx)) 8 else 0;
    return link_bytes + try pushedBytes(ctx);
}

// NOTE: realigning moves `rsp` an unknown distance, so only `rbp` still finds the caller's arguments.
pub fn incomingAddress(ctx: anytype, index: usize) !encode.AddrMode {
    const slot = arg_places.stack_slot_size;
    if (ctx.conventions.realignment() != null) {
        return .{ .base = .rbp, .disp = @intCast((2 + index) * slot) };
    }
    const above_frame = try savedBytes(ctx) + (1 + index) * slot;
    return .{ .base = ctx.base, .disp = @intCast(ctx.frame.frame_size + above_frame) };
}

pub fn emitFramePrologue(ctx: anytype) !void {
    if (linksFrame(ctx)) {
        try encode.encode_PUSH64r(ctx.enc, .rbp);
        ctx.marks.save(ctx.enc.len());
        try encode.encode_MOV64rr(ctx.enc, .rbp, .rsp);
    }
    for (0..mir_config.callee_gprs.len) |index| {
        const reg = (try pushedRegister(ctx, index)) orelse continue;
        try encode.encode_PUSH64r(ctx.enc, reg);
        ctx.marks.save(ctx.enc.len());
    }
    try allocateFrame(ctx, ctx.frame.frame_size);
}

pub fn realignFrame(ctx: anytype) !void {
    const alignment = ctx.conventions.realignment() orelse return;
    try allocateFrame(ctx, ctx.frame.frame_size + anchor_size);
    try encode.encode_AND64ri32(ctx.enc, .rsp, -@as(i32, @intCast(alignment)));
    try encode.encode_MOV64mr(ctx.enc, .rbp, .{ .base = .rsp, .disp = @intCast(ctx.frame.frame_size) });
}

fn returnToSaveArea(ctx: anytype) !void {
    const below = try pushedBytes(ctx) + ctx.frame.frame_size;
    if (ctx.hardening.keep_frame_pointer) {
        try encode.encode_LEA64rm(ctx.enc, .rsp, .{ .base = .rbp, .disp = -@as(i32, @intCast(below)) });
        return;
    }
    try encode.encode_MOV64rm(ctx.enc, .rbp, .{ .base = .rsp, .disp = @intCast(ctx.frame.frame_size) });
    try encode.encode_SUB64ri32(ctx.enc, .rbp, @bitCast(below));
    try encode.encode_MOV64rr(ctx.enc, .rsp, .rbp);
}

fn allocateFrame(ctx: anytype, bytes: u32) !void {
    if (bytes > 0) {
        // NOTE: Windows must probe every page, and only the looping probe fits its 255-byte prologue limit.
        const windows = if (ctx.conventions.own) |own| own.positional else false;
        const probes = ctx.hardening.stack_clash or windows;
        if (probes and bytes > 4096 and ctx.conventions.own != null and !windows) {
            try emitUnrolledStackProbe(ctx, bytes);
        } else if (probes and bytes > 4096) {
            try hardening.emitStackProbe(ctx, bytes, .r11, .r10);
        } else if (bytes <= 127) {
            try encode.encode_SUB64ri8(ctx.enc, .rsp, @intCast(bytes));
        } else {
            try encode.encode_SUB64ri32(ctx.enc, .rsp, @bitCast(bytes));
        }
        ctx.marks.alloc_end = ctx.enc.len();
    }
}

// NOTE: any register may hold an argument, so this probe only reads registers.
fn emitUnrolledStackProbe(ctx: anytype, bytes: u32) !void {
    var probed: u32 = 4096;
    while (probed < bytes) : (probed += 4096) {
        const disp: i32 = -@as(i32, @intCast(probed));
        try encode.encode_MOV64mr(ctx.enc, .rax, .{ .base = .rsp, .disp = disp });
    }
    try encode.encode_SUB64ri32(ctx.enc, .rsp, @bitCast(bytes));
}

fn storeParams(ctx: anytype) !void {
    if (ctx.conventions.own) |own| {
        try conventions.storeParams(ctx, own);
    } else {
        try mir_call.storeParams(ctx);
    }
}

pub fn emitClearCallClobbered(ctx: anytype, preserve_gpr: ?encode.Reg, preserve_xmm: ?u8) !void {
    // NOTE: an untouched, unsaved register still belongs to the caller.
    const preserved = if (ctx.conventions.own) |own| own.preserved else ctx.conventions.saved;
    try hardening.emitClearCallClobbered(ctx, hardening.registerBit(preserve_gpr), hardening.registerBit(preserve_xmm), preserved);
}

pub fn emitPrologue(ctx: anytype) !void {
    if (ctx.hardening.cet) {
        _ = try mir_isel.requireInst(.ENDBR64);
        try encode.encode_ENDBR64(ctx.enc);
    }
    if (ctx.plan.frameless or ctx.plan.prologue_block != null) {
        try storeParams(ctx);
        return;
    }
    try emitFramePrologue(ctx);
    if (ctx.base != .rsp) {
        try encode.encode_MOV64rr(ctx.enc, ctx.base, .rsp);
        ctx.marks.cfa_register_end = ctx.enc.len();
    }
    try conventions.saveRegisters(ctx);
    try realignFrame(ctx);
    try storeParams(ctx);
    try emitCanaryInit(ctx);
}

pub fn emitEpilogue(ctx: anytype) !void {
    if (ctx.base != .rsp) try encode.encode_MOV64rr(ctx.enc, .rsp, ctx.base);
    if (ctx.conventions.realignment() != null) {
        try returnToSaveArea(ctx);
        try conventions.restoreSaved(ctx);
    }
    if (ctx.frame.frame_size > 0) {
        if (ctx.frame.frame_size <= 127) {
            try encode.encode_ADD64ri8(ctx.enc, .rsp, @intCast(ctx.frame.frame_size));
        } else {
            try encode.encode_ADD64ri32(ctx.enc, .rsp, @bitCast(ctx.frame.frame_size));
        }
    }
    var i = mir_config.callee_gprs.len;
    while (i > 0) {
        i -= 1;
        const reg = (try pushedRegister(ctx, i)) orelse continue;
        try encode.encode_POP64r(ctx.enc, reg);
    }
    if (linksFrame(ctx)) try encode.encode_POP64r(ctx.enc, .rbp);
}

pub fn emitRet(ctx: anytype, inst: mir.Inst) !void {
    _ = try mir_isel.requireOpName("ret", 0, &.{.RET64});
    if (ctx.conventions.own) |own| {
        try conventions.emitCustomReturn(ctx, inst, own);
        return;
    }
    var keep_gprs: u32 = 0;
    var keep_fprs: u32 = 0;
    const results: usize = if (ctx.func.ret_ty.kind == .void) 0 else ctx.func.ret_arity;
    if (inst.operands.len != results) return error.Unsupported;

    const int_return_regs = [_]encode.Reg{ .rax, .rdx };
    var int_count: usize = 0;
    var float_count: u8 = 0;
    for (inst.operands) |value| {
        switch (ctx.func.vregs[value].ty.kind) {
            .float => {
                if (float_count >= 2) return error.Unsupported;
                try ctx.loadFloat(value, float_count);
                keep_fprs |= hardening.registerBit(float_count);
                float_count += 1;
            },
            .vector => {
                if (float_count >= 1) return error.Unsupported;
                try ctx.loadVector(value, float_count);
                keep_fprs |= hardening.registerBit(float_count);
                float_count += 1;
            },
            .x87 => try mir_x87.pushReturn(ctx, value),
            .int, .ptr, .ref => {
                if (int_count >= int_return_regs.len) return error.Unsupported;
                const misplaced = try ctx.isElsewhere(value, int_return_regs[int_count]);
                try report_emit.note(ctx, .register_copy, "return_value", @intFromBool(misplaced));
                try ctx.loadRaw(value, int_return_regs[int_count]);
                keep_gprs |= hardening.registerBit(int_return_regs[int_count]);
                int_count += 1;
            },
            else => return error.Unsupported,
        }
    }
    const framed = !ctx.plan.isFast(ctx.current_block);
    if (framed) {
        if (ctx.shared_return) |shared| return jumpBack(ctx, shared.start);
    }
    const start = ctx.enc.len();
    if (framed) {
        try emitCanaryCheck(ctx);
        try conventions.restoreRegisters(ctx);
        try emitEpilogue(ctx);
    }
    try hardening.emitClearCallClobbered(ctx, keep_gprs, keep_fprs, ctx.conventions.saved);
    try ctx.leaveYmm(inst.operands.len == 1 and ctx.func.vregs[inst.operands[0]].ty.isYmm());
    try encode.encode_RET64(ctx.enc);
    // NOTE: the return type is one, so every framed return ends alike, and a long end is worth a jump.
    if (framed and ctx.enc.len() - start > jump_bytes) ctx.shared_return = .{ .start = start };
}

pub const SharedReturn = struct {
    start: usize,
};

const jump_bytes = 5;

fn jumpBack(ctx: anytype, target: usize) !void {
    const short_end = ctx.enc.len() + 2;
    if (std.math.cast(i8, @as(i64, @intCast(target)) - @as(i64, @intCast(short_end)))) |disp| {
        return encode.encode_JMPrel8(ctx.enc, disp);
    }
    try encode.encode_JMPrel32(ctx.enc, 0);
    const end = ctx.enc.len();
    const back: i32 = -(std.math.cast(i32, end - target) orelse return error.OutputTooLarge);
    encode.patchRel32(ctx.enc, end - 4, back);
}
