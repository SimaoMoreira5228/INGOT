const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const encode = @import("aarch64_gen");
const abi = @import("abi.zig");

const Reg = encode.Reg;
const FReg = encode.FReg;
const R = encode.Regs;

pub fn emitCallSymbol(ctx: anytype, symbol: []const u8) !void {
    const offset = ctx.enc.len();
    try encode.encode_BL(ctx.enc, 0);
    if (offset > std.math.maxInt(u32)) return error.OutputTooLarge;
    try ctx.relocs.append(ctx.gpa, .{
        .offset = @intCast(offset),
        .symbol = symbol,
        .kind = .call26,
        .addend = 0,
    });
}

pub fn emitJumpSymbol(ctx: anytype, symbol: []const u8) !void {
    const offset = ctx.enc.len();
    try encode.encode_B(ctx.enc, 0);
    if (offset > std.math.maxInt(u32)) return error.OutputTooLarge;
    try ctx.relocs.append(ctx.gpa, .{
        .offset = @intCast(offset),
        .symbol = symbol,
        .kind = .jump26,
        .addend = 0,
    });
}

pub fn leaveFrame(ctx: anytype) !void {
    try encode.encode_ADD64ri(ctx.enc, R.sp, R.x29, 0);
    try encode.encode_LDP64post(ctx.enc, R.x29, R.x30, R.sp, 16);
    if (ctx.hardening.pac) {
        try encode.encode_AUTIASP(ctx.enc);
    }
}

fn usesArgGpr(arg_regs: []const Reg, reg: Reg) bool {
    for (arg_regs) |candidate| {
        if (candidate == reg) return true;
    }
    return false;
}

pub fn selectIndirectReg(
    arg_regs: []const Reg,
    preserved: []const abi.Preserved,
    tail: bool,
) !Reg {
    const candidates = [_]Reg{
        R.x16, R.x17, R.x12, R.x13, R.x14, R.x15, R.x8,  R.x9,
        R.x10, R.x11, R.x0,  R.x1,  R.x2,  R.x3,  R.x4,  R.x5,
        R.x6,  R.x7,  R.x18, R.x19, R.x20, R.x21, R.x22, R.x23,
        R.x24, R.x25, R.x26, R.x27, R.x28,
    };
    for (candidates) |candidate| {
        if (usesArgGpr(arg_regs, candidate)) continue;
        if (tail and abi.preservedHasGpr(preserved, candidate)) continue;
        // NOTE: a `bti c` landing pad only accepts an indirect branch through x16 or x17.
        if (tail and candidate != R.x16 and candidate != R.x17) continue;
        return candidate;
    }
    return error.Unsupported;
}

