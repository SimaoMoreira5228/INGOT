const mir = @import("../../../mir/mod.zig");
const encode = @import("x86_64_gen");
const ct = @import("../types.zig");
const mir_config = @import("config.zig");
const mir_call = @import("call.zig");
const mir_isel = @import("isel.zig");
const conventions = @import("conventions.zig");
const hardening = @import("../hardening.zig");

const no_disp = @import("../../../mir/frame/layout.zig").no_disp;

pub fn emitCanaryInit(ctx: anytype) !void {
    if (ctx.frame.canary_disp == no_disp) return;
    const guard = ctx.guard orelse return error.MissingSlot;
    try hardening.emitCanaryInit(ctx, guard, .rsp, ctx.frame.canary_disp);
}

pub fn emitCanaryCheck(ctx: anytype) !void {
    if (ctx.frame.canary_disp == no_disp) return;
    const guard = ctx.guard orelse return error.MissingSlot;
    try hardening.emitCanaryCheck(ctx, guard, .rsp, ctx.frame.canary_disp);
}

pub fn prepareTailCall(ctx: anytype) !void {
    if (!ctx.plan.isFast(ctx.current_block)) {
        try emitCanaryCheck(ctx);
        try conventions.restoreRegisters(ctx);
    }
}

pub fn emitFramePrologue(ctx: anytype) !void {
    for (mir_config.callee_gprs, 0..) |id, i| {
        if (!ctx.alloc.callee_used[i]) continue;
        const reg = try mir_config.regFromId(id);
        try encode.encode_PUSH64r(ctx.enc, reg);
        ctx.marks.save(ctx.enc.len());
    }
    if (ctx.frame.frame_size > 0) {
        // NOTE: Windows grows the stack one guard page at a time, so its functions always probe. Its prologues
        // are limited to 255 bytes, which only the looping probe stays within.
        const windows = if (ctx.conventions.own) |own| own.positional else false;
        const probes = ctx.hardening.stack_clash or windows;
        if (probes and ctx.frame.frame_size > 4096 and ctx.conventions.own != null and !windows) {
            try emitUnrolledStackProbe(ctx, ctx.frame.frame_size);
        } else if (probes and ctx.frame.frame_size > 4096) {
            try hardening.emitStackProbe(ctx, ctx.frame.frame_size, .r11, .r10);
        } else if (ctx.frame.frame_size <= 127) {
            try encode.encode_SUB64ri8(ctx.enc, .rsp, @intCast(ctx.frame.frame_size));
        } else {
            try encode.encode_SUB64ri32(ctx.enc, .rsp, @bitCast(ctx.frame.frame_size));
        }
        ctx.marks.alloc_end = ctx.enc.len();
    }
}

// NOTE: a convention may pass arguments in any register, so this probe only reads registers.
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
    // NOTE: a register left unsaved because it is untouched still belongs to the caller.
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
    try conventions.saveRegisters(ctx);
    try storeParams(ctx);
    try emitCanaryInit(ctx);
}

pub fn emitEpilogue(ctx: anytype) !void {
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
        if (!ctx.alloc.callee_used[i]) continue;
        const reg = try mir_config.regFromId(mir_config.callee_gprs[i]);
        try encode.encode_POP64r(ctx.enc, reg);
    }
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
            .int, .ptr, .ref => {
                if (int_count >= int_return_regs.len) return error.Unsupported;
                try ctx.loadRaw(value, int_return_regs[int_count]);
                keep_gprs |= hardening.registerBit(int_return_regs[int_count]);
                int_count += 1;
            },
            else => return error.Unsupported,
        }
    }
    if (!ctx.plan.isFast(ctx.current_block)) {
        try emitCanaryCheck(ctx);
        try conventions.restoreRegisters(ctx);
        try emitEpilogue(ctx);
    }
    try hardening.emitClearCallClobbered(ctx, keep_gprs, keep_fprs, ctx.conventions.saved);
    try encode.encode_RET64(ctx.enc);
}
