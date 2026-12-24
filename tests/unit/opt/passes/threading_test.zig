const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");
const optimize = @import("../../../../src/opt/mod.zig");
const threading = @import("../../../../src/opt/passes/threading.zig");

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
    }
}

const source =
    \\func @if_chain(%flag: i64, %x: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.ne.i64 %flag, %z
    \\  brif %c, then, else
    \\then:
    \\  br target(%x)
    \\else:
    \\  br other(%x)
    \\target(%v: i64):
    \\  %r = add.i64 %v, 1
    \\  ret %r
    \\other(%v2: i64):
    \\  %r2 = add.i64 %v2, 2
    \\  ret %r2
    \\}
    \\
    \\func @nested_chain(%x: i64) -> i64 {
    \\entry:
    \\  br a
    \\a:
    \\  br b
    \\b:
    \\  br c(%x)
    \\c(%v: i64):
    \\  ret %v
    \\}
    \\
    \\func @param_map(%x: i64, %y: i64, %flag: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.ne.i64 %flag, %z
    \\  brif %c, swap(%x, %y), keep(%y, %x)
    \\swap(%a: i64, %b: i64):
    \\  br target(%b, %a)
    \\keep(%a2: i64, %b2: i64):
    \\  br target(%b2, %a2)
    \\target(%p: i64, %q: i64):
    \\  %r = sub.i64 %p, %q
    \\  ret %r
    \\}
    \\
    \\func @same_edge(%x: i64, %y: i64, %flag: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.ne.i64 %flag, %z
    \\  brif %c, mid(%x), mid(%y)
    \\mid(%v: i64):
    \\  br target(%v)
    \\target(%p: i64):
    \\  ret %p
    \\}
    \\
    \\func @keep_loop(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.sgt.i64 %n, %z
    \\  brif %c, loop(%n, %z), done(%z)
    \\loop(%i: i64, %acc: i64):
    \\  %acc2 = add.i64 %acc, %i
    \\  %one = const.i64 1
    \\  %i2 = sub.i64 %i, %one
    \\  %more = icmp.sgt.i64 %i2, %z
    \\  brif %more, loop(%i2, %acc2), done(%acc2)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\
    \\func @keep_body(%x: i64) -> i64 {
    \\entry:
    \\  br mid
    \\mid:
    \\  %a = add.i64 %x, 1
    \\  br done(%a)
    \\done(%v: i64):
    \\  ret %v
    \\}
    \\
    \\func @self_loop(%x: i64) -> i64 {
    \\entry:
    \\  br loop
    \\loop:
    \\  br loop
    \\}
    \\
    \\func @param_escape(%x: i64, %flag: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.ne.i64 %flag, %z
    \\  brif %c, mid(%x), out(%x)
    \\mid(%v: i64):
    \\  br target
    \\target:
    \\  %r = add.i64 %v, 1
    \\  ret %r
    \\out(%w: i64):
    \\  ret %w
    \\}
    \\
    \\func @param_escape_multi(%x: i64, %y: i64, %flag: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.ne.i64 %flag, %z
    \\  brif %c, mid(%x), mid(%y)
    \\mid(%v: i64):
    \\  br target
    \\target:
    \\  %r = add.i64 %v, 1
    \\  ret %r
    \\}
    \\
    \\func @jit_chain(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %c = icmp.sgt.i64 %x, %y
    \\  brif %c, then, else
    \\then:
    \\  br target(%x)
    \\else:
    \\  br target(%y)
    \\target(%v: i64):
    \\  %r = mul.i64 %v, 3
    \\  ret %r
    \\}
;

test "jump threading removes trivial chains and preserves semantics" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, source);
    const opt = try parseModule(&opt_ctx, source);
    try optimizeChecked(opt);

    const if_chain = opt.findFunction("if_chain").?;
    try std.testing.expectEqual(@as(usize, 3), if_chain.blocks.items.len);
    try std.testing.expect(if_chain.findBlock("then") == null);
    try std.testing.expect(if_chain.findBlock("else") == null);

    const nested = opt.findFunction("nested_chain").?;
    try std.testing.expectEqual(@as(usize, 2), nested.blocks.items.len);
    try std.testing.expect(nested.findBlock("a") == null);
    try std.testing.expect(nested.findBlock("b") == null);

    const param_map = opt.findFunction("param_map").?;
    try std.testing.expectEqual(@as(usize, 2), param_map.blocks.items.len);
    try std.testing.expect(param_map.findBlock("swap") == null);
    try std.testing.expect(param_map.findBlock("keep") == null);

    const same_edge = opt.findFunction("same_edge").?;
    try std.testing.expectEqual(@as(usize, 2), same_edge.blocks.items.len);
    try std.testing.expect(same_edge.findBlock("mid") == null);

    const param_escape = opt.findFunction("param_escape").?;
    try std.testing.expectEqual(@as(usize, 3), param_escape.blocks.items.len);
    try std.testing.expect(param_escape.findBlock("mid") == null);

    const param_escape_multi = opt.findFunction("param_escape_multi").?;
    try std.testing.expect(param_escape_multi.findBlock("mid") == null);

    const loop = opt.findFunction("keep_loop").?;
    try std.testing.expect(loop.findBlock("loop") != null);
    try std.testing.expectEqual(@as(usize, 3), loop.blocks.items.len);

    const body = opt.findFunction("keep_body").?;
    try std.testing.expect(body.findBlock("mid") != null);

    const self_loop = opt.findFunction("self_loop").?;
    try std.testing.expect(self_loop.findBlock("loop") != null);

    const chain_args = [_][]const i64{
        &.{ 1, 5 },
        &.{ 0, 5 },
        &.{ 1, -3 },
        &.{ 0, 0 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "if_chain", &chain_args);

    const nested_args = [_][]const i64{
        &.{0},
        &.{42},
        &.{-7},
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "nested_chain", &nested_args);

    const map_args = [_][]const i64{
        &.{ 10, 4, 1 },
        &.{ 10, 4, 0 },
        &.{ -2, 7, 1 },
        &.{ -2, 7, 0 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "param_map", &map_args);

    const edge_args = [_][]const i64{
        &.{ 9, 3, 1 },
        &.{ 9, 3, 0 },
        &.{ -1, 4, 1 },
        &.{ -1, 4, 0 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "same_edge", &edge_args);

    const loop_args = [_][]const i64{
        &.{0},
        &.{1},
        &.{6},
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "keep_loop", &loop_args);

    const body_args = [_][]const i64{
        &.{3},
        &.{-4},
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "keep_body", &body_args);

    const escape_args = [_][]const i64{
        &.{ 10, 1 },
        &.{ 10, 0 },
        &.{ -5, 1 },
        &.{ -5, 0 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "param_escape", &escape_args);

    const escape_multi_args = [_][]const i64{
        &.{ 10, 20, 1 },
        &.{ 10, 20, 0 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "param_escape_multi", &escape_multi_args);
}

test "threadJumps pass is verifiable and idempotent" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, source);
    try verifier.verifyModule(alloc, module);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    const if_chain = module.findFunction("if_chain").?;
    const first = try threading.threadJumps(temp, if_chain);
    try std.testing.expect(first);
    try verifier.verifyModule(alloc, module);

    const second = try threading.threadJumps(temp, if_chain);
    try std.testing.expect(!second);
    try verifier.verifyModule(alloc, module);

    const nested = module.findFunction("nested_chain").?;
    const nested_changed = try threading.threadJumps(temp, nested);
    try std.testing.expect(nested_changed);
    try std.testing.expectEqual(@as(usize, 2), nested.blocks.items.len);
    try verifier.verifyModule(alloc, module);

    const escape = module.findFunction("param_escape").?;
    const escape_changed = try threading.threadJumps(temp, escape);
    try std.testing.expect(escape_changed);
    try std.testing.expect(escape.findBlock("mid") == null);
    try verifier.verifyModule(alloc, module);

    const escape_multi = module.findFunction("param_escape_multi").?;
    const multi_changed = try threading.threadJumps(temp, escape_multi);
    try std.testing.expect(!multi_changed);
    try verifier.verifyModule(alloc, module);
}

test "threadJumps skips entry blocks with backedges" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const entry_source =
        \\func @entry_loop(%x: i64) -> i64 {
        \\entry:
        \\  br body
        \\body:
        \\  br entry
        \\}
    ;
    const module = try parseModule(&ctx, entry_source);
    try verifier.verifyModule(alloc, module);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    const func = module.findFunction("entry_loop").?;
    const changed = try threading.threadJumps(temp, func);
    try std.testing.expect(!changed);
    try std.testing.expectEqual(@as(usize, 2), func.blocks.items.len);
    try verifier.verifyModule(alloc, module);
}

test "jit compiles threaded branches with matching results" {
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

    const raw = jit.lookup("jit_chain") orelse return error.MissingFunction;
    const jit_fn: *const fn (i64, i64) callconv(.c) i64 = @ptrCast(@alignCast(raw));
    const arg_sets = [_][2]i64{
        .{ 5, 2 },
        .{ 2, 5 },
        .{ 0, 0 },
        .{ -3, -8 },
    };
    for (arg_sets) |args| {
        const interpreted = try evalInt(&orig_ctx, orig, "jit_chain", &args);
        defer interpreted.deinit(alloc);
        const expected: i64 = @bitCast(@as(u64, @truncate(interpreted.bits)));
        try std.testing.expectEqual(expected, jit_fn(args[0], args[1]));
    }
}

const phi_source =
    \\func @choose(%c: i1, %x: i64) -> i64 {
    \\entry:
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  brif %c, left, join(%zero)
    \\left:
    \\  br join(%x)
    \\join(%v: i64):
    \\  %cond = icmp.ne.i64 %v, %zero
    \\  brif %cond, yes, no
    \\yes:
    \\  ret %one
    \\no:
    \\  ret %zero
    \\}
    \\
;

test "threading splits single-parameter branch joins into predecessors" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, phi_source);
    const opt = try parseModule(&opt_ctx, phi_source);
    try verifier.verifyModule(alloc, opt);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();
    const func = opt.findFunction("choose").?;
    try std.testing.expect(try threading.threadJumps(temp, func));
    try verifier.verifyModule(alloc, opt);
    for (func.blocks.items) |block| {
        try std.testing.expectEqual(@as(usize, 0), block.params.items.len);
    }
    try std.testing.expect(func.findBlock("join") == null);

    const i64_ty = try orig_ctx.typeInt(64);
    const i1_ty = try orig_ctx.typeInt(1);
    const opt_i64_ty = try opt_ctx.typeInt(64);
    const opt_i1_ty = try opt_ctx.typeInt(1);
    for ([_]i64{ 0, 1, -1, 42 }) |x| {
        for ([_]u8{ 0, 1 }) |c| {
            const args_orig = [_]interp.Result{
                .{ .ty = i1_ty, .bits = c },
                .{ .ty = i64_ty, .bits = @as(u64, @bitCast(x)) },
            };
            const args_opt = [_]interp.Result{
                .{ .ty = opt_i1_ty, .bits = c },
                .{ .ty = opt_i64_ty, .bits = @as(u64, @bitCast(x)) },
            };
            const before = try interp.evalFunction(alloc, orig.findFunction("choose").?, &args_orig);
            defer before.deinit(alloc);
            const after = try interp.evalFunction(alloc, func, &args_opt);
            defer after.deinit(alloc);
            try std.testing.expectEqual(before.poison, after.poison);
            try std.testing.expectEqual(before.bits, after.bits);
        }
    }
}
