const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");
const optimize = @import("../../../../src/opt/mod.zig");
const checks = @import("../../../../src/opt/passes/checks.zig");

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

fn evalPtr(
    ctx: *ir.Context,
    module: *ir.Module,
    name: []const u8,
    address: u64,
) !interp.Result {
    const func = module.findFunction(name) orelse return error.MissingFunction;
    const ptr_ty = try ctx.typePtr(0);
    const inputs = [_]interp.Result{interp.Result.fromPtr(ptr_ty, address)};
    return interp.evalFunction(alloc, func, &inputs);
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

const source =
    \\global @g: i64 = 7
    \\
    \\func @const_ok() -> i64 {
    \\entry:
    \\  %i = const.i64 3
    \\  %l = const.i64 5
    \\  check.bounds %i, %l, trap 1
    \\  %x = const.i64 7
    \\  ret %x
    \\}
    \\
    \\func @const_fail() -> i64 {
    \\entry:
    \\  %i = const.i64 5
    \\  %l = const.i64 5
    \\  check.bounds %i, %l, trap 2
    \\  %x = const.i64 7
    \\  ret %x
    \\}
    \\
    \\func @const_zero_len() -> i64 {
    \\entry:
    \\  %i = const.i64 0
    \\  %l = const.i64 0
    \\  check.bounds %i, %l, trap 3
    \\  %x = const.i64 8
    \\  ret %x
    \\}
    \\
    \\func @branch_true(%i: i64, %len: i64) -> i64 {
    \\entry:
    \\  %c = icmp.ult.i64 %i, %len
    \\  brif %c, ok(%i), out(%i)
    \\ok(%v: i64):
    \\  check.bounds %i, %len, trap 6
    \\  ret %i
    \\out(%w: i64):
    \\  ret %w
    \\}
    \\
    \\func @branch_else(%i: i64, %len: i64) -> i64 {
    \\entry:
    \\  %c = icmp.uge.i64 %i, %len
    \\  brif %c, bad(%i), ok(%i)
    \\bad(%b: i64):
    \\  ret %b
    \\ok(%v: i64):
    \\  check.bounds %i, %len, trap 7
    \\  ret %i
    \\}
    \\
    \\func @branch_false_edge(%i: i64, %len: i64) -> i64 {
    \\entry:
    \\  %c = icmp.ult.i64 %i, %len
    \\  brif %c, small(%i), big(%i)
    \\small(%s: i64):
    \\  ret %s
    \\big(%b: i64):
    \\  check.bounds %i, %len, trap 8
    \\  ret %i
    \\}
    \\
    \\func @merge_check(%i: i64, %len: i64) -> i64 {
    \\entry:
    \\  %c = icmp.ult.i64 %i, %len
    \\  brif %c, left(%i), right(%i)
    \\left(%a: i64):
    \\  br join
    \\right(%b: i64):
    \\  br join
    \\join:
    \\  check.bounds %i, %len, trap 9
    \\  ret %i
    \\}
    \\
    \\func @dup_dom(%i: i64, %len: i64, %flag: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.ne.i64 %flag, %z
    \\  check.bounds %i, %len, trap 10
    \\  brif %c, left(%i), right(%i)
    \\left(%a: i64):
    \\  check.bounds %i, %len, trap 11
    \\  ret %i
    \\right(%b: i64):
    \\  check.bounds %i, %len, trap 12
    \\  ret %i
    \\}
    \\
    \\func @sibling_no_dom(%i: i64, %len: i64, %flag: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.ne.i64 %flag, %z
    \\  brif %c, left(%i), right(%i)
    \\left(%a: i64):
    \\  check.bounds %i, %len, trap 13
    \\  ret %i
    \\right(%b: i64):
    \\  check.bounds %i, %len, trap 14
    \\  ret %i
    \\}
    \\
    \\func @null_alloca() -> i64 {
    \\entry:
    \\  %slot = alloca.i64, align 8
    \\  check.null %slot, trap 15
    \\  %x = const.i64 5
    \\  ret %x
    \\}
    \\
    \\func @null_global() -> i64 {
    \\entry:
    \\  %p = global.addr @g
    \\  check.null %p, trap 16
    \\  %x = const.i64 6
    \\  ret %x
    \\}
    \\
    \\func @null_param(%p: ptr) -> i64 {
    \\entry:
    \\  check.null %p, trap 17
    \\  %x = const.i64 7
    \\  ret %x
    \\}
    \\
    \\func @null_const() -> i64 {
    \\entry:
    \\  %p = const.null ptr
    \\  check.null %p, trap 18
    \\  %x = const.i64 9
    \\  ret %x
    \\}
    \\
    \\func @null_dup(%p: ptr) -> i64 {
    \\entry:
    \\  check.null %p, trap 19
    \\  check.null %p, trap 20
    \\  %x = const.i64 11
    \\  ret %x
    \\}
    \\
    \\func @null_sibling(%p: ptr, %flag: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.ne.i64 %flag, %z
    \\  brif %c, left, right
    \\left:
    \\  check.null %p, trap 21
    \\  %a = const.i64 1
    \\  ret %a
    \\right:
    \\  check.null %p, trap 22
    \\  %b = const.i64 2
    \\  ret %b
    \\}
;

const wide_source =
    \\func @const_wide_ok() -> i64 {
    \\entry:
    \\  %i = const.i128 3
    \\  %l = const.i128 5
    \\  check.bounds %i, %l, trap 4
    \\  %x = const.i64 9
    \\  ret %x
    \\}
    \\
    \\func @const_wide_fail() -> i64 {
    \\entry:
    \\  %i = const.i128 5
    \\  %l = const.i128 3
    \\  check.bounds %i, %l, trap 5
    \\  %x = const.i64 9
    \\  ret %x
    \\}
;

test "check elimination removes redundant checks and preserves traps" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, source);
    const opt = try parseModule(&opt_ctx, source);
    try optimizeChecked(opt);

    try std.testing.expectEqual(@as(usize, 0), countOp(opt.findFunction("const_ok").?, .check_bounds));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("const_fail").?, .check_bounds));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("const_zero_len").?, .check_bounds));
    try std.testing.expectEqual(@as(usize, 0), countOp(opt.findFunction("branch_true").?, .check_bounds));
    try std.testing.expectEqual(@as(usize, 0), countOp(opt.findFunction("branch_else").?, .check_bounds));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("branch_false_edge").?, .check_bounds));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("merge_check").?, .check_bounds));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("dup_dom").?, .check_bounds));
    try std.testing.expectEqual(@as(usize, 2), countOp(opt.findFunction("sibling_no_dom").?, .check_bounds));

    try std.testing.expectEqual(@as(usize, 0), countOp(opt.findFunction("null_alloca").?, .check_null));
    try std.testing.expectEqual(@as(usize, 0), countOp(opt.findFunction("null_global").?, .check_null));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("null_param").?, .check_null));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("null_const").?, .check_null));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("null_dup").?, .check_null));
    try std.testing.expectEqual(@as(usize, 2), countOp(opt.findFunction("null_sibling").?, .check_null));

    const no_args = [_][]const i64{&.{}};
    for ([_][]const u8{ "const_ok", "null_alloca", "null_global" }) |name| {
        try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, name, &no_args);
    }

    const bound_args = [_][]const i64{
        &.{ 0, 5 },
        &.{ 4, 5 },
        &.{ 5, 5 },
        &.{ -1, 5 },
        &.{ 7, 3 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "branch_true", &bound_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "branch_else", &bound_args);

    const false_args = [_][]const i64{
        &.{ 0, 5 },
        &.{ 4, 5 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "branch_false_edge", &false_args);

    const merge_args = [_][]const i64{
        &.{ 0, 5 },
        &.{ 4, 5 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "merge_check", &merge_args);

    const dup_args = [_][]const i64{
        &.{ 0, 5, 1 },
        &.{ 4, 5, 0 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "dup_dom", &dup_args);

    const sibling_args = [_][]const i64{
        &.{ 0, 5, 1 },
        &.{ 4, 5, 0 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "sibling_no_dom", &sibling_args);

    const ptr_ok = try evalPtr(&opt_ctx, opt, "null_param", 16);
    defer ptr_ok.deinit(alloc);
    try std.testing.expectEqual(@as(u128, 7), ptr_ok.bits);
    const dup_ptr = try evalPtr(&opt_ctx, opt, "null_dup", 32);
    defer dup_ptr.deinit(alloc);
    try std.testing.expectEqual(@as(u128, 11), dup_ptr.bits);

    try std.testing.expectError(error.Trapped, evalInt(&orig_ctx, orig, "const_fail", &.{}));
    try std.testing.expectError(error.Trapped, evalInt(&opt_ctx, opt, "const_fail", &.{}));
    try std.testing.expectError(error.Trapped, evalInt(&orig_ctx, orig, "const_zero_len", &.{}));
    try std.testing.expectError(error.Trapped, evalInt(&opt_ctx, opt, "const_zero_len", &.{}));
    try std.testing.expectError(error.Trapped, evalInt(&orig_ctx, orig, "branch_false_edge", &.{ 5, 5 }));
    try std.testing.expectError(error.Trapped, evalInt(&opt_ctx, opt, "branch_false_edge", &.{ 5, 5 }));
    try std.testing.expectError(error.Trapped, evalInt(&orig_ctx, orig, "merge_check", &.{ 5, 5 }));
    try std.testing.expectError(error.Trapped, evalInt(&opt_ctx, opt, "merge_check", &.{ 5, 5 }));
    try std.testing.expectError(error.Trapped, evalInt(&orig_ctx, orig, "dup_dom", &.{ 5, 5, 1 }));
    try std.testing.expectError(error.Trapped, evalInt(&opt_ctx, opt, "dup_dom", &.{ 5, 5, 1 }));
    try std.testing.expectError(error.Trapped, evalInt(&orig_ctx, orig, "sibling_no_dom", &.{ 5, 5, 1 }));
    try std.testing.expectError(error.Trapped, evalInt(&opt_ctx, opt, "sibling_no_dom", &.{ 5, 5, 1 }));
    try std.testing.expectError(error.Trapped, evalInt(&orig_ctx, orig, "null_const", &.{}));
    try std.testing.expectError(error.Trapped, evalInt(&opt_ctx, opt, "null_const", &.{}));
    try std.testing.expectError(error.Trapped, evalPtr(&orig_ctx, orig, "null_param", 0));
    try std.testing.expectError(error.Trapped, evalPtr(&opt_ctx, opt, "null_param", 0));
    try std.testing.expectError(error.Trapped, evalPtr(&orig_ctx, orig, "null_dup", 0));
    try std.testing.expectError(error.Trapped, evalPtr(&opt_ctx, opt, "null_dup", 0));
}

test "check elimination folds wide constant bounds" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, wide_source);
    try optimizeChecked(module);

    try std.testing.expectEqual(@as(usize, 0), countOp(module.findFunction("const_wide_ok").?, .check_bounds));
    try std.testing.expectEqual(@as(usize, 1), countOp(module.findFunction("const_wide_fail").?, .check_bounds));

    const ok = try interp.evalFunction(alloc, module.findFunction("const_wide_ok").?, &.{});
    defer ok.deinit(alloc);
    try std.testing.expectEqual(@as(u128, 9), ok.bits);
    try std.testing.expectError(
        error.Trapped,
        interp.evalFunction(alloc, module.findFunction("const_wide_fail").?, &.{}),
    );
}

test "eliminateChecks pass is verifiable and idempotent" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, source);
    try verifier.verifyModule(alloc, module);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    const first = try checks.eliminateChecks(temp, module.findFunction("branch_true").?);
    try std.testing.expect(first);
    try verifier.verifyModule(alloc, module);

    const second = try checks.eliminateChecks(temp, module.findFunction("branch_true").?);
    try std.testing.expect(!second);
    try verifier.verifyModule(alloc, module);

    const const_first = try checks.eliminateChecks(temp, module.findFunction("const_ok").?);
    try std.testing.expect(const_first);
    const const_second = try checks.eliminateChecks(temp, module.findFunction("const_ok").?);
    try std.testing.expect(!const_second);
    try verifier.verifyModule(alloc, module);

    const null_first = try checks.eliminateChecks(temp, module.findFunction("null_alloca").?);
    try std.testing.expect(null_first);
    const null_second = try checks.eliminateChecks(temp, module.findFunction("null_alloca").?);
    try std.testing.expect(!null_second);
    try verifier.verifyModule(alloc, module);
}

