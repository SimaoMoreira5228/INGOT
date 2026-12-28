const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");
const optimize = @import("../../../../src/opt/mod.zig");
const loops_mod = @import("../../../../src/analysis/loops.zig");
const scalar_replace = @import("../../../../src/opt/mem/scalar_replace.zig");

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

fn countBlocksWithPrefix(func: *ir.Function, prefix: []const u8) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        const name = block.name orelse continue;
        if (std.mem.startsWith(u8, name, prefix)) count += 1;
    }
    return count;
}

fn countLoopOpsByHeader(
    temp: std.mem.Allocator,
    func: *ir.Function,
    header_name: []const u8,
    op: ir.Op,
) !usize {
    var loops = try loops_mod.Loops.compute(temp, func);
    defer loops.deinit();
    var count: usize = 0;
    for (loops.loops) |loop| {
        var is_named = false;
        for (func.blocks.items) |block| {
            if (block.id == loop.header_id) {
                if (block.name) |name| {
                    is_named = std.mem.eql(u8, name, header_name);
                }
                break;
            }
        }
        if (!is_named) continue;
        for (loop.blocks) |block_id| {
            for (func.blocks.items) |block| {
                if (block.id != block_id) continue;
                var cur = block.first;
                while (cur) |value| : (cur = value.next) {
                    if (value.op == op) count += 1;
                }
                break;
            }
        }
    }
    return count;
}

fn countAllLoopOps(temp: std.mem.Allocator, func: *ir.Function, op: ir.Op) !usize {
    var loops = try loops_mod.Loops.compute(temp, func);
    defer loops.deinit();
    var count: usize = 0;
    for (loops.loops) |loop| {
        for (loop.blocks) |block_id| {
            for (func.blocks.items) |block| {
                if (block.id != block_id) continue;
                var cur = block.first;
                while (cur) |value| : (cur = value.next) {
                    if (value.op == op) count += 1;
                }
                break;
            }
        }
    }
    return count;
}

fn evalJit1(jit: *jit_mod.Jit, name: []const u8, arg: i64) !i64 {
    const raw = jit.lookup(name) orelse return error.MissingFunction;
    const Fn = *const fn (i64) callconv(.c) i64;
    const compiled: Fn = @ptrCast(@alignCast(raw));
    return compiled(arg);
}

fn evalJit2(jit: *jit_mod.Jit, name: []const u8, a: i64, b: i64) !i64 {
    const raw = jit.lookup(name) orelse return error.MissingFunction;
    const Fn = *const fn (i64, i64) callconv(.c) i64;
    const compiled: Fn = @ptrCast(@alignCast(raw));
    return compiled(a, b);
}