pub fn loadArgs(
    ctx: anytype,
    gpr_regs: []const Reg,
    fpr_regs: []const FReg,
    arg_values: []const *ir.Value,
) !void {
    _ = try abi.countCallArgsInto(gpr_regs, fpr_regs, arg_values);

    var int_i: usize = 0;
    var float_i: usize = 0;
    for (arg_values) |arg| {
        switch (arg.ty.kind) {
            .float => {
                const fpr = fpr_regs[float_i];
                float_i += 1;
                try ctx.loadFloatToRegScratch(arg, fpr, R.x30);
            },
            .int, .ptr, .ref => {
                const reg = gpr_regs[int_i];
                int_i += 1;
                try ctx.loadValueToRegScratch(arg, reg, R.x30);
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
            switch (v.ty.kind) {
                .int => {
                    try ctx.zeroExtendReg(reg, v.ty.bits);
                    try ctx.storeRegToScratch(v, reg, R.x30);
                },
                .ptr, .ref => try ctx.storeRegToScratch(v, reg, R.x30),
                else => return error.Unsupported,
            }
        },
        .fpr => |fpr| try ctx.storeFloatFromReg(v, fpr),
    }
}

pub fn storeCResult(ctx: anytype, v: *ir.Value) !void {
    if (v.ty.isVoid()) return;
    switch (v.ty.kind) {
        .float => try ctx.storeFloatFromReg(v, 0),
        .int => {
            try ctx.zeroExtendReg(R.x0, v.ty.bits);
            try ctx.storeRegToScratch(v, R.x0, R.x30);
        },
        .ptr, .ref => try ctx.storeRegToScratch(v, R.x0, R.x30),
        else => return error.Unsupported,
    }
}

pub fn cReturnLocation(ty: *const types.Type) !abi.ReturnLoc {
    if (ty.kind == .void) return .void;
    return switch (ty.kind) {
        .float => if (ty.bits == 32 or ty.bits == 64) .{ .fpr = 0 } else error.Unsupported,
        .int, .ptr, .ref => .{ .gpr = R.x0 },
        else => error.Unsupported,
    };
}

pub fn functionReturnLocation(ctx: anytype) !abi.ReturnLoc {
    switch (ctx.func.cc) {
        .c => return cReturnLocation(ctx.func.ret_type),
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
        .fpr => |af| switch (b) {
            .fpr => |bf| af == bf,
            else => false,
        },
    };
}

pub fn validateTailReturn(ctx: anytype, callee_loc: abi.ReturnLoc) !void {
    const func_loc = try functionReturnLocation(ctx);
    if (!returnLocEql(func_loc, callee_loc)) return error.Unsupported;
}

fn locationPreserved(preserved: []const abi.Preserved, loc: abi.ReturnLoc) bool {
    return switch (loc) {
        .void => false,
        .gpr => |reg| abi.preservedHasGpr(preserved, reg),
        .fpr => |fpr| abi.preservedHasFpr(preserved, fpr),
    };
}

fn validateTailArgsPreserved(
    preserved: []const abi.Preserved,
    gpr_regs: []const Reg,
    fpr_regs: []const FReg,
    arg_values: []const *ir.Value,
) !void {
    var int_i: usize = 0;
    var float_i: usize = 0;
    for (arg_values) |arg| {
        switch (arg.ty.kind) {
            .float => {
                const fpr = fpr_regs[float_i];
                float_i += 1;
                if (abi.preservedHasFpr(preserved, fpr)) return error.Unsupported;
            },
            .int, .ptr, .ref => {
                const reg = gpr_regs[int_i];
                int_i += 1;
                if (abi.preservedHasGpr(preserved, reg)) return error.Unsupported;
            },
            else => return error.Unsupported,
        }
    }
}

fn lowerTailCallGeneric(
    ctx: anytype,
    v: *ir.Value,
    info: ir.CallInfo,
    gpr_regs: []const Reg,
    fpr_regs: []const FReg,
    callee_loc: abi.ReturnLoc,
) !void {
    try validateTailReturn(ctx, callee_loc);
    if (locationPreserved(ctx.preserved, callee_loc)) return error.Unsupported;

    const arg_values: []*ir.Value = if (info.callee == .indirect) blk: {
        if (v.operands.len == 0) return error.Unsupported;
        break :blk v.operands[1..];
    } else v.operands;
    _ = try abi.countCallArgsInto(gpr_regs, fpr_regs, arg_values);
    try validateTailArgsPreserved(ctx.preserved, gpr_regs, fpr_regs, arg_values);

    var indirect_reg: Reg = 0;
    if (info.callee == .indirect) {
        indirect_reg = try selectIndirectReg(gpr_regs, ctx.preserved, true);
    }

    try ctx.restorePreserved();
    try loadArgs(ctx, gpr_regs, fpr_regs, arg_values);

    switch (info.callee) {
        .function => |callee| {
            if (callee.name.len == 0) return error.Unsupported;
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
            try ctx.loadValueToRegScratch(callee, indirect_reg, R.x30);
            try leaveFrame(ctx);
            try encode.encode_BR(ctx.enc, indirect_reg);
        },
    }
}

pub fn lowerCTailCall(ctx: anytype, v: *ir.Value, info: ir.CallInfo) !void {
    const callee_loc = try cReturnLocation(v.ty);
    try lowerTailCallGeneric(
        ctx,
        v,
        info,
        &abi.int_arg_regs,
        &abi.float_arg_regs,
        callee_loc,
    );
}

pub fn lowerCustomCall(
    ctx: anytype,
    v: *ir.Value,
    info: ir.CallInfo,
    conv: abi.Convention,
) !void {
    if (info.tail) {
        const callee_loc = try conv.returnLocation(v.ty);
        try lowerTailCallGeneric(
            ctx,
            v,
            info,
            conv.args,
            conv.fp_args,
            callee_loc,
        );
        return;
    }

    const arg_values: []*ir.Value = if (info.callee == .indirect) blk: {
        if (v.operands.len == 0) return error.Unsupported;
        break :blk v.operands[1..];
    } else v.operands;
    try loadArgs(ctx, conv.args, conv.fp_args, arg_values);

    switch (info.callee) {
        .function => |callee| {
            if (callee.name.len == 0) return error.Unsupported;
            try emitCallSymbol(ctx, callee.name);
        },
        .symbol => |name| {
            if (name.len == 0) return error.Unsupported;
            try emitCallSymbol(ctx, name);
        },
        .indirect => {
            const callee = v.operands[0];
            const target = try selectIndirectReg(conv.args, ctx.preserved, false);
            try ctx.loadValueToRegScratch(callee, target, R.x30);
            try encode.encode_BLR(ctx.enc, target);
        },
    }

    try storeCustomResult(ctx, v, conv);
}
