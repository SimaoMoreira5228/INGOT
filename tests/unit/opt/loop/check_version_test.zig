const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");
const optimize = @import("../../../../src/opt/mod.zig");
const check_version = @import("../../../../src/opt/loop/check_version.zig");
const checks = @import("../../../../src/opt/passes/checks.zig");

const alloc = std.testing.allocator;

fn parseModule(ctx: *ir.Context, input: []const u8) !*ir.Module {
    const module = try text.parseModule(alloc, ctx, input);
    try verifier.verifyModule(alloc, module);
    return module;
}

fn optimizeChecked(module: *ir.Module, level: u8) !void {
    try verifier.verifyModule(alloc, module);
    try optimize.optimizeModule(alloc, module, level);
    try verifier.verifyModule(alloc, module);
}

fn evalInt(ctx: *ir.Context, module: *ir.Module, name: []const u8, args: []const i64) !interp.Result {
    const func = module.findFunction(name) orelse return error.MissingFunction;
    const i64_ty = try ctx.typeInt(64);
    var inputs: [8]interp.Result = undefined;
    if (args.len > inputs.len) return error.TooManyArguments;
    for (args, 0..) |arg, index| {
        inputs[index] = .{ .ty = i64_ty, .bits = @as(u128, @as(u64, @bitCast(arg))) };
    }
    return interp.evalFunction(alloc, func, inputs[0..args.len]);
}

fn expectSameCalls(
    orig_ctx: *ir.Context,
    orig: *ir.Module,
    opt_ctx: *ir.Context,
    opt: *ir.Module,
    name: []const u8,
    arg_sets: []const []const i64,
) !void {
    for (arg_sets) |args| {
        const before = try evalInt(orig_ctx, orig, name, args);
        defer before.deinit(alloc);
        const after = try evalInt(opt_ctx, opt, name, args);
        defer after.deinit(alloc);
        try std.testing.expectEqual(before.poison, after.poison);
        try std.testing.expectEqual(before.bits, after.bits);
    }
}

fn countBlocksWithPrefix(func: *ir.Function, prefix: []const u8) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        const name = block.name orelse continue;
        if (std.mem.startsWith(u8, name, prefix)) count += 1;
    }
    return count;
}

fn countCheckBounds(func: *ir.Function) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op == .check_bounds) count += 1;
        }
    }
    return count;
}

fn evalJit2(module: *ir.Module, name: []const u8, args: []const i64) !i64 {
    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = 2 });
    const raw = jit.lookup(name) orelse return error.MissingFunction;
    const Fn2 = *const fn (i64, i64) callconv(.c) i64;
    if (args.len != 2) return error.InvalidArguments;
    const compiled: Fn2 = @ptrCast(@alignCast(raw));
    return compiled(args[0], args[1]);
}