test "jit compiles eliminated checks with matching results" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var jit_ctx = try ir.Context.init(alloc);
    defer jit_ctx.deinit();

    const orig = try parseModule(&orig_ctx, source);
    const jit_module = try parseModule(&jit_ctx, source);

    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(jit_module, .{ .opt_level = 2 });
    try verifier.verifyModule(alloc, jit_module);

    const const_raw = jit.lookup("const_ok") orelse return error.MissingFunction;
    const const_fn: *const fn () callconv(.c) i64 = @ptrCast(@alignCast(const_raw));
    try std.testing.expectEqual(@as(i64, 7), const_fn());

    const null_raw = jit.lookup("null_alloca") orelse return error.MissingFunction;
    const null_fn: *const fn () callconv(.c) i64 = @ptrCast(@alignCast(null_raw));
    try std.testing.expectEqual(@as(i64, 5), null_fn());

    const global_raw = jit.lookup("null_global") orelse return error.MissingFunction;
    const global_fn: *const fn () callconv(.c) i64 = @ptrCast(@alignCast(global_raw));
    try std.testing.expectEqual(@as(i64, 6), global_fn());

    const branch_raw = jit.lookup("branch_true") orelse return error.MissingFunction;
    const branch_fn: *const fn (i64, i64) callconv(.c) i64 = @ptrCast(@alignCast(branch_raw));
    const branch_args = [_][2]i64{
        .{ 0, 5 },
        .{ 4, 5 },
        .{ -1, 5 },
    };
    for (branch_args) |args| {
        const interpreted = try evalInt(&orig_ctx, orig, "branch_true", &args);
        defer interpreted.deinit(alloc);
        const expected: i64 = @bitCast(@as(u64, @truncate(interpreted.bits)));
        try std.testing.expectEqual(expected, branch_fn(args[0], args[1]));
    }

    const else_raw = jit.lookup("branch_else") orelse return error.MissingFunction;
    const else_fn: *const fn (i64, i64) callconv(.c) i64 = @ptrCast(@alignCast(else_raw));
    for (branch_args) |args| {
        const interpreted = try evalInt(&orig_ctx, orig, "branch_else", &args);
        defer interpreted.deinit(alloc);
        const expected: i64 = @bitCast(@as(u64, @truncate(interpreted.bits)));
        try std.testing.expectEqual(expected, else_fn(args[0], args[1]));
    }
}
