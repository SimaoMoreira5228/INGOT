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

const main_source =
    \\func @sum_to(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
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
    \\func @sum_from_zero(%n: i64) -> i64 {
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
    \\func @sum_down(%start: i64, %low: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%start, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.sgt.i64 %i, %low
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %next = sub.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @multi_path(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%z, %z, %z)
    \\loop(%i: i64, %a: i64, %b: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done(%a, %b)
    \\body:
    \\  %bit = and.i64 %i, %one
    \\  %flag = icmp.ne.i64 %bit, %z
    \\  brif %flag, odd(%a, %b, %i), even(%a, %b, %i)
    \\odd(%oa: i64, %ob: i64, %ov: i64):
    \\  %oa2 = add.i64 %oa, %ov
    \\  br join(%oa2, %ob)
    \\even(%ea: i64, %eb: i64, %ev: i64):
    \\  %eb2 = sub.i64 %eb, %ev
    \\  br join(%ea, %eb2)
    \\join(%ja: i64, %jb: i64):
    \\  %next = add.i64 %ja, %jb
    \\  %step = add.i64 %i, %one
    \\  br loop(%step, %next, %jb)
    \\done(%ra: i64, %rb: i64):
    \\  %r = add.i64 %ra, %rb
    \\  ret %r
    \\}
    \\func @store_loop(%n: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i64 8, align 8
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  store.i64 %buf, %z, align 8
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %prev = load.i64 %buf, align 8
    \\  %sum = add.i64 %prev, %i
    \\  store.i64 %buf, %sum, align 8
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  %final = load.i64 %buf, align 8
    \\  ret %final
    \\}
;

test "runtime unroll transforms dynamic counted loops with remainder" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, main_source);
    const opt = try parseModule(&opt_ctx, main_source);
    try verifier.verifyModule(alloc, opt);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    for ([_][]const u8{ "sum_to", "sum_from_zero", "sum_down", "multi_path", "store_loop" }) |name| {
        const func = opt.findFunction(name).?;
        try std.testing.expect(try runtime_unroll.runtimeUnrollLoops(temp, func));
        try verifier.verifyModule(alloc, opt);
        try std.testing.expect(func.findBlock("loop") == null);
        try std.testing.expect(countMarkedBlocks(func) >= 2);
        var loops = try loops_mod.Loops.compute(temp, func);
        defer loops.deinit();
        try std.testing.expectEqual(@as(usize, 2), loops.loops.len);
        const block_count = func.blocks.items.len;
        try std.testing.expect(!try runtime_unroll.runtimeUnrollLoops(temp, func));
        try std.testing.expectEqual(block_count, func.blocks.items.len);
        try verifier.verifyModule(alloc, opt);
    }

    const sum_args = [_][]const i64{
        &.{-5},
        &.{0},
        &.{1},
        &.{2},
        &.{3},
        &.{4},
        &.{5},
        &.{6},
        &.{7},
        &.{8},
        &.{9},
        &.{17},
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "sum_to", &sum_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "sum_from_zero", &sum_args);

    const down_args = [_][]const i64{
        &.{ 5, 0 },
        &.{ 4, 0 },
        &.{ 1, 0 },
        &.{ 0, 0 },
        &.{ -3, -6 },
        &.{ 9, 2 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "sum_down", &down_args);

    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "multi_path", &sum_args);

    const store_args = [_][]const i64{
        &.{-3},
        &.{0},
        &.{1},
        &.{3},
        &.{4},
        &.{5},
        &.{8},
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "store_loop", &store_args);

    const expected = try evalInt(&opt_ctx, opt, "sum_to", &.{5});
    defer expected.deinit(alloc);
    try std.testing.expectEqual(@as(u128, 15), expected.bits);
    const expected_multi = try evalInt(&opt_ctx, opt, "multi_path", &.{5});
    defer expected_multi.deinit(alloc);
    const multi_orig = try evalInt(&orig_ctx, orig, "multi_path", &.{5});
    defer multi_orig.deinit(alloc);
    try std.testing.expectEqual(multi_orig.bits, expected_multi.bits);
}

const predicate_source =
    \\func @slt_loop(%start: i64, %lim: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%start, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %lim
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @sle_loop(%start: i64, %lim: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%start, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.sle.i64 %i, %lim
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @sgt_loop(%start: i64, %lim: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%start, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.sgt.i64 %i, %lim
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %next = sub.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @sge_loop(%start: i64, %lim: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%start, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.sge.i64 %i, %lim
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %next = sub.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @ult_loop(%start: i64, %lim: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%start, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.ult.i64 %i, %lim
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @ule_loop(%start: i64, %lim: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%start, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.ule.i64 %i, %lim
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @ugt_loop(%start: i64, %lim: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%start, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.ugt.i64 %i, %lim
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %next = sub.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @uge_loop(%start: i64, %lim: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%start, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.uge.i64 %i, %lim
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %next = sub.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @wrapped(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cmp = icmp.ult.i64 %i, %n
    \\  %wide = zext.i32 %cmp
    \\  %wzero = const.i32 0
    \\  %cond = icmp.ne.i32 %wide, %wzero
    \\  brif %cond, body, done
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done:
    \\  ret %acc
    \\}
    \\global @bound_value: i64 = 5
    \\func @bound_from_memory() -> i64 {
    \\entry:
    \\  %gp = global.addr @bound_value
    \\  %n = load.i64 %gp, align 8
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done:
    \\  ret %acc
    \\}
    \\func @computed_bound(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  %two = const.i64 2
    \\  %limit = add.i64 %n, %two
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %limit
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
;

test "runtime unroll handles all comparison predicates and wrapped bounds" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, predicate_source);
    const opt = try parseModule(&opt_ctx, predicate_source);
    try verifier.verifyModule(alloc, opt);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    for ([_][]const u8{
        "slt_loop",
        "sle_loop",
        "sgt_loop",
        "sge_loop",
        "ult_loop",
        "ule_loop",
        "ugt_loop",
        "uge_loop",
        "wrapped",
        "bound_from_memory",
        "computed_bound",
    }) |name| {
        const func = opt.findFunction(name).?;
        try std.testing.expect(try runtime_unroll.runtimeUnrollLoops(temp, func));
        try verifier.verifyModule(alloc, opt);
        try std.testing.expect(countMarkedBlocks(func) >= 2);
        var loops = try loops_mod.Loops.compute(temp, func);
        defer loops.deinit();
        try std.testing.expectEqual(@as(usize, 2), loops.loops.len);
    }

    const asc_signed = [_][]const i64{
        &.{ 0, -2 },
        &.{ 0, 0 },
        &.{ 0, 1 },
        &.{ 0, 2 },
        &.{ 1, 1 },
        &.{ 1, 4 },
        &.{ 4, 2 },
        &.{ -2, 3 },
    };
    const asc_unsigned = [_][]const i64{
        &.{ 0, 0 },
        &.{ 0, 1 },
        &.{ 0, 2 },
        &.{ 1, 1 },
        &.{ 1, 4 },
        &.{ 4, 2 },
        &.{ 2, 9 },
    };
    const desc_signed = [_][]const i64{
        &.{ 5, 0 },
        &.{ 4, 0 },
        &.{ 1, 0 },
        &.{ 0, 0 },
        &.{ -3, -6 },
        &.{ 2, 5 },
        &.{ 2, 2 },
    };
    const desc_unsigned = [_][]const i64{
        &.{ 5, 1 },
        &.{ 4, 1 },
        &.{ 1, 1 },
        &.{ 4, 4 },
        &.{ 9, 2 },
        &.{ 2, 5 },
        &.{ 2, 2 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "slt_loop", &asc_signed);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "sle_loop", &asc_signed);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "ult_loop", &asc_unsigned);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "ule_loop", &asc_unsigned);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "sgt_loop", &desc_signed);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "sge_loop", &desc_signed);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "ugt_loop", &desc_unsigned);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "uge_loop", &desc_unsigned);

    const bound_args = [_][]const i64{
        &.{-2},
        &.{0},
        &.{1},
        &.{2},
        &.{5},
        &.{9},
    };
    const wrapped_args = [_][]const i64{
        &.{0},
        &.{1},
        &.{2},
        &.{5},
        &.{9},
        &.{17},
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "wrapped", &wrapped_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "bound_from_memory", &.{&.{}});
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "computed_bound", &bound_args);
}

const skip_source =
    \\global @skip_global: i64 = 0
    \\func @callee(%x: i64) -> i64 {
    \\entry:
    \\  ret %x
    \\}
    \\func @has_call(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %c = call @callee(%i)
    \\  %sum = add.i64 %acc, %c
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @has_alloca(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %slot = alloca.i64, align 8
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @has_global_addr(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %gp = global.addr @skip_global
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @has_check(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  check.bounds %i, %n, trap 1
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @nonconst_step(%n: i64, %step: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %step
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @zero_step(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %z
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @flagged_step(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  %next = add.i64 %i, %one, nsw
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @derived_cond(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  br loop(%z, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %one = const.i64 1
    \\  %next = add.i64 %i, %one
    \\  %cond = icmp.slt.i64 %next, %n
    \\  brif %cond, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %i
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @nested(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  br outer(%z, %z)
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
    \\  %j2 = add.i64 %j, %one
    \\  br inner(%j2, %s)
    \\outer_next(%nacc: i64):
    \\  %i2 = add.i64 %i, %one
    \\  br outer(%i2, %nacc)
    \\done(%r: i64):
    \\  ret %r
    \\}
;

test "runtime unroll skips unsupported loop shapes" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, skip_source);
    const opt = try parseModule(&opt_ctx, skip_source);
    try verifier.verifyModule(alloc, opt);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    for ([_][]const u8{
        "has_call",
        "has_alloca",
        "has_global_addr",
        "has_check",
        "nonconst_step",
        "zero_step",
        "flagged_step",
        "derived_cond",
        "nested",
    }) |name| {
        const func = opt.findFunction(name).?;
        const block_count = func.blocks.items.len;
        try std.testing.expect(!try runtime_unroll.runtimeUnrollLoops(temp, func));
        try std.testing.expectEqual(block_count, func.blocks.items.len);
        try std.testing.expectEqual(@as(usize, 0), countMarkedBlocks(func));
        try verifier.verifyModule(alloc, opt);
        var loops = try loops_mod.Loops.compute(temp, func);
        defer loops.deinit();
        try std.testing.expect(loops.loops.len >= 1);
    }

    const small_args = [_][]const i64{
        &.{0},
        &.{1},
        &.{2},
        &.{3},
        &.{4},
    };
    const nonterminating = [_][]const i64{
        &.{-2},
        &.{0},
    };
    const step_args = [_][]const i64{
        &.{ 0, 1 },
        &.{ 4, 1 },
        &.{ 5, 2 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "has_call", &small_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "has_alloca", &small_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "has_global_addr", &small_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "has_check", &small_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "nonconst_step", &step_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "zero_step", &nonterminating);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "flagged_step", &small_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "derived_cond", &small_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "nested", &small_args);
}
