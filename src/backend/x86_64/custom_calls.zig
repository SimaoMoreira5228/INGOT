const std = @import("std");
const ir = @import("../../ir/mod.zig");
const encode = @import("x86_64_gen");
const abi = @import("abi.zig");

const Reg = encode.Reg;

pub fn emitCallSymbol(ctx: anytype, symbol: []const u8) !void {
    try encode.encode_CALLrel32(ctx.enc, 0);
    const field = ctx.enc.len() - 4;
    if (field > std.math.maxInt(u32)) return error.OutputTooLarge;
    try ctx.relocs.append(ctx.gpa, .{
        .offset = @intCast(field),
        .symbol = symbol,
        .kind = .call32,
        .addend = -4,
    });
}

pub fn emitJumpSymbol(ctx: anytype, symbol: []const u8) !void {
    try encode.encode_JMPrel32(ctx.enc, 0);
    const field = ctx.enc.len() - 4;
    if (field > std.math.maxInt(u32)) return error.OutputTooLarge;
    try ctx.relocs.append(ctx.gpa, .{
        .offset = @intCast(field),
        .symbol = symbol,
        .kind = .jump32,
        .addend = -4,
    });
}

pub fn leaveFrame(ctx: anytype) !void {
    try encode.encode_MOV64rr(ctx.enc, .rsp, .rbp);
    try encode.encode_POP64r(ctx.enc, .rbp);
}

pub fn preservedHasGpr(preserved: []const abi.Preserved, reg: Reg) bool {
    for (preserved) |item| {
        switch (item) {
            .gpr => |candidate| if (candidate == reg) return true,
            else => {},
        }
    }
    return false;
}

pub fn preservedHasXmm(preserved: []const abi.Preserved, xmm: abi.Xmm) bool {
    for (preserved) |item| {
        switch (item) {
            .xmm => |candidate| if (candidate == xmm) return true,
            else => {},
        }
    }
    return false;
}

fn selectIndirectReg(ctx: anytype, conv: abi.Convention, tail: bool) !Reg {
    const scratch = [_]Reg{ .r11, .r10, .rax, .rcx, .rdx, .rsi, .rdi, .r8, .r9 };
    for (scratch) |candidate| {
        if (conv.usesArgGpr(candidate)) continue;
        if (tail and preservedHasGpr(ctx.preserved, candidate)) continue;
        return candidate;
    }

    const extra = [_]Reg{ .rbx, .r12, .r13, .r14, .r15 };
    for (extra) |candidate| {
        if (conv.usesArgGpr(candidate)) continue;
        if (tail and preservedHasGpr(ctx.preserved, candidate)) continue;
        return candidate;
    }
    return error.Unsupported;
}

fn loadCustomArgs(ctx: anytype, conv: abi.Convention, arg_values: []*ir.Value) !void {
    var int_i: usize = 0;
    var float_i: usize = 0;
    for (arg_values) |arg| {
        const disp = try ctx.dispOf(arg);
        switch (arg.ty.kind) {
            .float => {
                if (arg.ty.bits != 32 and arg.ty.bits != 64) return error.Unsupported;
                if (float_i >= conv.fp_args.len) return error.Unsupported;
                const xmm = conv.fp_args[float_i];
                float_i += 1;
                if (arg.ty.bits == 32) {
                    try encode.encode_MOVSSrm(ctx.enc, xmm, .{ .base = .rbp, .disp = disp });
                } else {
                    try encode.encode_MOVSDrm(ctx.enc, xmm, .{ .base = .rbp, .disp = disp });
                }
            },
            .int, .ptr, .ref => {
                if (int_i >= conv.args.len) return error.Unsupported;
                const reg = conv.args[int_i];
                int_i += 1;
                try encode.encode_MOV64rm(ctx.enc, reg, .{ .base = .rbp, .disp = disp });
            },
            else => return error.Unsupported,
        }
    }
}

fn validateTailArgsPreserved(ctx: anytype, conv: abi.Convention, arg_values: []*ir.Value) !void {
    var int_i: usize = 0;
    var float_i: usize = 0;
    for (arg_values) |arg| {
        switch (arg.ty.kind) {
            .float => {
                if (arg.ty.bits != 32 and arg.ty.bits != 64) return error.Unsupported;
                if (float_i >= conv.fp_args.len) return error.Unsupported;
                const xmm = conv.fp_args[float_i];
                float_i += 1;
                if (preservedHasXmm(ctx.preserved, xmm)) return error.Unsupported;
            },
            .int, .ptr, .ref => {
                if (int_i >= conv.args.len) return error.Unsupported;
                const reg = conv.args[int_i];
                int_i += 1;
                if (preservedHasGpr(ctx.preserved, reg)) return error.Unsupported;
            },
            else => return error.Unsupported,
        }
    }
}

