const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const interp = @import("../../../src/interp/mod.zig");
const jit_mod = @import("../../../src/jit/mod.zig");

const alloc = std.testing.allocator;

fn parseModule(ctx: *ir.Context, source: []const u8) !*ir.Module {
    return text.parseModule(alloc, ctx, source);
}

fn evalInt(
    ctx: *ir.Context,
    module: *ir.Module,
    name: []const u8,
    arg: i64,
) !interp.Result {
    const func = module.findFunction(name) orelse return error.MissingFunction;
    const i64_ty = try ctx.typeInt(64);
    const input = [_]interp.Result{.{
        .ty = i64_ty,
        .bits = @as(u128, @as(u64, @bitCast(arg))),
    }};
    return interp.evalFunction(alloc, func, &input);
}

fn countOp(func: *ir.Function, op: ir.Op) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |v| : (cur = v.next) {
            if (v.op == op) count += 1;
        }
    }
    return count;
}

fn lookup(comptime Fn: type, jit: *jit_mod.Jit, name: []const u8) !Fn {
    const raw = jit.lookup(name) orelse return error.MissingFunction;
    return @ptrCast(@alignCast(raw));
}

const jit_source =
    \\func @sum(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.sgt.i64 %n, %z
    \\  brif %c, head(%n, %z), done(%z)
    \\head(%i: i64, %acc: i64):
    \\  %acc2 = add.i64 %acc, %i
    \\  %one = const.i64 1
    \\  %i2 = sub.i64 %i, %one
    \\  %more = icmp.sgt.i64 %i2, %z
    \\  brif %more, head(%i2, %acc2), done(%acc2)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\
    \\func @calc(%x: i64) -> i64 {
    \\entry:
    \\  %dead = mul.i64 %x, 99
    \\  %a = add.i64 %x, 7
    \\  %b = mul.i64 %a, 3
    \\  %c = const.i64 10
    \\  %cond = icmp.sgt.i64 %b, %c
    \\  brif %cond, big(%b), small(%a)
    \\big(%v: i64):
    \\  %r1 = sub.i64 %v, 5
    \\  ret %r1
    \\small(%v2: i64):
    \\  %r2 = add.i64 %v2, 100
    \\  ret %r2
    \\}
    \\
    \\func @memload(%x: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i64, align 8
    \\  store.i64 %slot, %x, align 8
    \\  %v = load.i64 %slot, align 8
    \\  %r = add.i64 %v, 5
    \\  ret %r
    \\}
;

test "jit compiles optimized modules with matching results" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var jit_ctx = try ir.Context.init(alloc);
    defer jit_ctx.deinit();

    const orig = try parseModule(&orig_ctx, jit_source);
    const jit_module = try parseModule(&jit_ctx, jit_source);

    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(jit_module, .{ .opt_level = 1 });
    try verifier.verifyModule(alloc, jit_module);

    try std.testing.expectEqual(@as(usize, 3), jit_module.findFunction("sum").?.blocks.items.len);
    try std.testing.expectEqual(@as(usize, 1), countOp(jit_module.findFunction("calc").?, .mul));

    const Unary = *const fn (i64) callconv(.c) i64;
    const sum_fn = try lookup(Unary, &jit, "sum");
    const calc_fn = try lookup(Unary, &jit, "calc");
    const memload_fn = try lookup(Unary, &jit, "memload");

    const sum_args = [_]i64{ 0, 1, 5, 10 };
    for (sum_args) |arg| {
        const interpreted = try evalInt(&orig_ctx, orig, "sum", arg);
        defer interpreted.deinit(alloc);
        const expected: i64 = @bitCast(@as(u64, @truncate(interpreted.bits)));
        try std.testing.expectEqual(expected, sum_fn(arg));
    }

    const calc_args = [_]i64{ -10, -1, 0, 4, 20 };
    for (calc_args) |arg| {
        const interpreted = try evalInt(&orig_ctx, orig, "calc", arg);
        defer interpreted.deinit(alloc);
        const expected: i64 = @bitCast(@as(u64, @truncate(interpreted.bits)));
        try std.testing.expectEqual(expected, calc_fn(arg));
    }

    const mem_args = [_]i64{ -3, 0, 42 };
    for (mem_args) |arg| {
        const interpreted = try evalInt(&orig_ctx, orig, "memload", arg);
        defer interpreted.deinit(alloc);
        const expected: i64 = @bitCast(@as(u64, @truncate(interpreted.bits)));
        try std.testing.expectEqual(expected, memload_fn(arg));
    }
}
