const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");
const loops_mod = @import("../../../../src/analysis/loops.zig");
const optimize = @import("../../../../src/opt/mod.zig");
const unroll = @import("../../../../src/opt/loop/unroll.zig");

const alloc = std.testing.allocator;

fn parseModule(ctx: *ir.Context, input: []const u8) !*ir.Module {
    return text.parseModule(alloc, ctx, input);
}

fn evalInt(
    ctx: *ir.Context,
    module: *ir.Module,
    name: []const u8,
    args: []const i64,
) !interp.Result {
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

fn runInt0(module: *ir.Module, name: []const u8) !interp.Result {
    const func = module.findFunction(name) orelse return error.MissingFunction;
    return interp.evalFunction(alloc, func, &.{});
}

const source =
    \\func @const_sum() -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %n = const.i64 4
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %one = const.i64 1
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @trip_zero() -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %n = const.i64 0
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %one = const.i64 1
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @trip_one() -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  %fixed = const.i64 5
    \\  %n = const.i64 1
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %fixed
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @count_down() -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %start = const.i64 5
    \\  br loop(%start, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.sgt.i64 %i, %z
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %one = const.i64 1
    \\  %next = sub.i64 %i, %one, nsw
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @negative_step() -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %start = const.i64 3
    \\  %negone = const.i64 -1
    \\  br loop(%start, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.sgt.i64 %i, %z
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %negone, nsw
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @runtime_bound(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %one = const.i64 1
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @runtime_start(%start: i64, %n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  br loop(%start, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %one = const.i64 1
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @store_loop() -> i64 {
    \\entry:
    \\  %buf = alloca.i64 32, align 8
    \\  %z = const.i64 0
    \\  %ten = const.i64 10
    \\  %twenty = const.i64 20
    \\  %thirty = const.i64 30
    \\  %p0 = ptradd %buf, %z
    \\  store.i64 %p0, %ten, align 8
    \\  %eight = const.i64 8
    \\  %p1 = ptradd %buf, %eight
    \\  store.i64 %p1, %twenty, align 8
    \\  %sixteen = const.i64 16
    \\  %p2 = ptradd %buf, %sixteen
    \\  store.i64 %p2, %thirty, align 8
    \\  %n = const.i64 3
    \\  br loop(%z)
    \\loop(%i: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done
    \\body:
    \\  %shift = shl.i64 %i, 3
    \\  %ptr = ptradd %buf, %shift
    \\  %old = load.i64 %ptr, align 8
    \\  %new = add.i64 %old, 1
    \\  store.i64 %ptr, %new, align 8
    \\  %one = const.i64 1
    \\  %next = add.i64 %i, %one
    \\  br loop(%next)
    \\done:
    \\  %old2 = load.i64 %p0, align 8
    \\  %old3 = load.i64 %p1, align 8
    \\  %old4 = load.i64 %p2, align 8
    \\  %s1 = add.i64 %old2, %old3
    \\  %s2 = add.i64 %s1, %old4
    \\  ret %s2
    \\}
    \\func @checked_loop() -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %n = const.i64 4
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  check.bounds %i, %n, trap 1
    \\  %sum = add.i64 %acc, %i
    \\  %one = const.i64 1
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @nested(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.sgt.i64 %n, %z
    \\  brif %c, outer(%z, %z), done(%z)
    \\outer(%i: i64, %acc: i64):
    \\  %oc = icmp.slt.i64 %i, %n
    \\  brif %oc, outer_body, done(%acc)
    \\outer_body:
    \\  br inner(%z, %acc)
    \\inner(%j: i64, %iacc: i64):
    \\  %ic = icmp.slt.i64 %j, %n
    \\  brif %ic, inner_body, outer_next(%iacc)
    \\inner_body:
    \\  %s = add.i64 %iacc, %j
    \\  %one = const.i64 1
    \\  %j2 = add.i64 %j, %one
    \\  br inner(%j2, %s)
    \\outer_next(%nacc: i64):
    \\  %oone = const.i64 1
    \\  %i2 = add.i64 %i, %oone
    \\  br outer(%i2, %nacc)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @self_loop() -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %n = const.i64 3
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  %acc2 = add.i64 %acc, %i
    \\  %one = const.i64 1
    \\  %next = add.i64 %i, %one
    \\  brif %cond, loop(%next, %acc2), done(%acc2)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @large_trip() -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %n = const.i64 20
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %one = const.i64 1
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @continue_false() -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %n = const.i64 3
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %done = icmp.sge.i64 %i, %n
    \\  brif %done, exit(%acc), body
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %one = const.i64 1
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\exit(%r: i64):
    \\  ret %r
    \\}
;

test "unroll removes constant-trip loop blocks" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, source);
    const opt = try parseModule(&opt_ctx, source);
    try verifier.verifyModule(alloc, opt);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    try std.testing.expect(try unroll.unrollLoops(temp, opt.findFunction("const_sum").?));
    try verifier.verifyModule(alloc, opt);
    const sum_func = opt.findFunction("const_sum").?;
    try std.testing.expectEqual(@as(?*ir.Block, null), sum_func.findBlock("loop"));
    try std.testing.expectEqual(@as(?*ir.Block, null), sum_func.findBlock("body"));
    var loops = try loops_mod.Loops.compute(temp, sum_func);
    defer loops.deinit();
    try std.testing.expectEqual(@as(usize, 0), loops.loops.len);
    try std.testing.expect(!try unroll.unrollLoops(temp, sum_func));

    for ([_][]const u8{ "trip_zero", "trip_one", "count_down", "negative_step", "store_loop", "self_loop", "continue_false" }) |name| {
        const func = opt.findFunction(name).?;
        try std.testing.expect(try unroll.unrollLoops(temp, func));
    }
    try verifier.verifyModule(alloc, opt);

    try std.testing.expectEqual(@as(?*ir.Block, null), opt.findFunction("trip_zero").?.findBlock("loop"));
    try std.testing.expectEqual(@as(?*ir.Block, null), opt.findFunction("trip_one").?.findBlock("loop"));
    try std.testing.expectEqual(@as(?*ir.Block, null), opt.findFunction("count_down").?.findBlock("loop"));
    try std.testing.expectEqual(@as(?*ir.Block, null), opt.findFunction("negative_step").?.findBlock("loop"));
    try std.testing.expectEqual(@as(?*ir.Block, null), opt.findFunction("store_loop").?.findBlock("loop"));
    try std.testing.expectEqual(@as(?*ir.Block, null), opt.findFunction("self_loop").?.findBlock("loop"));
    try std.testing.expectEqual(@as(?*ir.Block, null), opt.findFunction("continue_false").?.findBlock("loop"));

    const no_args = [_][]const i64{&.{}};
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "const_sum", &no_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "trip_zero", &no_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "trip_one", &no_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "count_down", &no_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "negative_step", &no_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "store_loop", &no_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "self_loop", &no_args);

    const expected_const_sum = try runInt0(opt, "const_sum");
    defer expected_const_sum.deinit(alloc);
    try std.testing.expectEqual(@as(u128, 6), expected_const_sum.bits);
    const expected_trip_zero = try runInt0(opt, "trip_zero");
    defer expected_trip_zero.deinit(alloc);
    try std.testing.expectEqual(@as(u128, 0), expected_trip_zero.bits);
    const expected_trip_one = try runInt0(opt, "trip_one");
    defer expected_trip_one.deinit(alloc);
    try std.testing.expectEqual(@as(u128, 5), expected_trip_one.bits);
    const expected_count_down = try runInt0(opt, "count_down");
    defer expected_count_down.deinit(alloc);
    try std.testing.expectEqual(@as(u128, 15), expected_count_down.bits);
    const expected_negative_step = try runInt0(opt, "negative_step");
    defer expected_negative_step.deinit(alloc);
    try std.testing.expectEqual(@as(u128, 6), expected_negative_step.bits);
    const expected_store_loop = try runInt0(opt, "store_loop");
    defer expected_store_loop.deinit(alloc);
    try std.testing.expectEqual(@as(u128, 63), expected_store_loop.bits);
    const expected_self_loop = try runInt0(opt, "self_loop");
    defer expected_self_loop.deinit(alloc);
    try std.testing.expectEqual(@as(u128, 6), expected_self_loop.bits);
    const expected_continue_false = try runInt0(opt, "continue_false");
    defer expected_continue_false.deinit(alloc);
    try std.testing.expectEqual(@as(u128, 3), expected_continue_false.bits);
}

test "unroll skips non-constant bounds, checks, and nested loops" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, source);
    const opt = try parseModule(&opt_ctx, source);
    try verifier.verifyModule(alloc, opt);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    for ([_][]const u8{ "runtime_bound", "runtime_start", "checked_loop", "nested", "large_trip" }) |name| {
        const func = opt.findFunction(name).?;
        try std.testing.expect(!try unroll.unrollLoops(temp, func));
    }
    try verifier.verifyModule(alloc, opt);

    var runtime_loops = try loops_mod.Loops.compute(temp, opt.findFunction("runtime_bound").?);
    defer runtime_loops.deinit();
    try std.testing.expectEqual(@as(usize, 1), runtime_loops.loops.len);
    try std.testing.expect(opt.findFunction("runtime_bound").?.findBlock("loop") != null);

    var checked_loops = try loops_mod.Loops.compute(temp, opt.findFunction("checked_loop").?);
    defer checked_loops.deinit();
    try std.testing.expectEqual(@as(usize, 1), checked_loops.loops.len);
    try std.testing.expect(opt.findFunction("checked_loop").?.findBlock("loop") != null);

    var nested_loops = try loops_mod.Loops.compute(temp, opt.findFunction("nested").?);
    defer nested_loops.deinit();
    try std.testing.expectEqual(@as(usize, 2), nested_loops.loops.len);

    const arg_sets = [_][]const i64{
        &.{-2},
        &.{0},
        &.{1},
        &.{4},
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "runtime_bound", &arg_sets);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "nested", &arg_sets);
    const start_args = [_][]const i64{
        &.{ 0, 4 },
        &.{ 2, 5 },
        &.{ -1, 3 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "runtime_start", &start_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "checked_loop", &.{&.{}});
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "large_trip", &.{&.{}});
}

test "optimizer unrolls constant-trip loops and matches jit" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    var jit_ctx = try ir.Context.init(alloc);
    defer jit_ctx.deinit();

    const orig = try parseModule(&orig_ctx, source);
    const opt = try parseModule(&opt_ctx, source);
    const jit_module = try parseModule(&jit_ctx, source);
    try verifier.verifyModule(alloc, opt);
    try optimize.optimizeModule(alloc, opt, 1);
    try verifier.verifyModule(alloc, opt);

    const sum_func = opt.findFunction("const_sum").?;
    var temp_state = std.heap.ArenaAllocator.init(alloc);
    defer temp_state.deinit();
    var loops = try loops_mod.Loops.compute(temp_state.allocator(), sum_func);
    defer loops.deinit();
    try std.testing.expectEqual(@as(usize, 0), loops.loops.len);

    const arg_sets = [_][]const i64{
        &.{-2},
        &.{0},
        &.{1},
        &.{5},
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "runtime_bound", &arg_sets);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "nested", &arg_sets);
    const start_args = [_][]const i64{
        &.{ 0, 4 },
        &.{ 2, 5 },
        &.{ -1, 3 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "runtime_start", &start_args);

    const no_args = [_][]const i64{&.{}};
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "const_sum", &no_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "trip_zero", &no_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "trip_one", &no_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "count_down", &no_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "negative_step", &no_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "store_loop", &no_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "self_loop", &no_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "continue_false", &no_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "large_trip", &no_args);

    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(jit_module, .{ .opt_level = 1 });
    try verifier.verifyModule(alloc, jit_module);

    const sum_addr = jit.lookup("const_sum") orelse return error.MissingFunction;
    const sum_fn: *const fn () callconv(.c) i64 = @ptrCast(@alignCast(sum_addr));
    const interpreted = try evalInt(&orig_ctx, orig, "const_sum", &.{});
    defer interpreted.deinit(alloc);
    const expected: i64 = @bitCast(@as(u64, @truncate(interpreted.bits)));
    try std.testing.expectEqual(expected, sum_fn());

    const store_addr = jit.lookup("store_loop") orelse return error.MissingFunction;
    const store_fn: *const fn () callconv(.c) i64 = @ptrCast(@alignCast(store_addr));
    const store_interpreted = try evalInt(&orig_ctx, orig, "store_loop", &.{});
    defer store_interpreted.deinit(alloc);
    const store_expected: i64 = @bitCast(@as(u64, @truncate(store_interpreted.bits)));
    try std.testing.expectEqual(store_expected, store_fn());

    const runtime_addr = jit.lookup("runtime_bound") orelse return error.MissingFunction;
    const runtime_fn: *const fn (i64) callconv(.c) i64 = @ptrCast(@alignCast(runtime_addr));
    for (arg_sets) |args| {
        const runtime_interpreted = try evalInt(&orig_ctx, orig, "runtime_bound", args);
        defer runtime_interpreted.deinit(alloc);
        const runtime_expected: i64 = @bitCast(@as(u64, @truncate(runtime_interpreted.bits)));
        try std.testing.expectEqual(runtime_expected, runtime_fn(args[0]));
    }
}