const source =
    \\func @checked_sum(%n: i64, %len: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  check.bounds %i, %len, trap 7
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\
    \\func @checked_unsigned(%n: i64, %len: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.ult.i64 %i, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  check.bounds %i, %len, trap 8
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\
    \\func @checked_two(%n: i64, %len1: i64, %len2: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  check.bounds %i, %len1, trap 9
    \\  check.bounds %i, %len2, trap 10
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\
    \\func @checked_offset(%n: i64, %len: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %idx = add.i64 %i, %one
    \\  check.bounds %idx, %len, trap 11
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\
    \\func @checked_nonstrict(%n: i64, %len: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.sle.i64 %i, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  check.bounds %i, %len, trap 12
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
;

test "versions counted loops with hoisted full-range bounds guards" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, source);
    const opt = try parseModule(&opt_ctx, source);
    try optimizeChecked(opt, 2);

    const sum_func = opt.findFunction("checked_sum").?;
    try std.testing.expectEqual(@as(usize, 1), countBlocksWithPrefix(sum_func, check_version.guard_prefix));
    try std.testing.expectEqual(@as(usize, 1), countBlocksWithPrefix(sum_func, check_version.fast_prefix));
    try std.testing.expectEqual(@as(usize, 1), countCheckBounds(sum_func));

    const unsigned_func = opt.findFunction("checked_unsigned").?;
    try std.testing.expectEqual(@as(usize, 1), countBlocksWithPrefix(unsigned_func, check_version.guard_prefix));
    try std.testing.expectEqual(@as(usize, 1), countBlocksWithPrefix(unsigned_func, check_version.fast_prefix));
    try std.testing.expectEqual(@as(usize, 1), countCheckBounds(unsigned_func));

    const two_func = opt.findFunction("checked_two").?;
    try std.testing.expectEqual(@as(usize, 1), countBlocksWithPrefix(two_func, check_version.guard_prefix));
    try std.testing.expectEqual(@as(usize, 1), countBlocksWithPrefix(two_func, check_version.fast_prefix));
    try std.testing.expectEqual(@as(usize, 2), countCheckBounds(two_func));

    const offset_func = opt.findFunction("checked_offset").?;
    try std.testing.expectEqual(@as(usize, 1), countBlocksWithPrefix(offset_func, check_version.guard_prefix));
    try std.testing.expectEqual(@as(usize, 1), countBlocksWithPrefix(offset_func, check_version.fast_prefix));
    const nonstrict_func = opt.findFunction("checked_nonstrict").?;
    try std.testing.expectEqual(@as(usize, 1), countBlocksWithPrefix(nonstrict_func, check_version.guard_prefix));

    const offset_args = [_][]const i64{ &.{ 0, 0 }, &.{ 4, 5 }, &.{ 4, 9 }, &.{ -1, 0 } };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "checked_offset", &offset_args);
    try std.testing.expectError(error.Trapped, evalInt(&opt_ctx, opt, "checked_offset", &.{ 4, 4 }));

    const nonstrict_args = [_][]const i64{ &.{ 4, 5 }, &.{ 4, 9 }, &.{ -1, 0 } };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "checked_nonstrict", &nonstrict_args);
    try std.testing.expectError(error.Trapped, evalInt(&opt_ctx, opt, "checked_nonstrict", &.{ 4, 4 }));

    const sum_args = [_][]const i64{
        &.{ 0, 0 },
        &.{ 0, 5 },
        &.{ 4, 4 },
        &.{ 4, 8 },
        &.{ 4, -1 },
        &.{ -1, 0 },
        &.{ 5, 10 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "checked_sum", &sum_args);
    const unsigned_args = [_][]const i64{
        &.{ 0, 0 },
        &.{ 0, 5 },
        &.{ 4, 4 },
        &.{ 4, 8 },
        &.{ 5, 10 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "checked_unsigned", &unsigned_args);

    const trap_sum = [_][]const i64{ &.{ 4, 2 }, &.{ 2, 1 }, &.{ 1, 0 } };
    for (trap_sum) |args| {
        try std.testing.expectError(error.Trapped, evalInt(&orig_ctx, orig, "checked_sum", args));
        try std.testing.expectError(error.Trapped, evalInt(&opt_ctx, opt, "checked_sum", args));
        try std.testing.expectError(error.Trapped, evalInt(&orig_ctx, orig, "checked_unsigned", args));
        try std.testing.expectError(error.Trapped, evalInt(&opt_ctx, opt, "checked_unsigned", args));
    }

    const two_args = [_][]const i64{
        &.{ 4, 4, 4 },
        &.{ 4, 5, 8 },
        &.{ 0, 0, 0 },
        &.{ 3, -1, 4 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "checked_two", &two_args);
    const trap_two = [_][]const i64{ &.{ 4, 4, 2 }, &.{ 3, 1, 3 } };
    for (trap_two) |args| {
        try std.testing.expectError(error.Trapped, evalInt(&orig_ctx, orig, "checked_two", args));
        try std.testing.expectError(error.Trapped, evalInt(&opt_ctx, opt, "checked_two", args));
    }

    const offset_safe = [_][]const i64{ &.{ 4, 5 }, &.{ 0, 0 }, &.{ 2, 3 } };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "checked_offset", &offset_safe);
    const trap_offset = [_][]const i64{ &.{ 4, 4 }, &.{ 2, 2 } };
    for (trap_offset) |args| {
        try std.testing.expectError(error.Trapped, evalInt(&orig_ctx, orig, "checked_offset", args));
        try std.testing.expectError(error.Trapped, evalInt(&opt_ctx, opt, "checked_offset", args));
    }

    const nonstrict_safe = [_][]const i64{ &.{ 2, 4 }, &.{ 4, 16 }, &.{ -1, 0 } };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "checked_nonstrict", &nonstrict_safe);
    const trap_nonstrict = [_][]const i64{ &.{ 2, 2 }, &.{ 0, 0 } };
    for (trap_nonstrict) |args| {
        try std.testing.expectError(error.Trapped, evalInt(&orig_ctx, orig, "checked_nonstrict", args));
        try std.testing.expectError(error.Trapped, evalInt(&opt_ctx, opt, "checked_nonstrict", args));
    }

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    try std.testing.expect(!try check_version.versionLoops(arena.allocator(), sum_func));
}

test "bounds check versioning pass is verifiable and idempotent" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, source);
    const opt = try parseModule(&opt_ctx, source);
    const func = opt.findFunction("checked_sum").?;

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const temp = arena.allocator();
    _ = try checks.eliminateChecks(temp, func);
    try std.testing.expect(try check_version.versionLoops(temp, func));
    try verifier.verifyModule(alloc, opt);
    try std.testing.expectEqual(@as(usize, 1), countBlocksWithPrefix(func, check_version.guard_prefix));
    try std.testing.expect(!try check_version.versionLoops(temp, func));
    try verifier.verifyModule(alloc, opt);

    const arg_sets = [_][]const i64{ &.{ 0, 0 }, &.{ 4, 4 }, &.{ 4, 8 }, &.{ 5, -1 } };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "checked_sum", &arg_sets);
}

