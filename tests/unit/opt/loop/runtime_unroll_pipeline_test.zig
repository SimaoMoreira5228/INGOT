const std = @import("std");
const ir = @import("../../../../src/ir/ir.zig");
const text = @import("../../../../src/ir/text.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/interp.zig");
const jit_mod = @import("../../../../src/jit/jit.zig");
const loops_mod = @import("../../../../src/analysis/loops.zig");
const optimize = @import("../../../../src/opt/optimize.zig");
const runtime_unroll = @import("../../../../src/opt/loop/runtime_unroll.zig");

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
        inputs[index] = .{
            .ty = i64_ty,
            .bits = @as(u128, @as(u64, @bitCast(arg))),
        };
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

fn countMarkedBlocks(func: *ir.Function) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        const name = block.name orelse continue;
        if (std.mem.startsWith(u8, name, runtime_unroll.marker_prefix)) count += 1;
    }
    return count;
}

fn findNamedValue(func: *ir.Function, name: []const u8) ?*ir.Value {
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            const value_name = value.name orelse continue;
            if (std.mem.eql(u8, value_name, name)) return value;
        }
    }
    return null;
}

const opt_source =
    \\func @small_sum() -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  %n = const.i64 4
    \\  br loop(%one, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.sle.i64 %i, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @dynamic_sum(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @down(%start: i64, %limit: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%start, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.sgt.i64 %i, %limit
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %next = sub.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @continue_false(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %done = icmp.sge.i64 %i, %n
    \\  brif %done, exit(%acc), body
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\exit(%r: i64):
    \\  ret %r
    \\}
    \\func @step_two(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %two = const.i64 2
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %two
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @down_add_neg(%start: i64, %limit: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %negone = const.i64 -1
    \\  br loop(%start, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.sgt.i64 %i, %limit
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %negone
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
;

test "runtime unroll is enabled only at O2 and stays idempotent" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var o1_ctx = try ir.Context.init(alloc);
    defer o1_ctx.deinit();
    var o2_ctx = try ir.Context.init(alloc);
    defer o2_ctx.deinit();

    const orig = try parseModule(&orig_ctx, opt_source);
    const o1 = try parseModule(&o1_ctx, opt_source);
    const o2 = try parseModule(&o2_ctx, opt_source);
    try optimize.optimizeModule(alloc, o1, 1);
    try optimize.optimizeModule(alloc, o2, 2);
    try verifier.verifyModule(alloc, o1);
    try verifier.verifyModule(alloc, o2);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    const small_o1 = o1.findFunction("small_sum").?;
    var small_loops = try loops_mod.Loops.compute(temp, small_o1);
    defer small_loops.deinit();
    try std.testing.expectEqual(@as(usize, 0), small_loops.loops.len);

    const small_o2 = o2.findFunction("small_sum").?;
    var small_loops_o2 = try loops_mod.Loops.compute(temp, small_o2);
    defer small_loops_o2.deinit();
    try std.testing.expectEqual(@as(usize, 0), small_loops_o2.loops.len);

    const dynamic_o1 = o1.findFunction("dynamic_sum").?;
    try std.testing.expectEqual(@as(usize, 0), countMarkedBlocks(dynamic_o1));
    var loops_o1 = try loops_mod.Loops.compute(temp, dynamic_o1);
    defer loops_o1.deinit();
    try std.testing.expectEqual(@as(usize, 1), loops_o1.loops.len);

    const dynamic_o2 = o2.findFunction("dynamic_sum").?;
    try std.testing.expect(countMarkedBlocks(dynamic_o2) >= 2);
    var loops_o2 = try loops_mod.Loops.compute(temp, dynamic_o2);
    defer loops_o2.deinit();
    try std.testing.expectEqual(@as(usize, 2), loops_o2.loops.len);

    const arg_sets = [_][]const i64{
        &.{-3},
        &.{0},
        &.{1},
        &.{2},
        &.{4},
        &.{5},
        &.{9},
        &.{17},
    };
    const no_args = [_][]const i64{&.{}};
    const down_args = [_][]const i64{
        &.{ 5, 0 },
        &.{ 1, 0 },
        &.{ 0, 0 },
        &.{ -3, -6 },
        &.{ 2, 2 },
        &.{ 2, 5 },
    };
    try expectSameCalls(&orig_ctx, orig, &o1_ctx, o1, "small_sum", &no_args);
    try expectSameCalls(&orig_ctx, orig, &o2_ctx, o2, "small_sum", &no_args);
    try expectSameCalls(&orig_ctx, orig, &o1_ctx, o1, "dynamic_sum", &arg_sets);
    try expectSameCalls(&orig_ctx, orig, &o2_ctx, o2, "dynamic_sum", &arg_sets);
    try expectSameCalls(&orig_ctx, orig, &o2_ctx, o2, "down", &down_args);
    try expectSameCalls(&orig_ctx, orig, &o2_ctx, o2, "continue_false", &arg_sets);
    try expectSameCalls(&orig_ctx, orig, &o2_ctx, o2, "step_two", &arg_sets);
    try expectSameCalls(&orig_ctx, orig, &o2_ctx, o2, "down_add_neg", &down_args);
    try expectSameCalls(&orig_ctx, orig, &o1_ctx, o1, "continue_false", &arg_sets);
    try expectSameCalls(&orig_ctx, orig, &o1_ctx, o1, "step_two", &arg_sets);
    try expectSameCalls(&orig_ctx, orig, &o1_ctx, o1, "down_add_neg", &down_args);

    const block_count = dynamic_o2.blocks.items.len;
    const markers = countMarkedBlocks(dynamic_o2);
    const repeated = try runtime_unroll.runtimeUnrollLoops(temp, dynamic_o2);
    try std.testing.expect(!repeated);
    try std.testing.expectEqual(block_count, dynamic_o2.blocks.items.len);
    try std.testing.expectEqual(markers, countMarkedBlocks(dynamic_o2));

    try optimize.optimizeModule(alloc, o2, 2);
    try verifier.verifyModule(alloc, o2);
    try std.testing.expectEqual(markers, countMarkedBlocks(o2.findFunction("dynamic_sum").?));
    var loops_again = try loops_mod.Loops.compute(temp, o2.findFunction("dynamic_sum").?);
    defer loops_again.deinit();
    try std.testing.expectEqual(@as(usize, 2), loops_again.loops.len);
    try expectSameCalls(&orig_ctx, orig, &o2_ctx, o2, "dynamic_sum", &arg_sets);
}

test "runtime unroll preserves source locations on cloned instructions" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try text.parseModuleWithSource(alloc, &orig_ctx, opt_source, "unroll_source.ig");
    const opt = try text.parseModuleWithSource(alloc, &opt_ctx, opt_source, "unroll_source.ig");
    try verifier.verifyModule(alloc, opt);

    const orig_func = orig.findFunction("dynamic_sum").?;
    const body = orig_func.findBlock("body").?;
    const orig_sum_loc = findNamedValue(orig_func, "sum").?.source_loc orelse return error.MissingSourceLoc;
    const orig_br_loc = body.last.?.source_loc orelse return error.MissingSourceLoc;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    const opt_func = opt.findFunction("dynamic_sum").?;
    try std.testing.expect(try runtime_unroll.runtimeUnrollLoops(temp, opt_func));
    try verifier.verifyModule(alloc, opt);

    var matching_insts: usize = 0;
    var matching_terms: usize = 0;
    for (opt_func.values.items) |value| {
        if (value.block == null) continue;
        const loc = value.source_loc orelse continue;
        if (loc.file == orig_sum_loc.file and loc.line == orig_sum_loc.line) {
            matching_insts += 1;
        }
        if (value.op == .br and loc.file == orig_br_loc.file and loc.line == orig_br_loc.line) {
            matching_terms += 1;
        }
    }
    try std.testing.expect(matching_insts >= 3);
    try std.testing.expect(matching_terms >= 2);
}

test "runtime unroll jit differential matches interpreter" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var jit_ctx = try ir.Context.init(alloc);
    defer jit_ctx.deinit();

    const orig = try parseModule(&orig_ctx, opt_source);
    const jit_module = try parseModule(&jit_ctx, opt_source);

    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(jit_module, .{ .opt_level = 2 });
    try verifier.verifyModule(alloc, jit_module);

    const dynamic_addr = jit.lookup("dynamic_sum") orelse return error.MissingFunction;
    const dynamic_fn: *const fn (i64) callconv(.c) i64 = @ptrCast(@alignCast(dynamic_addr));
    const dynamic_args = [_][]const i64{
        &.{-4},
        &.{0},
        &.{1},
        &.{2},
        &.{5},
        &.{8},
        &.{13},
    };
    for (dynamic_args) |args| {
        const interpreted = try evalInt(&orig_ctx, orig, "dynamic_sum", args);
        defer interpreted.deinit(alloc);
        const expected: i64 = @bitCast(@as(u64, @truncate(interpreted.bits)));
        try std.testing.expectEqual(expected, dynamic_fn(args[0]));
    }

    const continue_addr = jit.lookup("continue_false") orelse return error.MissingFunction;
    const continue_fn: *const fn (i64) callconv(.c) i64 = @ptrCast(@alignCast(continue_addr));
    const step_addr = jit.lookup("step_two") orelse return error.MissingFunction;
    const step_fn: *const fn (i64) callconv(.c) i64 = @ptrCast(@alignCast(step_addr));
    for (dynamic_args) |args| {
        const cont_interpreted = try evalInt(&orig_ctx, orig, "continue_false", args);
        defer cont_interpreted.deinit(alloc);
        const cont_expected: i64 = @bitCast(@as(u64, @truncate(cont_interpreted.bits)));
        try std.testing.expectEqual(cont_expected, continue_fn(args[0]));

        const step_interpreted = try evalInt(&orig_ctx, orig, "step_two", args);
        defer step_interpreted.deinit(alloc);
        const step_expected: i64 = @bitCast(@as(u64, @truncate(step_interpreted.bits)));
        try std.testing.expectEqual(step_expected, step_fn(args[0]));
    }

    const down_addr = jit.lookup("down") orelse return error.MissingFunction;
    const down_fn: *const fn (i64, i64) callconv(.c) i64 = @ptrCast(@alignCast(down_addr));
    const down_args = [_][]const i64{
        &.{ 5, 0 },
        &.{ 4, 0 },
        &.{ 1, 0 },
        &.{ 0, 0 },
        &.{ -3, -6 },
        &.{ 9, 2 },
    };
    for (down_args) |args| {
        const interpreted = try evalInt(&orig_ctx, orig, "down", args);
        defer interpreted.deinit(alloc);
        const expected: i64 = @bitCast(@as(u64, @truncate(interpreted.bits)));
        try std.testing.expectEqual(expected, down_fn(args[0], args[1]));
    }
}