fn storeCustomResult(ctx: anytype, v: *ir.Value, conv: abi.Convention) !void {
    if (v.ty.isVoid()) return;
    const loc = try conv.returnLocation(v.ty);
    switch (loc) {
        .void => {},
        .gpr => |reg| {
            if (reg != .rax) try encode.encode_MOV64rr(ctx.enc, .rax, reg);
            if (v.ty.kind == .int) try ctx.canonicalizeRax(v.ty.bits);
            try ctx.storeRax(v);
        },
        .xmm => |xmm| try ctx.storeXmmTo(v, xmm),
    }
}

pub fn functionReturnLocation(ctx: anytype) !abi.ReturnLoc {
    switch (ctx.func.cc) {
        .c => {
            if (ctx.func.ret_type.isVoid()) return .void;
            return switch (ctx.func.ret_type.kind) {
                .float => .{ .xmm = 0 },
                .int, .ptr, .ref => .{ .gpr = .rax },
                else => error.Unsupported,
            };
        },
        .custom => {
            const conv = ctx.custom orelse return error.Unsupported;
            return conv.returnLocation(ctx.func.ret_type);
        },
        else => return error.Unsupported,
    }
}

pub fn returnLocEql(a: abi.ReturnLoc, b: abi.ReturnLoc) bool {
    return switch (a) {
        .void => switch (b) {
            .void => true,
            else => false,
        },
        .gpr => |ar| switch (b) {
            .gpr => |br| ar == br,
            else => false,
        },
        .xmm => |ax| switch (b) {
            .xmm => |bx| ax == bx,
            else => false,
        },
    };
}

pub fn cReturnLocation(ty: *const ir.Type) !abi.ReturnLoc {
    if (ty.kind == .void) return .void;
    return switch (ty.kind) {
        .float => if (ty.bits == 32 or ty.bits == 64) .{ .xmm = 0 } else error.Unsupported,
        .int, .ptr, .ref => .{ .gpr = .rax },
        else => error.Unsupported,
    };
}

pub fn validateTailReturn(ctx: anytype, callee_loc: abi.ReturnLoc) !void {
    const func_loc = try functionReturnLocation(ctx);
    if (!returnLocEql(func_loc, callee_loc)) return error.Unsupported;
}

fn lowerCustomTailCall(
    ctx: anytype,
    v: *ir.Value,
    info: ir.CallInfo,
    conv: abi.Convention,
) !void {
    const call_loc = try conv.returnLocation(v.ty);
    try validateTailReturn(ctx, call_loc);

    const arg_values: []*ir.Value = if (info.callee == .indirect) v.operands[1..] else v.operands;
    try validateTailArgsPreserved(ctx, conv, arg_values);
    try ctx.restorePreserved();
    try loadCustomArgs(ctx, conv, arg_values);

    switch (info.callee) {
        .function => |callee| {
            try leaveFrame(ctx);
            try emitJumpSymbol(ctx, callee.name);
        },
        .symbol => |name| {
            if (name.len == 0) return error.Unsupported;
            try leaveFrame(ctx);
            try emitJumpSymbol(ctx, name);
        },
        .indirect => {
            const callee = v.operands[0];
            const target = try selectIndirectReg(ctx, conv, true);
            try ctx.loadValueToReg(callee, target);
            try leaveFrame(ctx);
            try encode.encode_JMP64r(ctx.enc, target);
        },
    }
}

pub fn lowerCustomCall(
    ctx: anytype,
    v: *ir.Value,
    info: ir.CallInfo,
    conv: abi.Convention,
) !void {
    if (info.tail) return lowerCustomTailCall(ctx, v, info, conv);

    const arg_values: []*ir.Value = if (info.callee == .indirect) v.operands[1..] else v.operands;
    try loadCustomArgs(ctx, conv, arg_values);

    switch (info.callee) {
        .function => |callee| try emitCallSymbol(ctx, callee.name),
        .symbol => |name| {
            if (name.len == 0) return error.Unsupported;
            try emitCallSymbol(ctx, name);
        },
        .indirect => {
            const callee = v.operands[0];
            const target = try selectIndirectReg(ctx, conv, false);
            try ctx.loadValueToReg(callee, target);
            try encode.encode_CALL64r(ctx.enc, target);
        },
    }
    try storeCustomResult(ctx, v, conv);
}
