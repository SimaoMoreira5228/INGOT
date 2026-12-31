const std = @import("std");
const builtin = @import("builtin");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");
const interp = @import("../../../../src/interp/mod.zig");

const gpa = std.testing.allocator;

// NOTE: the flag branches, selects, is stored as a value, or follows arithmetic with a constant.
const shapes =
    \\func @{[op]s}{[sign]s}{[bits]d}_branch(%a: i{[bits]d}, %b: i{[bits]d}, %c: i{[bits]d}) -> i{[bits]d} {{
    \\entry:
    \\  %r, %o = {[op]s}.ovf.{[sign]s}.i{[bits]d} %a, %b
    \\  brif %o, yes, no
    \\yes:
    \\  %m = xor.i{[bits]d} %r, %c
    \\  ret %m
    \\no:
    \\  ret %r
    \\}}
    \\func @{[op]s}{[sign]s}{[bits]d}_select(%a: i{[bits]d}, %b: i{[bits]d}, %c: i{[bits]d}) -> i{[bits]d} {{
    \\entry:
    \\  %r, %o = {[op]s}.ovf.{[sign]s}.i{[bits]d} %a, %b
    \\  %s = select %o, %c, %r
    \\  ret %s
    \\}}
    \\func @{[op]s}{[sign]s}{[bits]d}_value(%a: i{[bits]d}, %b: i{[bits]d}, %c: i{[bits]d}) -> i{[bits]d} {{
    \\entry:
    \\  %r, %o = {[op]s}.ovf.{[sign]s}.i{[bits]d} %a, %b
    \\  %s = select %o, %c, %a
    \\  %t = select %o, %r, %b
    \\  %u = add.i{[bits]d} %s, %t
    \\  ret %u
    \\}}
    \\func @{[op]s}{[sign]s}{[bits]d}_constant(%a: i{[bits]d}, %b: i{[bits]d}, %c: i{[bits]d}) -> i{[bits]d} {{
    \\entry:
    \\  %k = const.i{[bits]d} 3
    \\  %r, %o = {[op]s}.ovf.{[sign]s}.i{[bits]d} %a, %k
    \\  %p, %q = {[op]s}.ovf.{[sign]s}.i{[bits]d} %k, %r
    \\  %s = select %o, %b, %p
    \\  %t = select %q, %c, %s
    \\  ret %t
    \\}}
    \\
;

const boundaries = [_]i64{
    0,
    1,
    2,
    3,
    -1,
    -2,
    std.math.maxInt(i32),
    std.math.minInt(i32),
    0xffff_ffff,
    0x1_0000_0000,
    0xffff,
    46341,
    3037000500,
    std.math.maxInt(i64),
    std.math.minInt(i64),
};

fn appendShapes(source: *std.ArrayList(u8), comptime bits: u16) !void {
    for ([_][]const u8{ "add", "sub", "mul" }) |op| {
        for ([_][]const u8{ "s", "u" }) |sign| {
            try source.print(gpa, shapes, .{ .op = op, .sign = sign, .bits = bits });
        }
    }
}

fn expectMatchesInterp(comptime T: type, jit: *jit_mod.Jit, func: *ir.Function) !void {
    const Fn = *const fn (T, T, T) callconv(.c) T;
    const raw = jit.lookup(func.name) orelse return error.TestUnexpectedResult;
    const compiled: Fn = @ptrCast(@alignCast(raw));
    const ty = func.ret_type;

    for (boundaries) |first| {
        for (boundaries) |second| {
            const args = [_]T{ @truncate(first), @truncate(second), 41 };
            const expected = try interp.evalFunction(gpa, func, &.{
                .fromInt(ty, args[0]),
                .fromInt(ty, args[1]),
                .fromInt(ty, args[2]),
            });
            const got = compiled(args[0], args[1], args[2]);
            std.testing.expectEqual(@as(T, @truncate(@as(i128, @bitCast(expected.bits)))), got) catch |err| {
                std.debug.print("{s}({d}, {d})\n", .{ func.name, args[0], args[1] });
                return err;
            };
        }
    }
}

test "checked arithmetic read from the flags agrees with the interpreter" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag != .linux) return error.SkipZigTest;

    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);
    try appendShapes(&source, 32);
    try appendShapes(&source, 64);

    for ([_]u8{ 0, 2 }) |opt_level| {
        var ctx = try ir.Context.init(gpa);
        defer ctx.deinit();
        const module = try text.parseModule(gpa, &ctx, source.items);
        var reference_ctx = try ir.Context.init(gpa);
        defer reference_ctx.deinit();
        const reference = try text.parseModule(gpa, &reference_ctx, source.items);

        var jit = jit_mod.Jit.init(gpa);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = opt_level });

        for (reference.functions.items) |func| {
            if (func.ret_type.bits == 32) {
                try expectMatchesInterp(i32, &jit, func);
            } else {
                try expectMatchesInterp(i64, &jit, func);
            }
        }
    }
}
