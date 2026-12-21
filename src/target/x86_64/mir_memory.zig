const std = @import("std");
const mir = @import("../../mir/mir.zig");
const encode = @import("encode.zig");

pub fn emitAlloca(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const disp = try ctx.allocaDisp(dst);
    if (try ctx.gprLocation(dst)) |dreg| {
        try ctx.enc.leaRM64(dreg, .rbp, disp);
        return;
    }
    try ctx.enc.leaRM64(.rax, .rbp, disp);
    try ctx.storeRaw(dst, .rax);
}

pub fn emitLoad(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const ptr = inst.operands[0];
    const ty = ctx.func.vregs[dst].ty;
    try ctx.loadRaw(ptr, .rcx);

    if (try ctx.gprLocation(dst)) |dreg| {
        switch (ty.kind) {
            .int => switch (ty.bits) {
                1 => {
                    try ctx.enc.movzxRM8(dreg, .rcx, 0);
                    try ctx.enc.andRegImm32(dreg, 1);
                },
                8 => try ctx.enc.movzxRM8(dreg, .rcx, 0),
                16 => try ctx.enc.movzxRM16(dreg, .rcx, 0),
                32 => try ctx.enc.movRM32(dreg, .rcx, 0),
                64 => try ctx.enc.movRM64(dreg, .rcx, 0),
                else => return error.Unsupported,
            },
            .ptr, .ref => try ctx.enc.movRM64(dreg, .rcx, 0),
            .float => return error.Unsupported,
            else => return error.Unsupported,
        }
        return;
    }

    if (try ctx.xmmLocation(dst)) |xdst| {
        if (ty.kind != .float) return error.Unsupported;
        switch (ty.bits) {
            32 => try ctx.enc.movssLoad(xdst, .rcx, 0),
            64 => try ctx.enc.movsdLoad(xdst, .rcx, 0),
            else => return error.Unsupported,
        }
        return;
    }

    switch (ty.kind) {
        .int => switch (ty.bits) {
            1 => {
                try ctx.enc.movzxRM8(.rax, .rcx, 0);
                try ctx.enc.andRegImm32(.rax, 1);
            },
            8 => try ctx.enc.movzxRM8(.rax, .rcx, 0),
            16 => try ctx.enc.movzxRM16(.rax, .rcx, 0),
            32 => try ctx.enc.movRM32(.rax, .rcx, 0),
            64 => try ctx.enc.movRM64(.rax, .rcx, 0),
            else => return error.Unsupported,
        },
        .ptr, .ref => try ctx.enc.movRM64(.rax, .rcx, 0),
        .float => switch (ty.bits) {
            32 => try ctx.enc.movRM32(.rax, .rcx, 0),
            64 => try ctx.enc.movRM64(.rax, .rcx, 0),
            else => return error.Unsupported,
        },
        else => return error.Unsupported,
    }
    try ctx.storeRaw(dst, .rax);
}

pub fn emitStore(ctx: anytype, inst: mir.Inst) !void {
    const ptr = inst.operands[0];
    const value = inst.operands[1];
    const ty = ctx.func.vregs[value].ty;
    try ctx.loadRaw(ptr, .rcx);

    const value_entry = try ctx.entryOf(value);
    switch (value_entry.location) {
        .gpr => |reg| {
            switch (ty.kind) {
                .int => switch (ty.bits) {
                    1, 8 => try ctx.enc.movMR8(.rcx, 0, reg),
                    16 => try ctx.enc.movMR16(.rcx, 0, reg),
                    32 => try ctx.enc.movMR32(.rcx, 0, reg),
                    64 => try ctx.enc.movMR64(.rcx, 0, reg),
                    else => return error.Unsupported,
                },
                .ptr, .ref => try ctx.enc.movMR64(.rcx, 0, reg),
                else => return error.Unsupported,
            }
            return;
        },
        .xmm => |xmm| {
            if (ty.kind != .float) return error.Unsupported;
            switch (ty.bits) {
                32 => try ctx.enc.movssStore(xmm, .rcx, 0),
                64 => try ctx.enc.movsdStore(xmm, .rcx, 0),
                else => return error.Unsupported,
            }
            return;
        },
        .slot => {},
    }

    try ctx.loadRaw(value, .rax);
    switch (ty.kind) {
        .int => switch (ty.bits) {
            1, 8 => try ctx.enc.movMR8(.rcx, 0, .rax),
            16 => try ctx.enc.movMR16(.rcx, 0, .rax),
            32 => try ctx.enc.movMR32(.rcx, 0, .rax),
            64 => try ctx.enc.movMR64(.rcx, 0, .rax),
            else => return error.Unsupported,
        },
        .ptr, .ref => try ctx.enc.movMR64(.rcx, 0, .rax),
        .float => switch (ty.bits) {
            32 => try ctx.enc.movMR32(.rcx, 0, .rax),
            64 => try ctx.enc.movMR64(.rcx, 0, .rax),
            else => return error.Unsupported,
        },
        else => return error.Unsupported,
    }
}

pub fn emitGlobalAddr(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const symbol = switch (inst.extra) {
        .symbol => |s| s,
        else => return error.Unsupported,
    };
    const dst_gpr = try ctx.gprLocation(dst);
    const target_reg: encode.Reg = dst_gpr orelse .rax;
    const field = try ctx.enc.leaRipRel32Placeholder(target_reg);
    if (field > std.math.maxInt(u32)) return error.OutputTooLarge;
    try ctx.relocs.append(ctx.gpa, .{
        .offset = @intCast(field),
        .symbol = symbol,
        .kind = .pc32,
        .addend = -4,
    });
    if (dst_gpr == null) {
        try ctx.storeRaw(dst, .rax);
    }
}
