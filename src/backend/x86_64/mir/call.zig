const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const encode = @import("x86_64_gen");
const mir_config = @import("config.zig");
const custom_calls = @import("../custom_calls.zig");
const mir_isel = @import("isel.zig");
const frame_emit = @import("frame_emit.zig");
const conventions = @import("conventions.zig");

const int_arg_regs = [_]encode.Reg{ .rdi, .rsi, .rdx, .rcx, .r8, .r9 };

pub fn emitCall(ctx: anytype, inst: mir.Inst) !void {
    const target = switch (inst.extra) {
        .call => |t| t,
        else => return error.Unsupported,
    };

    if (inst.call_cc == .custom) {
        try conventions.emitCustomCall(ctx, inst);
        return;
    }
    if (inst.tail) {
        try conventions.restoreRegisters(ctx);
    }

    var int_count: usize = 0;
    var float_count: usize = 0;
    for (inst.operands) |arg| {
        const ty = ctx.func.vregs[arg].ty;
        switch (ty.kind) {
            .float => {
                if (ty.bits != 32 and ty.bits != 64) return error.Unsupported;
                if (float_count >= 8) return error.Unsupported;
                const xmm: u8 = @intCast(float_count);
                float_count += 1;
                try ctx.loadFloat(arg, xmm);
            },
            .int, .ptr, .ref => {
                if (int_count >= 6) return error.Unsupported;
                const reg = int_arg_regs[int_count];
                int_count += 1;
                if (inst.tail and custom_calls.preservedHasGpr(ctx.conventions.saved, reg)) return error.Unsupported;
                try ctx.loadRaw(arg, reg);
            },
            else => return error.Unsupported,
        }
    }

    if (float_count == 0) {
        _ = try mir_isel.requireInst(.XOR32rr);
        try encode.encode_XOR32rr(ctx.enc, .rax, .rax);
    } else {
        _ = try mir_isel.requireInst(.MOV32ri);
        try encode.encode_MOV32ri(ctx.enc, .rax, @intCast(float_count));
    }
    if (inst.tail) {
        try emitTailJump(ctx, target);
        return;
    }
    switch (target) {
        .symbol => |symbol| {
            _ = try mir_isel.requireOpName("call", 1, &.{.CALLrel32});
            try custom_calls.emitCallSymbol(ctx, symbol);
        },
        .indirect => |callee| {
            _ = try mir_isel.requireOpName("call", 1, &.{.CALL64r});
            try ctx.loadRaw(callee, .r11);
            try encode.encode_CALL64r(ctx.enc, .r11);
        },
    }

    try ctx.stackmap.record(ctx.enc.len());

    if (inst.ty.kind == .void) return;
    const dst = inst.dst orelse return error.MissingSlot;
    switch (inst.ty.kind) {
        .float => try ctx.storeXmm(dst, 0),
        .int => {
            try ctx.canonicalizeRax(inst.ty.bits);
            try ctx.storeRaw(dst, .rax);
        },
        .ptr, .ref => try ctx.storeRaw(dst, .rax),
        else => return error.Unsupported,
    }
}

fn emitTailJump(ctx: anytype, target: mir.CallTarget) !void {
    var indirect: encode.Reg = .r11;
    switch (target) {
        .symbol => {},
        .indirect => |callee| {
            indirect = try conventions.targetRegister(&int_arg_regs, ctx.conventions.saved);
            try ctx.loadRaw(callee, indirect);
        },
    }
    if (!ctx.plan.isFast(ctx.current_block)) {
        try frame_emit.emitEpilogue(ctx);
    }
    switch (target) {
        .symbol => |symbol| try custom_calls.emitJumpSymbol(ctx, symbol),
        .indirect => try encode.encode_JMP64r(ctx.enc, indirect),
    }
}

pub fn storeParams(ctx: anytype) !void {
    var int_index: usize = 0;
    var float_index: usize = 0;
    for (ctx.func.params) |vreg| {
        if (vreg >= ctx.func.vregs.len) return error.MissingSlot;
        const ty = ctx.func.vregs[vreg].ty;
        const location = try ctx.locationOf(vreg);
        switch (ty.kind) {
            .float => {
                if (ty.bits != 32 and ty.bits != 64) return error.Unsupported;
                if (float_index >= 8) return error.Unsupported;
                const xmm: u8 = @intCast(float_index);
                float_index += 1;
                const is_f32 = ty.bits == 32;
                switch (location) {
                    .fpr => |dst| if (dst != xmm) {
                        if (is_f32) {
                            try encode.encode_MOVSSrr(ctx.enc, dst, xmm);
                        } else {
                            try encode.encode_MOVSDrr(ctx.enc, dst, xmm);
                        }
                    },
                    .slot => {
                        const disp = try ctx.valueDisp(vreg);
                        if (is_f32) {
                            try encode.encode_MOVSSmr(ctx.enc, xmm, .{ .base = .rsp, .disp = disp });
                        } else {
                            try encode.encode_MOVSDmr(ctx.enc, xmm, .{ .base = .rsp, .disp = disp });
                        }
                    },
                    .gpr => return error.Unsupported,
                    .unused => return error.MissingSlot,
                }
            },
            .ptr, .ref => {
                if (int_index >= int_arg_regs.len) return error.Unsupported;
                const src = int_arg_regs[int_index];
                int_index += 1;
                switch (location) {
                    .gpr => |id| {
                        const dst = try mir_config.regFromId(id);
                        if (dst != src) try encode.encode_MOV64rr(ctx.enc, dst, src);
                    },
                    .slot => {
                        const disp = try ctx.valueDisp(vreg);
                        try encode.encode_MOV64mr(ctx.enc, src, .{ .base = .rsp, .disp = disp });
                    },
                    .fpr => return error.Unsupported,
                    .unused => return error.MissingSlot,
                }
            },
            .int => {
                if (int_index >= int_arg_regs.len) return error.Unsupported;
                const src = int_arg_regs[int_index];
                int_index += 1;
                switch (location) {
                    .gpr => |id| {
                        const dst = try mir_config.regFromId(id);
                        if (dst != src) try encode.encode_MOV64rr(ctx.enc, dst, src);
                        try ctx.canonicalizeReg(dst, ty.bits);
                    },
                    .slot => {
                        const disp = try ctx.valueDisp(vreg);
                        if (ty.bits == 64) {
                            try encode.encode_MOV64mr(ctx.enc, src, .{ .base = .rsp, .disp = disp });
                        } else {
                            try encode.encode_MOV64rr(ctx.enc, .rax, src);
                            try ctx.canonicalizeRax(ty.bits);
                            try encode.encode_MOV64mr(ctx.enc, .rax, .{ .base = .rsp, .disp = disp });
                        }
                    },
                    .fpr => return error.Unsupported,
                    .unused => return error.MissingSlot,
                }
            },
            else => return error.Unsupported,
        }
    }
}

pub fn emitCallSecond(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    if (inst.ty.kind != .int and !inst.ty.isPointer()) return error.Unsupported;
    try ctx.canonicalizeReg(.rdx, inst.ty.bits);
    try ctx.storeRaw(dst, .rdx);
}
