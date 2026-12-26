const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const optimize = @import("../../../../src/opt/mod.zig");
const sccp = @import("../../../../src/opt/passes/sccp.zig");

const alloc = std.testing.allocator;

fn parseModule(ctx: *ir.Context, input: []const u8) !*ir.Module {
    return text.parseModule(alloc, ctx, input);
}

fn optimizeChecked(module: *ir.Module) !void {
    try verifier.verifyModule(alloc, module);
    try optimize.optimizeModule(alloc, module, 2);
    try verifier.verifyModule(alloc, module);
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
    for (args, 0..) |arg, i| {
        inputs[i] = .{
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
        try std.testing.expectEqual(before.wide == null, after.wide == null);
    }
}

fn countOp(func: *ir.Function, op: ir.Op) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op == op) count += 1;
        }
    }
    return count;
}

test "sccp replaces multiple constants in operands edges and frame states" {
    const input =
        \\func @constants(%x: i64) -> i64 {
        \\entry:
        \\  %a = add.i64 2, 3
        \\  %b = mul.i64 %a, 4
        \\  %sum = add.i64 %x, %a, frame_state(%a, %b)
        \\  br done(%sum, %b)
        \\done(%p: i64, %q: i64):
        \\  %result = add.i64 %p, %q
        \\  ret %result
        \\}
        \\
    ;
    var before_ctx = try ir.Context.init(alloc);
    defer before_ctx.deinit();
    var after_ctx = try ir.Context.init(alloc);
    defer after_ctx.deinit();
    const before = try parseModule(&before_ctx, input);
    const after = try parseModule(&after_ctx, input);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const func = after.findFunction("constants").?;
    try std.testing.expect(try sccp.propagate(arena.allocator(), func));
    try verifier.verifyModule(alloc, after);

    var checked = false;
    for (func.values.items) |value| {
        if (value.frame_state.len != 2) continue;
        try std.testing.expectEqual(ir.Op.const_int, value.frame_state[0].op);
        try std.testing.expectEqual(ir.Op.const_int, value.frame_state[1].op);
        try std.testing.expect(value.operands[1] == value.frame_state[0]);
        checked = true;
    }
    try std.testing.expect(checked);
    const args = [_][]const i64{ &.{0}, &.{7}, &.{-4} };
    try expectSameCalls(&before_ctx, before, &after_ctx, after, "constants", &args);
}

