const std = @import("std");
const mir = @import("../../mir/mir.zig");
const encode = @import("encode.zig");
const custom_calls = @import("custom_calls.zig");

const int_arg_regs = [_]encode.Reg{ .rdi, .rsi, .rdx, .rcx, .r8, .r9 };

pub fn emitCall(ctx: anytype, inst: mir.Inst) !void {
    const target = switch (inst.extra) {
        .call => |t| t,
        else => return error.Unsupported,
    };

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
                try ctx.loadRaw(arg, reg);
            },
            else => return error.Unsupported,
        }
    }

    if (float_count == 0) {
        try ctx.enc.xorRR32(.rax, .rax);
    } else {
        try ctx.enc.movRI32(.rax, @intCast(float_count));
    }
    switch (target) {
        .symbol => |symbol| try custom_calls.emitCallSymbol(ctx, symbol),
        .indirect => |callee| {
            try ctx.loadRaw(callee, .r11);
            try ctx.enc.callReg(.r11);
        },
    }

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
