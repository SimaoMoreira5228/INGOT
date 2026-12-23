const mir = @import("../../mir/mir.zig");
const encode = @import("x86_64_gen");
const ct = @import("codegen_types.zig");
const mir_config = @import("mir_config.zig");
const mir_call = @import("mir_call.zig");
const mir_isel = @import("mir_isel.zig");
const hardening = @import("hardening.zig");

const no_disp = @import("../../mir/frame/layout.zig").no_disp;

pub fn emitCanaryInit(ctx: anytype) !void {
    if (ctx.frame.canary_disp == no_disp) return;
    const symbol = ctx.guard_symbol orelse return error.MissingSlot;
    try hardening.emitCanaryInit(ctx, symbol, .rsp, ctx.frame.canary_disp);
}

pub fn emitCanaryCheck(ctx: anytype) !void {
    if (ctx.frame.canary_disp == no_disp) return;
    const symbol = ctx.guard_symbol orelse return error.MissingSlot;
    try hardening.emitCanaryCheck(ctx, symbol, .rsp, ctx.frame.canary_disp);
}

pub fn emitFramePrologue(ctx: anytype) !void {
    for (mir_config.callee_gprs, 0..) |id, i| {
        if (!ctx.alloc.callee_used[i]) continue;
        const reg = try mir_config.regFromId(id);
        try encode.encode_PUSH64r(ctx.enc, reg);
    }
    if (ctx.frame.frame_size > 0) {
        if (ctx.hardening.stack_clash and ctx.frame.frame_size > 4096) {
            try hardening.emitStackProbe(ctx, ctx.frame.frame_size, .r11, .r10);
        } else if (ctx.frame.frame_size <= 127) {
            try encode.encode_SUB64ri8(ctx.enc, .rsp, @intCast(ctx.frame.frame_size));
        } else {
            try encode.encode_SUB64ri32(ctx.enc, .rsp, @bitCast(ctx.frame.frame_size));
        }
    }
}

pub fn emitPrologue(ctx: anytype) !void {
    if (ctx.hardening.cet) {
        _ = try mir_isel.requireInst(.ENDBR64);
        try encode.encode_ENDBR64(ctx.enc);
    }
    if (ctx.plan.frameless or ctx.plan.prologue_block != null) {
        try mir_call.storeParams(ctx);
        return;
    }
    try emitFramePrologue(ctx);
    try mir_call.storeParams(ctx);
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
    var preserve_gpr: ?encode.Reg = null;
    var preserve_gpr2: ?encode.Reg = null;
    var preserve_xmm: ?u8 = null;
    if (ctx.func.ret_ty.kind != .void) {
        if (ctx.func.ret_arity == 2) {
            if (inst.operands.len != 2) return error.Unsupported;
            try ctx.loadRaw(inst.operands[1], .rdx);
            try ctx.loadRaw(inst.operands[0], .rax);
            preserve_gpr = .rax;
            preserve_gpr2 = .rdx;
        } else {
            if (inst.operands.len != 1) return error.Unsupported;
            const value = inst.operands[0];
            switch (ctx.func.ret_ty.kind) {
                .float => {
                    try ctx.loadFloat(value, 0);
                    preserve_xmm = 0;
                },
                .int, .ptr, .ref => {
                    try ctx.loadRaw(value, .rax);
                    preserve_gpr = .rax;
                },
                else => return error.Unsupported,
            }
        }
    }
    if (!ctx.plan.isFast(ctx.current_block)) {
        try emitCanaryCheck(ctx);
        try emitEpilogue(ctx);
    }
    try hardening.emitClearCallClobbered(ctx, preserve_gpr, preserve_gpr2, preserve_xmm, &.{});
    try encode.encode_RET64(ctx.enc);
}