const source =
    \\global @g_sum: i64 = 0
    \\func @sum_global(%n: i64) -> i64 {
    \\entry:
    \\  %gp = global.addr @g_sum
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  store.i64 %gp, %z, align 8
    \\  br loop(%z)
    \\loop(%i: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done
    \\body:
    \\  %old = load.i64 %gp, align 8
    \\  %new = add.i64 %old, %i
    \\  store.i64 %gp, %new, align 8
    \\  %next = add.i64 %i, %one
    \\  br loop(%next)
    \\done:
    \\  %r = load.i64 %gp, align 8
    \\  ret %r
    \\}
    \\func @fib_slots(%n: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i64 2, align 8
    \\  %p0 = ptradd %buf, 0
    \\  %p1 = ptradd %buf, 8
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  store.i64 %p0, %z, align 8
    \\  store.i64 %p1, %one, align 8
    \\  br loop(%z)
    \\loop(%i: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done
    \\body:
    \\  %a = load.i64 %p0, align 8
    \\  %b = load.i64 %p1, align 8
    \\  %next = add.i64 %a, %b
    \\  store.i64 %p0, %b, align 8
    \\  store.i64 %p1, %next, align 8
    \\  %iv2 = add.i64 %i, %one
    \\  br loop(%iv2)
    \\done:
    \\  %res = load.i64 %p1, align 8
    \\  ret %res
    \\}
    \\func @cond_acc(%n: i64, %flag: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i64 1, align 8
    \\  %p = ptradd %buf, 0
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  store.i64 %p, %z, align 8
    \\  %active = icmp.ne.i64 %flag, %z
    \\  br loop(%z)
    \\loop(%i: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done
    \\body:
    \\  %old = load.i64 %p, align 8
    \\  brif %active, then, join
    \\then:
    \\  %new = add.i64 %old, %i
    \\  store.i64 %p, %new, align 8
    \\  br join
    \\join:
    \\  %next = add.i64 %i, %one
    \\  br loop(%next)
    \\done:
    \\  %res = load.i64 %p, align 8
    \\  ret %res
    \\}
    \\func @read_other(%n: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i64 2, align 8
    \\  %p0 = ptradd %buf, 0
    \\  %p1 = ptradd %buf, 8
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  %five = const.i64 5
    \\  store.i64 %p0, %z, align 8
    \\  store.i64 %p1, %five, align 8
    \\  br loop(%z)
    \\loop(%i: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done
    \\body:
    \\  %old = load.i64 %p0, align 8
    \\  %k = load.i64 %p1, align 8
    \\  %new = add.i64 %old, %k
    \\  store.i64 %p0, %new, align 8
    \\  %next = add.i64 %i, %one
    \\  br loop(%next)
    \\done:
    \\  %res = load.i64 %p0, align 8
    \\  ret %res
    \\}
    \\func @nested_slots(%n: i64, %m: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i64 1, align 8
    \\  %p = ptradd %buf, 0
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  store.i64 %p, %z, align 8
    \\  br outer(%z)
    \\outer(%i: i64):
    \\  %oc = icmp.slt.i64 %i, %n
    \\  brif %oc, outer_body, done
    \\outer_body:
    \\  br inner(%z)
    \\inner(%j: i64):
    \\  %ic = icmp.slt.i64 %j, %m
    \\  brif %ic, inner_body, outer_next
    \\inner_body:
    \\  %old = load.i64 %p, align 8
    \\  %new = add.i64 %old, %j
    \\  store.i64 %p, %new, align 8
    \\  %j2 = add.i64 %j, %one
    \\  br inner(%j2)
    \\outer_next:
    \\  %prev = load.i64 %p, align 8
    \\  %added = add.i64 %prev, %i
    \\  store.i64 %p, %added, align 8
    \\  %i2 = add.i64 %i, %one
    \\  br outer(%i2)
    \\done:
    \\  %r = load.i64 %p, align 8
    \\  ret %r
    \\}
    \\func @pointer_acc(%p: ptr, %n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  store.i64 %p, %z, align 8
    \\  br loop(%z)
    \\loop(%i: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done
    \\body:
    \\  %old = load.i64 %p, align 8
    \\  %new = add.i64 %old, %i
    \\  store.i64 %p, %new, align 8
    \\  %next = add.i64 %i, %one
    \\  br loop(%next)
    \\done:
    \\  %r = load.i64 %p, align 8
    \\  ret %r
    \\}
    \\func @alias_conflict(%n: i64, %idx: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i64 4, align 8
    \\  %p0 = ptradd %buf, 0
    \\  %dyn = ptradd %buf, %idx
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  store.i64 %p0, %z, align 8
    \\  br loop(%z)
    \\loop(%i: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done
    \\body:
    \\  %old = load.i64 %p0, align 8
    \\  %new = add.i64 %old, %i
    \\  store.i64 %p0, %new, align 8
    \\  %d = load.i64 %dyn, align 8
    \\  %d2 = add.i64 %d, %one
    \\  store.i64 %dyn, %d2, align 8
    \\  %next = add.i64 %i, %one
    \\  br loop(%next)
    \\done:
    \\  %r = load.i64 %p0, align 8
    \\  ret %r
    \\}
    \\func @helper(%x: i64) -> i64 {
    \\entry:
    \\  %r = add.i64 %x, 1
    \\  ret %r
    \\}
    \\func @call_loop(%n: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i64 1, align 8
    \\  %p = ptradd %buf, 0
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  store.i64 %p, %z, align 8
    \\  br loop(%z)
    \\loop(%i: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done
    \\body:
    \\  %old = load.i64 %p, align 8
    \\  %new = call.i64 @helper(%old)
    \\  store.i64 %p, %new, align 8
    \\  %next = add.i64 %i, %one
    \\  br loop(%next)
    \\done:
    \\  %r = load.i64 %p, align 8
    \\  ret %r
    \\}
;

test "scalar replacement versions loop-carried globals and alloca fields" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, source);
    const opt = try parseModule(&opt_ctx, source);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    const replaced = [_][]const u8{ "sum_global", "fib_slots", "cond_acc", "read_other", "nested_slots" };
    for (replaced) |name| {
        const func = opt.findFunction(name).?;
        try std.testing.expect(try scalar_replace.replaceLoopScalars(temp, func));
        try verifier.verifyModule(alloc, opt);
    }

    const untouched = [_][]const u8{ "pointer_acc", "alias_conflict", "call_loop" };
    for (untouched) |name| {
        const func = opt.findFunction(name).?;
        try std.testing.expect(!try scalar_replace.replaceLoopScalars(temp, func));
        try verifier.verifyModule(alloc, opt);
    }

    const sum = opt.findFunction("sum_global").?;
    try std.testing.expectEqual(@as(usize, 0), try countLoopOpsByHeader(temp, sum, "loop", .load));
    try std.testing.expectEqual(@as(usize, 0), try countLoopOpsByHeader(temp, sum, "loop", .store));
    try std.testing.expectEqual(@as(usize, 1), countBlocksWithPrefix(sum, scalar_replace.exit_prefix));
    try std.testing.expectEqual(@as(usize, 2), sum.findBlock("loop").?.params.items.len);

    const fib = opt.findFunction("fib_slots").?;
    try std.testing.expectEqual(@as(usize, 0), try countLoopOpsByHeader(temp, fib, "loop", .load));
    try std.testing.expectEqual(@as(usize, 0), try countLoopOpsByHeader(temp, fib, "loop", .store));
    try std.testing.expectEqual(@as(usize, 2), countBlocksWithPrefix(fib, scalar_replace.exit_prefix));
    try std.testing.expectEqual(@as(usize, 3), fib.findBlock("loop").?.params.items.len);

    const conditional = opt.findFunction("cond_acc").?;
    try std.testing.expectEqual(@as(usize, 0), try countLoopOpsByHeader(temp, conditional, "loop", .load));
    try std.testing.expectEqual(@as(usize, 0), try countLoopOpsByHeader(temp, conditional, "loop", .store));
    try std.testing.expectEqual(@as(usize, 2), conditional.findBlock("loop").?.params.items.len);

    const read_other = opt.findFunction("read_other").?;
    try std.testing.expectEqual(@as(usize, 1), try countLoopOpsByHeader(temp, read_other, "loop", .load));
    try std.testing.expectEqual(@as(usize, 0), try countLoopOpsByHeader(temp, read_other, "loop", .store));

    const pointer = opt.findFunction("pointer_acc").?;
    try std.testing.expectEqual(@as(usize, 1), try countLoopOpsByHeader(temp, pointer, "loop", .load));
    try std.testing.expectEqual(@as(usize, 1), try countLoopOpsByHeader(temp, pointer, "loop", .store));

    const alias = opt.findFunction("alias_conflict").?;
    try std.testing.expectEqual(@as(usize, 2), try countLoopOpsByHeader(temp, alias, "loop", .load));
    try std.testing.expectEqual(@as(usize, 2), try countLoopOpsByHeader(temp, alias, "loop", .store));

    const nested = opt.findFunction("nested_slots").?;
    try std.testing.expectEqual(@as(usize, 0), try countAllLoopOps(temp, nested, .load));
    try std.testing.expectEqual(@as(usize, 0), try countAllLoopOps(temp, nested, .store));

    const call_loop = opt.findFunction("call_loop").?;
    try std.testing.expectEqual(@as(usize, 1), try countLoopOpsByHeader(temp, call_loop, "loop", .load));
    try std.testing.expectEqual(@as(usize, 1), try countLoopOpsByHeader(temp, call_loop, "loop", .store));

    for (opt.functions.items) |func| {
        try std.testing.expect(!try scalar_replace.replaceLoopScalars(temp, func));
    }
    try verifier.verifyModule(alloc, opt);

    const sum_args = [_][]const i64{ &.{-2}, &.{0}, &.{1}, &.{5}, &.{11} };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "sum_global", &sum_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "fib_slots", &sum_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "read_other", &sum_args);

    const cond_args = [_][]const i64{
        &.{ 0, 0 },
        &.{ 0, 1 },
        &.{ 5, 0 },
        &.{ 5, 1 },
        &.{ 8, -2 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "cond_acc", &cond_args);

    const nested_args = [_][]const i64{
        &.{ 0, 0 },
        &.{ 0, 4 },
        &.{ 4, 0 },
        &.{ 3, 4 },
        &.{ 4, 5 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "nested_slots", &nested_args);

    const call_args = [_][]const i64{ &.{0}, &.{3}, &.{6} };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "call_loop", &call_args);

    const alias_args = [_][]const i64{
        &.{ 0, 0 },
        &.{ 4, 0 },
        &.{ 4, 8 },
        &.{ 3, 16 },
        &.{ 2, 24 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "alias_conflict", &alias_args);
}

test "scalar replacement is gated to O2 and matches interpreter and jit" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    const orig = try parseModule(&orig_ctx, source);

    var o1_ctx = try ir.Context.init(alloc);
    defer o1_ctx.deinit();
    const o1 = try parseModule(&o1_ctx, source);
    try optimizeChecked(o1, 1);

    var o1_arena = std.heap.ArenaAllocator.init(alloc);
    defer o1_arena.deinit();
    const o1_temp = o1_arena.allocator();
    const o1_sum = o1.findFunction("sum_global").?;
    try std.testing.expectEqual(@as(usize, 0), countBlocksWithPrefix(o1_sum, scalar_replace.exit_prefix));
    try std.testing.expect((try countAllLoopOps(o1_temp, o1_sum, .load)) > 0);
    try std.testing.expect((try countAllLoopOps(o1_temp, o1_sum, .store)) > 0);

    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const opt = try parseModule(&opt_ctx, source);
    try optimizeChecked(opt, 2);

    var opt_arena = std.heap.ArenaAllocator.init(alloc);
    defer opt_arena.deinit();
    const opt_temp = opt_arena.allocator();
    const opt_sum = opt.findFunction("sum_global").?;
    try std.testing.expectEqual(@as(usize, 0), try countAllLoopOps(opt_temp, opt_sum, .load));
    try std.testing.expectEqual(@as(usize, 0), try countAllLoopOps(opt_temp, opt_sum, .store));

    const opt_fib = opt.findFunction("fib_slots").?;
    try std.testing.expectEqual(@as(usize, 0), try countAllLoopOps(opt_temp, opt_fib, .load));
    try std.testing.expectEqual(@as(usize, 0), try countAllLoopOps(opt_temp, opt_fib, .store));

    const opt_nested = opt.findFunction("nested_slots").?;
    try std.testing.expectEqual(@as(usize, 0), try countAllLoopOps(opt_temp, opt_nested, .load));
    try std.testing.expectEqual(@as(usize, 0), try countAllLoopOps(opt_temp, opt_nested, .store));

    const opt_pointer = opt.findFunction("pointer_acc").?;
    try std.testing.expect((try countAllLoopOps(opt_temp, opt_pointer, .load)) > 0);
    try std.testing.expect((try countAllLoopOps(opt_temp, opt_pointer, .store)) > 0);

    const sum_args = [_][]const i64{ &.{-2}, &.{0}, &.{1}, &.{5}, &.{11} };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "sum_global", &sum_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "fib_slots", &sum_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "read_other", &sum_args);

    const cond_args = [_][]const i64{
        &.{ 0, 0 },
        &.{ 0, 1 },
        &.{ 5, 0 },
        &.{ 5, 1 },
        &.{ 8, -2 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "cond_acc", &cond_args);

    const nested_args = [_][]const i64{
        &.{ 0, 0 },
        &.{ 0, 4 },
        &.{ 4, 0 },
        &.{ 3, 4 },
        &.{ 4, 5 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "nested_slots", &nested_args);

    const call_args = [_][]const i64{ &.{0}, &.{3}, &.{6} };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "call_loop", &call_args);

    const alias_args = [_][]const i64{
        &.{ 0, 0 },
        &.{ 4, 0 },
        &.{ 4, 8 },
        &.{ 3, 16 },
        &.{ 2, 24 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "alias_conflict", &alias_args);

    var jit_ctx = try ir.Context.init(alloc);
    defer jit_ctx.deinit();
    const jit_module = try parseModule(&jit_ctx, source);
    try optimizeChecked(jit_module, 2);

    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(jit_module, .{ .opt_level = 0 });

    for ([_]i64{ -2, 0, 1, 5, 11 }) |arg| {
        const expected_sum = try evalInt(&orig_ctx, orig, "sum_global", &.{arg});
        defer expected_sum.deinit(alloc);
        const sum_bits: i64 = @bitCast(@as(u64, @truncate(expected_sum.bits)));
        try std.testing.expectEqual(sum_bits, try evalJit1(&jit, "sum_global", arg));

        const expected_fib = try evalInt(&orig_ctx, orig, "fib_slots", &.{arg});
        defer expected_fib.deinit(alloc);
        const fib_bits: i64 = @bitCast(@as(u64, @truncate(expected_fib.bits)));
        try std.testing.expectEqual(fib_bits, try evalJit1(&jit, "fib_slots", arg));

        const expected_read = try evalInt(&orig_ctx, orig, "read_other", &.{arg});
        defer expected_read.deinit(alloc);
        const read_bits: i64 = @bitCast(@as(u64, @truncate(expected_read.bits)));
        try std.testing.expectEqual(read_bits, try evalJit1(&jit, "read_other", arg));
    }

    for ([_]i64{ 0, 1, 5, 8 }) |n| {
        for ([_]i64{ 0, 1, -2 }) |flag| {
            const expected_cond = try evalInt(&orig_ctx, orig, "cond_acc", &.{ n, flag });
            defer expected_cond.deinit(alloc);
            const cond_bits: i64 = @bitCast(@as(u64, @truncate(expected_cond.bits)));
            try std.testing.expectEqual(cond_bits, try evalJit2(&jit, "cond_acc", n, flag));
        }
    }

    for ([_]i64{ 0, 4 }) |n| {
        for ([_]i64{ 0, 4 }) |m| {
            const expected_nested = try evalInt(&orig_ctx, orig, "nested_slots", &.{ n, m });
            defer expected_nested.deinit(alloc);
            const nested_bits: i64 = @bitCast(@as(u64, @truncate(expected_nested.bits)));
            try std.testing.expectEqual(nested_bits, try evalJit2(&jit, "nested_slots", n, m));
        }
    }

    for ([_]i64{ 0, 3, 6 }) |n| {
        const expected_call = try evalInt(&orig_ctx, orig, "call_loop", &.{n});
        defer expected_call.deinit(alloc);
        const call_bits: i64 = @bitCast(@as(u64, @truncate(expected_call.bits)));
        try std.testing.expectEqual(call_bits, try evalJit1(&jit, "call_loop", n));
    }
}

test "a vector updated in a loop stays in a register despite an assumption inside it" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const module = try text.parseModule(std.testing.allocator, &ctx,
        \\module @m {
        \\func @f(%input: ptr, %n: i64, %ok: i1) -> void {
        \\entry:
        \\  %four = const.i64 4
        \\  %acc = alloca.i64 %four, align 16
        \\  %zero = const.i64 0
        \\  %start = splat.v2xi64 %zero
        \\  store.v2xi64 %acc, %start, align 16
        \\  br head(%zero)
        \\head(%i: i64):
        \\  %more = icmp.ult.i64 %i, %n
        \\  brif %more, body, done
        \\body:
        \\  brif %ok, work, never
        \\never:
        \\  unreachable
        \\work:
        \\  %held = load.v2xi64 %acc, align 16
        \\  %next = load.v2xi64 %input, align 1
        \\  %sum = add.v2xi64 %held, %next
        \\  store.v2xi64 %acc, %sum, align 16
        \\  %one = const.i64 1
        \\  %j = add.i64 %i, %one
        \\  br head(%j)
        \\done:
        \\  call.void @consume(%acc)
        \\  ret
        \\}
        \\}
    );
    try verifier.verifyModule(std.testing.allocator, module);
    try optimize.optimizeModule(std.testing.allocator, module, 2);
    try verifier.verifyModule(std.testing.allocator, module);

    const func = module.findFunction("f").?;
    var loops = try loops_mod.Loops.compute(std.testing.allocator, func);
    defer loops.deinit();
    try std.testing.expect(loops.loops.len > 0);
    for (func.blocks.items) |block| {
        for (loops.loops) |*loop| {
            if (!loops_mod.contains(loop, block.id)) continue;
            var next = block.first;
            while (next) |value| : (next = value.next) {
                try std.testing.expect(value.op != .store);
            }
        }
    }
}