const source =
    \\func @chain() -> i64 {
    \\entry:
    \\  %a = add.i64 2, 3
    \\  %b = mul.i64 %a, 4
    \\  %c = add.i64 %b, 7
    \\  ret %c
    \\}
    \\func @branch_const(%x: i64) -> i64 {
    \\entry:
    \\  %c = icmp.slt.i64 1, 2
    \\  brif %c, then(%x), else(%x)
    \\then(%a: i64):
    \\  %v = mul.i64 %a, 3
    \\  ret %v
    \\else(%b: i64):
    \\  %w = add.i64 %b, 99
    \\  ret %w
    \\}
    \\func @branch_var(%x: i64) -> i64 {
    \\entry:
    \\  %c = icmp.slt.i64 %x, 2
    \\  brif %c, then(%x), else(%x)
    \\then(%a: i64):
    \\  %v = add.i64 %a, 1
    \\  ret %v
    \\else(%b: i64):
    \\  %w = add.i64 %b, 2
    \\  ret %w
    \\}
    \\func @loop_param_const(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %k = const.i64 42
    \\  %c = icmp.sgt.i64 %n, %z
    \\  brif %c, loop(%n, %k), exit(%z)
    \\loop(%i: i64, %kparam: i64):
    \\  %t = add.i64 %kparam, 1
    \\  %acc_inc = add.i64 %t, %i
    \\  %one = const.i64 1
    \\  %i2 = sub.i64 %i, %one
    \\  %more = icmp.sgt.i64 %i2, %z
    \\  brif %more, loop(%i2, %kparam), exit(%acc_inc)
    \\exit(%r: i64):
    \\  ret %r
    \\}
    \\func @loop_var(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.sgt.i64 %n, %z
    \\  brif %c, loop(%n, %z), exit(%z)
    \\loop(%i: i64, %acc: i64):
    \\  %acc2 = add.i64 %acc, %i
    \\  %one = const.i64 1
    \\  %i2 = sub.i64 %i, %one
    \\  %more = icmp.sgt.i64 %i2, %z
    \\  brif %more, loop(%i2, %acc2), exit(%acc2)
    \\exit(%r: i64):
    \\  ret %r
    \\}
    \\func @meet_varying(%c: i64) -> i64 {
    \\entry:
    \\  %zero = const.i64 0
    \\  %cond = icmp.ne.i64 %c, %zero
    \\  brif %cond, left, right
    \\left:
    \\  %a = const.i64 1
    \\  br join(%a)
    \\right:
    \\  %b = const.i64 2
    \\  br join(%b)
    \\join(%v: i64):
    \\  %r = add.i64 %v, 3
    \\  ret %r
    \\}
    \\func @safe_div_const() -> i64 {
    \\entry:
    \\  %a = udiv.safe.i64 10, 0
    \\  %b = sdiv.safe.i64 7, 2
    \\  %c = add.i64 %a, %b
    \\  ret %c
    \\}
    \\func @select_const(%x: i64) -> i64 {
    \\entry:
    \\  %t = const.i1 1
    \\  %a = add.i64 %x, 1
    \\  %b = mul.i64 %x, 2
    \\  %s = select %t, %a, %b
    \\  ret %s
    \\}
    \\func @null_cmp() -> i64 {
    \\entry:
    \\  %p = const.null ptr
    \\  %q = const.null ptr
    \\  %eq = icmp.eq.ptr %p, %q
    \\  %r = zext.i64 %eq
    \\  ret %r
    \\}
;

test "sccp folds constants branches loops and preserves semantics" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, source);
    const opt = try parseModule(&opt_ctx, source);
    try optimizeChecked(opt);

    const chain = opt.findFunction("chain").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(chain, .add));
    try std.testing.expectEqual(@as(usize, 0), countOp(chain, .mul));

    const branch_const = opt.findFunction("branch_const").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(branch_const, .brif));
    try std.testing.expect(branch_const.findBlock("else") == null);
    try std.testing.expectEqual(@as(usize, 1), countOp(branch_const, .mul));
    try std.testing.expectEqual(@as(usize, 0), countOp(branch_const, .add));

    const branch_var = opt.findFunction("branch_var").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(branch_var, .brif));
    try std.testing.expect(branch_var.findBlock("else") != null);

    const loop_param_const = opt.findFunction("loop_param_const").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(loop_param_const, .add));

    const loop_var = opt.findFunction("loop_var").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(loop_var, .add));
    try std.testing.expectEqual(@as(usize, 1), countOp(loop_var, .sub));

    const meet_varying = opt.findFunction("meet_varying").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(meet_varying, .add));

    const safe_div_const = opt.findFunction("safe_div_const").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(safe_div_const, .add));
    try std.testing.expectEqual(@as(usize, 0), countOp(safe_div_const, .sdiv_safe));
    try std.testing.expectEqual(@as(usize, 0), countOp(safe_div_const, .udiv_safe));

    const select_const = opt.findFunction("select_const").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(select_const, .select));
    try std.testing.expectEqual(@as(usize, 0), countOp(select_const, .mul));
    try std.testing.expectEqual(@as(usize, 1), countOp(select_const, .add));

    const null_cmp = opt.findFunction("null_cmp").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(null_cmp, .icmp));

    const no_args = [_][]const i64{&.{}};
    for ([_][]const u8{ "chain", "safe_div_const", "null_cmp" }) |name| {
        try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, name, &no_args);
    }

    const one_arg = [_][]const i64{
        &.{0},
        &.{1},
        &.{5},
        &.{-3},
    };
    for ([_][]const u8{
        "branch_const",
        "branch_var",
        "loop_param_const",
        "loop_var",
        "meet_varying",
        "select_const",
    }) |name| {
        try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, name, &one_arg);
    }

    const chain_result = try evalInt(&opt_ctx, opt, "chain", &.{});
    defer chain_result.deinit(alloc);
    try std.testing.expect(!chain_result.poison);
    try std.testing.expectEqual(@as(u128, 27), chain_result.bits);

    const branch_result = try evalInt(&opt_ctx, opt, "branch_const", &.{7});
    defer branch_result.deinit(alloc);
    try std.testing.expectEqual(@as(u128, 21), branch_result.bits);
}

