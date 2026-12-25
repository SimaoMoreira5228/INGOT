const std = @import("std");
const ir = @import("../../ir/mod.zig");
const verifier = @import("../../ir/verifier.zig");

const Error = error{Unsupported} || std.mem.Allocator.Error;

// NOTE: `fast` has no register assignment of its own yet, so it shares the platform ABI with `cold`.
fn usesPlatformAbi(cc: ir.CallingConvention) bool {
    return cc == .fast or cc == .cold;
}

const Registers = struct {
    arguments: []const []const u8,
    float_arguments: []const []const u8,
    returns: []const []const u8,
    float_returns: []const []const u8,
    preserved: []const []const u8,
};

fn registersOf(arch: ir.TargetArch) Registers {
    return switch (arch) {
        .x86_64 => .{
            .arguments = &.{ "rdi", "rsi", "rdx", "rcx", "r8", "r9" },
            .float_arguments = &.{ "xmm0", "xmm1", "xmm2", "xmm3", "xmm4", "xmm5", "xmm6", "xmm7" },
            .returns = &.{ "rax", "rdx" },
            .float_returns = &.{ "xmm0", "xmm1" },
            .preserved = &.{ "rbx", "r12", "r13", "r14", "r15", "rcx", "rsi", "rdi", "r8", "r9", "r10" },
        },
        .aarch64 => .{
            .arguments = &.{ "x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7" },
            .float_arguments = &.{ "d0", "d1", "d2", "d3", "d4", "d5", "d6", "d7" },
            .returns = &.{ "x0", "x1" },
            .float_returns = &.{ "d0", "d1" },
            .preserved = &.{
                "x9",  "x10", "x11", "x12", "x13", "x14", "x15", "x19", "x20", "x21", "x22", "x23", "x24",
                "x25", "x26", "x27", "x28", "d8",  "d9",  "d10", "d11", "d12", "d13", "d14", "d15",
            },
        },
        .riscv64 => .{
            .arguments = &.{ "a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7" },
            .float_arguments = &.{ "fa0", "fa1", "fa2", "fa3", "fa4", "fa5", "fa6", "fa7" },
            .returns = &.{ "a0", "a1" },
            .float_returns = &.{ "fa0", "fa1" },
            .preserved = &.{
                "s1",  "s2",   "s3",   "s4",  "s5",  "s6",  "s7",  "s8",  "s9",  "s10", "s11", "t3",
                "t4",  "t5",   "t6",   "fs0", "fs1", "fs2", "fs3", "fs4", "fs5", "fs6", "fs7", "fs8",
                "fs9", "fs10", "fs11",
            },
        },
    };
}

// NOTE: a two value result takes a second register, which the convention then cannot preserve.
fn conventionName(cc: ir.CallingConvention, result: *const ir.Type) []const u8 {
    const pair = result.isTuple();
    if (cc == .preserve_most) return if (pair) "__ingot_preserve_most_pair" else "__ingot_preserve_most";
    return if (pair) "__ingot_preserve_none_pair" else "__ingot_preserve_none";
}

fn define(module: *ir.Module, arch: ir.TargetArch, cc: ir.CallingConvention, result: *const ir.Type) Error!ir.CallingConvention {
    const name = conventionName(cc, result);
    if (module.findCallConv(name, arch) != null) return .{ .custom = name };

    const registers = registersOf(arch);
    const returned: usize = if (result.isTuple()) 2 else 1;
    var preserved: std.ArrayList([]const u8) = .empty;
    if (cc == .preserve_most) {
        try preserved.appendSlice(module.ctx.alloc, registers.preserved);
        // NOTE: on x86-64 an unused second return register is preserved too.
        if (arch == .x86_64) try preserved.appendSlice(module.ctx.alloc, registers.returns[returned..]);
    }

    _ = module.addCallConv(.{
        .name = name,
        .target = arch,
        .args = registers.arguments,
        .fp_args = registers.float_arguments,
        .returns = try std.mem.concat(module.ctx.alloc, []const u8, &.{
            registers.returns[0..returned],
            registers.float_returns[0..returned],
        }),
        .preserved = preserved.items,
        .red_zone = false,
    }) catch return error.Unsupported;
    return .{ .custom = name };
}

fn isPreserving(cc: ir.CallingConvention) bool {
    return cc == .preserve_most or cc == .preserve_none;
}

pub fn lowerBuiltinConventions(module: *ir.Module, target: ?ir.TargetArch) Error!bool {
    var changed = false;

    for (module.functions.items) |func| {
        if (usesPlatformAbi(func.cc)) {
            func.cc = .c;
            changed = true;
        }
    }

    for (module.functions.items) |func| {
        for (func.values.items) |value| {
            if (value.block == null or value.extra != .call) continue;

            var info = value.extra.call;
            if (isPreserving(info.cc)) {
                // NOTE: a tail call restores preserved registers last, which would overwrite arguments.
                if (info.tail and (info.cc != .preserve_none or func.cc != .preserve_none)) return error.Unsupported;
                // NOTE: the caller would count on registers that the callee never saves.
                if (info.callee == .function and !info.callee.function.cc.eql(info.cc)) return error.Unsupported;
                const arch = target orelse return error.Unsupported;
                info.cc = try define(module, arch, info.cc, value.ty);
                value.extra = .{ .call = info };
                changed = true;
                continue;
            }
            if (!usesPlatformAbi(info.cc)) continue;

            info.cc = .c;
            value.extra = .{ .call = info };
            changed = true;

            if (info.tail) {
                verifier.verifyCTailSignature(func, value, info) catch return error.Unsupported;
            }
        }
    }

    for (module.functions.items) |func| {
        if (!isPreserving(func.cc)) continue;
        if (func.variadic) return error.Unsupported;
        const arch = target orelse return error.Unsupported;
        func.cc = try define(module, arch, func.cc, func.ret_type);
        changed = true;
    }

    return changed;
}