const jit_source =
    \\func @checked_sum(%n: i64, %len: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  check.bounds %i, %len, trap 7
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
;

test "bounds check versioning is gated to O2 and jit matches interpreter" {
    var o1_ctx = try ir.Context.init(alloc);
    defer o1_ctx.deinit();
    const o1 = try parseModule(&o1_ctx, jit_source);
    try optimizeChecked(o1, 1);
    const o1_func = o1.findFunction("checked_sum").?;
    try std.testing.expectEqual(@as(usize, 0), countBlocksWithPrefix(o1_func, check_version.guard_prefix));
    try std.testing.expectEqual(@as(usize, 1), countCheckBounds(o1_func));

    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    var jit_ctx = try ir.Context.init(alloc);
    defer jit_ctx.deinit();
    const opt = try parseModule(&opt_ctx, jit_source);
    const jit_module = try parseModule(&jit_ctx, jit_source);
    try optimizeChecked(opt, 2);
    try optimizeChecked(jit_module, 2);

    const arg_sets = [_][]const i64{
        &.{ 0, 0 },
        &.{ 1, 1 },
        &.{ 4, 4 },
        &.{ 6, 16 },
        &.{ 4, -1 },
        &.{ -2, 0 },
    };
    for (arg_sets) |args| {
        const expected = try evalInt(&opt_ctx, opt, "checked_sum", args);
        defer expected.deinit(alloc);
        const got = try evalJit2(jit_module, "checked_sum", args);
        try std.testing.expectEqual(@as(i64, @bitCast(@as(u64, @truncate(expected.bits)))), got);
    }
}

test "offset indices and inclusive bounds are versioned too" {
    const program =
        \\func @offset(%n: i64, %len: i64) -> i64 {
        \\entry:
        \\  %z = const.i64 0
        \\  br head(%z)
        \\head(%i: i64):
        \\  %c = icmp.sle.i64 %i, %n
        \\  brif %c, body, out(%i)
        \\body:
        \\  %k = const.i64 3
        \\  %j = add.i64 %i, %k
        \\  check.bounds %j, %len, trap 1
        \\  %one = const.i64 1
        \\  %next = add.i64 %i, %one
        \\  br head(%next)
        \\out(%r: i64):
        \\  ret %r
        \\}
    ;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, program);
    const func = module.findFunction("offset").?;
    try std.testing.expect(try check_version.versionLoops(alloc, func));
    try verifier.verifyModule(alloc, module);
    try std.testing.expectEqual(@as(usize, 1), countBlocksWithPrefix(func, check_version.fast_prefix));

    // NOTE: the last length that fits takes the unchecked copy, and one less still traps.
    const fits = try evalInt(&ctx, module, "offset", &.{ 10, 14 });
    defer fits.deinit(alloc);
    try std.testing.expectEqual(@as(u128, 11), fits.bits);
    try std.testing.expectError(error.Trapped, evalInt(&ctx, module, "offset", &.{ 10, 13 }));
}

test "a loop whose values are used after it is closed and versioned" {
    const program =
        \\func @after(%n: i64, %len: i64) -> i64 {
        \\entry:
        \\  %z = const.i64 0
        \\  %one = const.i64 1
        \\  br head(%z, %z)
        \\head(%i: i64, %acc: i64):
        \\  %c = icmp.slt.i64 %i, %n
        \\  brif %c, body, out
        \\body:
        \\  check.bounds %i, %len, trap 1
        \\  %sum = add.i64 %acc, %i
        \\  %next = add.i64 %i, %one
        \\  br head(%next, %sum)
        \\out:
        \\  %r = mul.i64 %acc, %i
        \\  br last
        \\last:
        \\  %s = add.i64 %r, %acc
        \\  ret %s
        \\}
    ;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, program);
    const func = module.findFunction("after").?;
    try std.testing.expect(try check_version.versionLoops(alloc, func));
    try verifier.verifyModule(alloc, module);
    try std.testing.expectEqual(@as(usize, 1), countBlocksWithPrefix(func, check_version.fast_prefix));

    const result = try evalInt(&ctx, module, "after", &.{ 5, 5 });
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(u128, 60), result.bits);
    try std.testing.expectError(error.Trapped, evalInt(&ctx, module, "after", &.{ 5, 4 }));
}