const poison_source =
    \\func @poison_nsw() -> i8 {
    \\entry:
    \\  %a = add.i8 127, 1, nsw
    \\  ret %a
    \\}
    \\func @poison_shift() -> i8 {
    \\entry:
    \\  %a = shl.i8 1, 8
    \\  ret %a
    \\}
    \\func @poison_safe_exact() -> i8 {
    \\entry:
    \\  %a = sdiv.safe.i8 7, 2, exact
    \\  ret %a
    \\}
    \\func @ub_div_zero() -> i64 {
    \\entry:
    \\  %a = udiv.i64 5, 0
    \\  ret %a
    \\}
    \\func @ub_fptosi() -> i8 {
    \\entry:
    \\  %f = const.f64 200.0
    \\  %a = fptosi.i8 %f
    \\  ret %a
    \\}
;

test "sccp avoids folding poison and undefined behavior" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, poison_source);
    const opt = try parseModule(&opt_ctx, poison_source);
    try optimizeChecked(opt);

    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("poison_nsw").?, .add));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("poison_shift").?, .shl));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("poison_safe_exact").?, .sdiv_safe));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("ub_div_zero").?, .udiv));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("ub_fptosi").?, .fptosi));

    const no_args = [_][]const i64{&.{}};
    for ([_][]const u8{ "poison_nsw", "poison_shift", "poison_safe_exact" }) |name| {
        try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, name, &no_args);
        const orig_result = try evalInt(&orig_ctx, orig, name, &.{});
        defer orig_result.deinit(alloc);
        const opt_result = try evalInt(&opt_ctx, opt, name, &.{});
        defer opt_result.deinit(alloc);
        try std.testing.expect(orig_result.poison);
        try std.testing.expect(opt_result.poison);
    }

    try std.testing.expectError(error.UndefinedBehavior, evalInt(&orig_ctx, orig, "ub_div_zero", &.{}));
    try std.testing.expectError(error.UndefinedBehavior, evalInt(&opt_ctx, opt, "ub_div_zero", &.{}));
    try std.testing.expectError(error.UndefinedBehavior, evalInt(&orig_ctx, orig, "ub_fptosi", &.{}));
    try std.testing.expectError(error.UndefinedBehavior, evalInt(&opt_ctx, opt, "ub_fptosi", &.{}));
}

test "sccp pass keeps module verifiable individually" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, source);
    try verifier.verifyModule(alloc, module);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    const branch = module.findFunction("branch_const").?;
    _ = try sccp.propagate(temp, branch);
    try verifier.verifyModule(alloc, module);

    const loop = module.findFunction("loop_param_const").?;
    _ = try sccp.propagate(temp, loop);
    try verifier.verifyModule(alloc, module);

    const chain = module.findFunction("chain").?;
    _ = try sccp.propagate(temp, chain);
    try verifier.verifyModule(alloc, module);

    const branch_result = try evalInt(&ctx, module, "branch_const", &.{4});
    defer branch_result.deinit(alloc);
    try std.testing.expectEqual(@as(u128, 12), branch_result.bits);
}
