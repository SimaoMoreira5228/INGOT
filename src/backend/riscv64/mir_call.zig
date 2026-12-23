const std = @import("std");
const mir = @import("../../mir/mir.zig");
const encode = @import("riscv64_gen");
const mir_isel = @import("mir_isel.zig");

const R = encode.Regs;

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
                const fpr: encode.FReg = encode.FRegs.fa0 + @as(encode.FReg, @intCast(float_count));
                float_count += 1;
                try ctx.loadFloat(arg, fpr);
            },
            .int, .ptr, .ref => {
                if (int_count >= 8) return error.Unsupported;
                const reg: encode.Reg = R.a0 + @as(encode.Reg, @intCast(int_count));
                int_count += 1;
                try ctx.loadRaw(arg, reg);
            },
            else => return error.Unsupported,
        }
    }

    _ = try mir_isel.requireOpName("call", 1, &.{.JALR});
    switch (target) {
        .symbol => |symbol| {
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
            try encode.encode_JALR(ctx.enc, R.ra, R.ra, 0);
        },
        .indirect => |callee| {
            try ctx.loadGprWithScratch(callee, R.t0, R.t1);
            try encode.encode_JALR(ctx.enc, R.ra, R.t0, 0);
        },
    }

    try ctx.stackmap.record(ctx.enc.len());

    if (inst.ty.kind == .void) return;
    const dst = inst.dst orelse return error.MissingSlot;
    switch (inst.ty.kind) {
        .float => try ctx.storeFloat(dst, encode.FRegs.fa0),
        .int => {
            try ctx.canonicalizeReg(R.a0, inst.ty.bits);
            try ctx.storeRaw(dst, R.a0);
        },
        .ptr, .ref => try ctx.storeRaw(dst, R.a0),
        else => return error.Unsupported,
    }
}

pub fn emitCallSecond(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    if (inst.ty.kind != .int and !inst.ty.isPointer()) return error.Unsupported;
    try ctx.canonicalizeReg(R.a1, inst.ty.bits);
    try ctx.storeRaw(dst, R.a1);
}
