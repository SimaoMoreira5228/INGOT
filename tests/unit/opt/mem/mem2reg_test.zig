const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const binary = @import("../../../../src/ir/binary/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const optimize = @import("../../../../src/opt/mod.zig");
const mem2reg = @import("../../../../src/opt/mem/mem2reg.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");

const alloc = std.testing.allocator;

fn parseModule(ctx: *ir.Context, source: []const u8) !*ir.Module {
    return text.parseModule(alloc, ctx, source);
}

fn optimizeChecked(module: *ir.Module) !void {
    try verifier.verifyModule(alloc, module);
    try optimize.optimizeModule(alloc, module, 1);
    try verifier.verifyModule(alloc, module);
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

fn expectNoMemoryOps(func: *ir.Function) !void {
    try std.testing.expectEqual(@as(usize, 0), countOp(func, .alloca));
    try std.testing.expectEqual(@as(usize, 0), countOp(func, .load));
    try std.testing.expectEqual(@as(usize, 0), countOp(func, .store));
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

fn expectSameIntCalls(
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

fn lookup(comptime Fn: type, jit: *jit_mod.Jit, name: []const u8) !Fn {
    const raw = jit.lookup(name) orelse return error.MissingFunction;
    return @ptrCast(@alignCast(raw));
}

const single_source =
    \\func @single(%x: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i64, align 8
    \\  %a = add.i64 %x, 1
    \\  store.i64 %slot, %a, align 8
    \\  %v = load.i64 %slot, align 8
    \\  %r = mul.i64 %v, 2
    \\  ret %r
    \\}
;

test "mem2reg promotes single block local to ssa" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, single_source);
    const opt = try parseModule(&opt_ctx, single_source);
    const func = opt.findFunction("single").?;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    const changed = try mem2reg.promoteScalarAllocas(temp, func);
    try std.testing.expect(changed);
    try verifier.verifyModule(alloc, opt);
    try expectNoMemoryOps(func);

    const arg_sets = [_][]const i64{
        &.{0},
        &.{5},
        &.{-3},
    };
    try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "single", &arg_sets);

    var pipeline_ctx = try ir.Context.init(alloc);
    defer pipeline_ctx.deinit();
    const pipeline = try parseModule(&pipeline_ctx, single_source);
    try optimizeChecked(pipeline);
    try expectNoMemoryOps(pipeline.findFunction("single").?);
    try expectSameIntCalls(&orig_ctx, orig, &pipeline_ctx, pipeline, "single", &arg_sets);
}

const diamond_source =
    \\func @diamond(%flag: i64, %x: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i64, align 8
    \\  %z = const.i64 0
    \\  %c = icmp.ne.i64 %flag, %z
    \\  brif %c, then, else
    \\then:
    \\  %a = add.i64 %x, 10
    \\  store.i64 %slot, %a, align 8
    \\  br join
    \\else:
    \\  br join
    \\join:
    \\  %v = load.i64 %slot, align 8
    \\  ret %v
    \\}
    \\func @diamond_both(%flag: i64, %x: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i64, align 8
    \\  %z = const.i64 0
    \\  %c = icmp.ne.i64 %flag, %z
    \\  brif %c, then, else
    \\then:
    \\  %a = add.i64 %x, 1
    \\  store.i64 %slot, %a, align 8
    \\  br join
    \\else:
    \\  %b = add.i64 %x, 2
    \\  store.i64 %slot, %b, align 8
    \\  br join
    \\join:
    \\  %v = load.i64 %slot, align 8
    \\  ret %v
    \\}
;

test "mem2reg promotes diamond branch with block param" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, diamond_source);
    const opt = try parseModule(&opt_ctx, diamond_source);
    try optimizeChecked(opt);

    const diamond = opt.findFunction("diamond").?;
    try expectNoMemoryOps(diamond);
    const join = diamond.findBlock("join").?;
    try std.testing.expectEqual(@as(usize, 1), join.params.items.len);
    try std.testing.expect(join.params.items[0].ty.isInt());
    try std.testing.expectEqual(@as(u32, 64), join.params.items[0].ty.bits);

    const diamond_both = opt.findFunction("diamond_both").?;
    try expectNoMemoryOps(diamond_both);
    const join_both = diamond_both.findBlock("join").?;
    try std.testing.expectEqual(@as(usize, 1), join_both.params.items.len);

    const arg_sets = [_][]const i64{
        &.{ 0, 7 },
        &.{ 1, 7 },
        &.{ 0, -4 },
        &.{ 1, 0 },
    };
    try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "diamond", &arg_sets);
    try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "diamond_both", &arg_sets);
}

const loop_source =
    \\func @sum(%n: i64) -> i64 {
    \\entry:
    \\  %i = alloca.i64, align 8
    \\  %acc = alloca.i64, align 8
    \\  %z = const.i64 0
    \\  store.i64 %i, %z, align 8
    \\  store.i64 %acc, %z, align 8
    \\  br loop
    \\loop:
    \\  %iv = load.i64 %i, align 8
    \\  %av = load.i64 %acc, align 8
    \\  %cond = icmp.slt.i64 %iv, %n
    \\  brif %cond, body, done
    \\body:
    \\  %av2 = add.i64 %av, %iv
    \\  %iv2 = add.i64 %iv, 1
    \\  store.i64 %acc, %av2, align 8
    \\  store.i64 %i, %iv2, align 8
    \\  br loop
    \\done:
    \\  %res = load.i64 %acc, align 8
    \\  ret %res
    \\}
    \\func @fib(%n: i64) -> i64 {
    \\entry:
    \\  %a = alloca.i64, align 8
    \\  %b = alloca.i64, align 8
    \\  %i = alloca.i64, align 8
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  store.i64 %a, %zero, align 8
    \\  store.i64 %b, %one, align 8
    \\  store.i64 %i, %zero, align 8
    \\  br loop
    \\loop:
    \\  %iv = load.i64 %i, align 8
    \\  %cond = icmp.slt.i64 %iv, %n
    \\  brif %cond, body, done
    \\body:
    \\  %av = load.i64 %a, align 8
    \\  %bv = load.i64 %b, align 8
    \\  %next = add.i64 %av, %bv
    \\  store.i64 %a, %bv, align 8
    \\  store.i64 %b, %next, align 8
    \\  %iv2 = add.i64 %iv, %one
    \\  store.i64 %i, %iv2, align 8
    \\  br loop
    \\done:
    \\  %res = load.i64 %a, align 8
    \\  ret %res
    \\}
;

test "mem2reg promotes loop carried locals to block params" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, loop_source);
    const opt = try parseModule(&opt_ctx, loop_source);
    try optimizeChecked(opt);

    const sum = opt.findFunction("sum").?;
    try expectNoMemoryOps(sum);
    const sum_loop = sum.findBlock("loop").?;
    try std.testing.expectEqual(@as(usize, 2), sum_loop.params.items.len);

    const fib = opt.findFunction("fib").?;
    try expectNoMemoryOps(fib);
    const fib_loop = fib.findBlock("loop").?;
    try std.testing.expectEqual(@as(usize, 3), fib_loop.params.items.len);

    const sum_args = [_][]const i64{
        &.{0},
        &.{1},
        &.{5},
        &.{10},
    };
    try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "sum", &sum_args);

    const fib_args = [_][]const i64{
        &.{0},
        &.{1},
        &.{2},
        &.{3},
        &.{10},
        &.{15},
    };
    try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "fib", &fib_args);

    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(opt, .{ .opt_level = 1 });

    const Fn = *const fn (i64) callconv(.c) i64;
    const sum_fn = try lookup(Fn, &jit, "sum");
    const fib_fn = try lookup(Fn, &jit, "fib");

    for ([_]i64{ 0, 1, 5, 10 }) |n| {
        const expected_result = try evalInt(&orig_ctx, orig, "sum", &.{n});
        defer expected_result.deinit(alloc);
        const expected: i64 = @bitCast(@as(u64, @truncate(expected_result.bits)));
        try std.testing.expectEqual(expected, sum_fn(n));
    }

    for ([_]i64{ 0, 1, 2, 3, 10, 15 }) |n| {
        const expected_result = try evalInt(&orig_ctx, orig, "fib", &.{n});
        defer expected_result.deinit(alloc);
        const expected: i64 = @bitCast(@as(u64, @truncate(expected_result.bits)));
        try std.testing.expectEqual(expected, fib_fn(n));
    }
}

const multi_source =
    \\func @multi(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %a = alloca.i64, align 8
    \\  %b = alloca.i64, align 8
    \\  %z = load.i64 %a, align 8
    \\  store.i64 %a, %x, align 8
    \\  store.i64 %a, %y, align 8
    \\  %va = load.i64 %a, align 8
    \\  store.i64 %b, %va, align 8
    \\  %vb = load.i64 %b, align 8
    \\  %r = add.i64 %vb, %z
    \\  ret %r
    \\}
    \\func @nested(%n: i64, %m: i64) -> i64 {
    \\entry:
    \\  %i = alloca.i64, align 8
    \\  %j = alloca.i64, align 8
    \\  %acc = alloca.i64, align 8
    \\  %z = const.i64 0
    \\  store.i64 %i, %z, align 8
    \\  store.i64 %acc, %z, align 8
    \\  br outer
    \\outer:
    \\  %iv = load.i64 %i, align 8
    \\  %oc = icmp.slt.i64 %iv, %n
    \\  brif %oc, outer_body, done
    \\outer_body:
    \\  store.i64 %j, %z, align 8
    \\  br inner
    \\inner:
    \\  %jv = load.i64 %j, align 8
    \\  %ic = icmp.slt.i64 %jv, %m
    \\  brif %ic, inner_body, outer_next
    \\inner_body:
    \\  %av = load.i64 %acc, align 8
    \\  %av2 = add.i64 %av, %iv
    \\  store.i64 %acc, %av2, align 8
    \\  %jv2 = add.i64 %jv, 1
    \\  store.i64 %j, %jv2, align 8
    \\  br inner
    \\outer_next:
    \\  %iv2 = add.i64 %iv, 1
    \\  store.i64 %i, %iv2, align 8
    \\  br outer
    \\done:
    \\  %r = load.i64 %acc, align 8
    \\  ret %r
    \\}
;

test "mem2reg handles multiple locals nested loops and cross local stores" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, multi_source);
    const opt = try parseModule(&opt_ctx, multi_source);
    try optimizeChecked(opt);

    const multi = opt.findFunction("multi").?;
    try expectNoMemoryOps(multi);
    const nested = opt.findFunction("nested").?;
    try expectNoMemoryOps(nested);

    var param_total: usize = 0;
    for (nested.blocks.items) |block| {
        param_total += block.params.items.len;
    }
    try std.testing.expect(param_total >= 3);

    const multi_args = [_][]const i64{
        &.{ 0, 0 },
        &.{ 3, 7 },
        &.{ -2, 5 },
    };
    try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "multi", &multi_args);

    const nested_args = [_][]const i64{
        &.{ 0, 3 },
        &.{ 1, 4 },
        &.{ 5, 3 },
        &.{ 4, 0 },
        &.{ 6, 2 },
    };
    try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "nested", &nested_args);
}

const escape_source =
    \\global @gptr: ptr
    \\func @sink(%p: ptr, %v: i64) -> void {
    \\entry:
    \\  %s = secret add.i64 %v, %v
    \\  store.i64 %p, %s, align 8
    \\  ret
    \\}
    \\func @escape_call(%x: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i64, align 8
    \\  store.i64 %slot, %x, align 8
    \\  call.void @sink(%slot, %x)
    \\  %v = load.i64 %slot, align 8
    \\  ret %v
    \\}
    \\func @escape_ptradd(%x: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i32 2, align 4
    \\  %off = const.i64 0
    \\  %p = ptradd %buf, %off
    \\  store.i32 %p, 7, align 4
    \\  %v = load.i32 %p, align 4
    \\  %r = sext.i64 %v
    \\  ret %r
    \\}
    \\func @escape_store_ptr(%x: i64) -> void {
    \\entry:
    \\  %slot = alloca.i64, align 8
    \\  store.i64 %slot, %x, align 8
    \\  %g = global.addr @gptr
    \\  store.ptr %g, %slot, align 8
    \\  ret
    \\}
    \\func @volatile_local(%x: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i64, align 8
    \\  store.i64 %slot, %x, align 8, volatile
    \\  %v = load.i64 %slot, align 8, volatile
    \\  ret %v
    \\}
    \\func @wrong_type(%x: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i32, align 4
    \\  store.i64 %slot, %x, align 8
    \\  %v = load.i64 %slot, align 8
    \\  ret %v
    \\}
    \\func @dynamic_count(%n: i64, %x: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i64 %n, align 8
    \\  store.i64 %slot, %x, align 8
    \\  %v = load.i64 %slot, align 8
    \\  ret %v
    \\}
    \\func @too_small(%x: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i8 4, align 8
    \\  store.i64 %slot, %x, align 8
    \\  %v = load.i64 %slot, align 8
    \\  ret %v
    \\}
    \\func @mixed_access(%x: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i8 8, align 8
    \\  store.i64 %slot, %x, align 8
    \\  %v = load.i32 %slot, align 4
    \\  %e = sext.i64 %v
    \\  ret %e
    \\}
    \\func @misaligned(%x: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i8 8, align 4
    \\  store.i64 %slot, %x, align 8
    \\  %v = load.i64 %slot, align 8
    \\  ret %v
    \\}
;

test "mem2reg leaves escaping volatile and incompatible allocas untouched" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, escape_source);
    const opt = try parseModule(&opt_ctx, escape_source);
    try optimizeChecked(opt);

    const untouched = [_][]const u8{
        "escape_call",
        "escape_store_ptr",
        "volatile_local",
        "wrong_type",
        "dynamic_count",
        "too_small",
    };
    for (untouched) |name| {
        const func = opt.findFunction(name).?;
        try std.testing.expectEqual(@as(usize, 1), countOp(func, .alloca));
    }
    try std.testing.expectEqual(@as(usize, 0), countOp(opt.findFunction("misaligned").?, .alloca));
    try std.testing.expectEqual(@as(usize, 0), countOp(opt.findFunction("mixed_access").?, .alloca));
    try std.testing.expectEqual(@as(usize, 0), countOp(opt.findFunction("escape_ptradd").?, .alloca));

    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("escape_call").?, .load));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("escape_call").?, .store));
    try std.testing.expectEqual(@as(usize, 0), countOp(opt.findFunction("escape_ptradd").?, .load));
    try std.testing.expectEqual(@as(usize, 0), countOp(opt.findFunction("escape_ptradd").?, .store));
    try std.testing.expectEqual(@as(usize, 2), countOp(opt.findFunction("escape_store_ptr").?, .store));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("volatile_local").?, .load));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("volatile_local").?, .store));

    const call_args = [_][]const i64{
        &.{5},
        &.{-2},
    };
    try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "escape_call", &call_args);
    try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "escape_ptradd", &call_args);
    try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "volatile_local", &call_args);
    try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "mixed_access", &call_args);
}

const scalar_source =
    \\func @byte_i32(%x: i32) -> i32 {
    \\entry:
    \\  %slot = alloca.i8 4, align 4
    \\  store.i32 %slot, %x, align 4
    \\  %v = load.i32 %slot, align 4
    \\  ret %v
    \\}
    \\func @byte_i64(%x: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i8 8, align 8
    \\  store.i64 %slot, %x, align 8
    \\  %v = load.i64 %slot, align 8
    \\  ret %v
    \\}
    \\func @byte_f64(%x: f64) -> f64 {
    \\entry:
    \\  %slot = alloca.i8 8, align 8
    \\  store.f64 %slot, %x, align 8
    \\  %v = load.f64 %slot, align 8
    \\  ret %v
    \\}
    \\func @byte_ptr(%p: ptr) -> ptr {
    \\entry:
    \\  %slot = alloca.i8 8, align 8
    \\  store.ptr %slot, %p, align 8
    \\  %v = load.ptr %slot, align 8
    \\  ret %v
    \\}
    \\func @typed_i32(%x: i32) -> i32 {
    \\entry:
    \\  %slot = alloca.i32, align 4
    \\  store.i32 %slot, %x, align 4
    \\  %v = load.i32 %slot, align 4
    \\  ret %v
    \\}
    \\func @typed_bf16(%x: bf16) -> bf16 {
    \\entry:
    \\  %slot = alloca.bf16, align 2
    \\  store.bf16 %slot, %x, align 2
    \\  %v = load.bf16 %slot, align 2
    \\  ret %v
    \\}
    \\func @typed_ref(%r: ref) -> ref {
    \\entry:
    \\  %slot = alloca.ref, align 8
    \\  store.ref %slot, %r, align 8
    \\  %v = load.ref %slot, align 8
    \\  ret %v
    \\}
;

fn expectSameUnaryValue(
    orig: *ir.Module,
    opt: *ir.Module,
    name: []const u8,
    orig_input: interp.Result,
    opt_input: interp.Result,
) !void {
    const orig_func = orig.findFunction(name) orelse return error.MissingFunction;
    const opt_func = opt.findFunction(name) orelse return error.MissingFunction;
    const before = try interp.evalFunction(alloc, orig_func, &.{orig_input});
    defer before.deinit(alloc);
    const after = try interp.evalFunction(alloc, opt_func, &.{opt_input});
    defer after.deinit(alloc);
    try std.testing.expect(before.ty.eql(orig_input.ty));
    try std.testing.expect(after.ty.eql(opt_input.ty));
    try std.testing.expectEqual(before.bits, after.bits);
    try std.testing.expectEqual(before.poison, after.poison);
}

test "mem2reg promotes scalar typed and byte buffer allocas" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, scalar_source);
    const opt = try parseModule(&opt_ctx, scalar_source);
    try optimizeChecked(opt);

    for ([_][]const u8{
        "byte_i32",
        "byte_i64",
        "byte_f64",
        "byte_ptr",
        "typed_i32",
        "typed_bf16",
        "typed_ref",
    }) |name| {
        try expectNoMemoryOps(opt.findFunction(name).?);
    }

    const orig_i32 = try orig_ctx.typeInt(32);
    const orig_i64 = try orig_ctx.typeInt(64);
    const orig_f64 = try orig_ctx.typeFloat(64);
    const orig_ptr = try orig_ctx.typePtr(0);
    const orig_bf16 = try orig_ctx.typeBf16();
    const orig_ref = try orig_ctx.typeRef();
    const opt_i32 = try opt_ctx.typeInt(32);
    const opt_i64 = try opt_ctx.typeInt(64);
    const opt_f64 = try opt_ctx.typeFloat(64);
    const opt_ptr = try opt_ctx.typePtr(0);
    const opt_bf16 = try opt_ctx.typeBf16();
    const opt_ref = try opt_ctx.typeRef();

    try expectSameUnaryValue(
        orig,
        opt,
        "byte_i32",
        interp.Result.fromInt(orig_i32, -7),
        interp.Result.fromInt(opt_i32, -7),
    );
    try expectSameUnaryValue(
        orig,
        opt,
        "byte_i64",
        interp.Result.fromInt(orig_i64, 123456789),
        interp.Result.fromInt(opt_i64, 123456789),
    );
    try expectSameUnaryValue(
        orig,
        opt,
        "byte_f64",
        interp.Result.fromFloat(orig_f64, @bitCast(@as(f64, -2.5))),
        interp.Result.fromFloat(opt_f64, @bitCast(@as(f64, -2.5))),
    );
    try expectSameUnaryValue(
        orig,
        opt,
        "byte_ptr",
        interp.Result.fromPtr(orig_ptr, 0x1234),
        interp.Result.fromPtr(opt_ptr, 0x1234),
    );
    try expectSameUnaryValue(
        orig,
        opt,
        "typed_i32",
        interp.Result.fromInt(orig_i32, 42),
        interp.Result.fromInt(opt_i32, 42),
    );
    try expectSameUnaryValue(
        orig,
        opt,
        "typed_bf16",
        interp.Result.fromFloat(orig_bf16, 0x3f80),
        interp.Result.fromFloat(opt_bf16, 0x3f80),
    );
    try expectSameUnaryValue(
        orig,
        opt,
        "typed_ref",
        interp.Result.fromPtr(orig_ref, 0x100),
        interp.Result.fromPtr(opt_ref, 0x100),
    );
}

test "optimized mem2reg modules round-trip through text and binary" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, loop_source);
    try optimizeChecked(module);

    const once = try text.printModule(alloc, module);
    defer alloc.free(once);
    try optimize.optimizeModule(alloc, module, 1);
    try verifier.verifyModule(alloc, module);
    const printed_once = try text.printModule(alloc, module);
    defer alloc.free(printed_once);
    try std.testing.expectEqualStrings(once, printed_once);

    try optimize.optimizeModule(alloc, module, 2);
    try verifier.verifyModule(alloc, module);
    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);
    const reparsed = try parseModule(&ctx, printed);
    try verifier.verifyModule(alloc, reparsed);

    const bytes = try binary.encodeModule(alloc, module);
    defer alloc.free(bytes);
    const decoded = try binary.decodeModule(alloc, &ctx, bytes);
    try verifier.verifyModule(alloc, decoded);
    const decoded_text = try text.printModule(alloc, decoded);
    defer alloc.free(decoded_text);
    try std.testing.expectEqualStrings(printed, decoded_text);
}

const lanes_source =
    \\func @lanes(%out: ptr, %x: i64) -> void {
    \\entry:
    \\  %slot = alloca.v2xi64, align 16
    \\  %eight = const.i64 8
    \\  %high = ptradd %slot, %eight
    \\  store.i64 %slot, %x, align 8
    \\  store.i64 %high, %x, align 8
    \\  %v = load.v2xi64 %slot, align 16
    \\  %c = bitcast.v4xi32 %v
    \\  store.v4xi32 %out, %c, align 1
    \\  ret
    \\}
;

const vector_source =
    \\func @pick(%out: ptr, %in: ptr, %flag: i64) -> void {
    \\entry:
    \\  %slot = alloca.v4xi32, align 16
    \\  %z = const.i64 0
    \\  %c = icmp.ne.i64 %flag, %z
    \\  brif %c, then, join
    \\then:
    \\  %v = load.v4xi32 %in, align 1
    \\  store.v4xi32 %slot, %v, align 16
    \\  br join
    \\join:
    \\  %r = load.v4xi32 %slot, align 16
    \\  store.v4xi32 %out, %r, align 1
    \\  ret
    \\}
;

test "a vector filled with one scalar becomes a splat and its array goes away" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, lanes_source);
    try optimizeChecked(module);
    const func = module.findFunction("lanes").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(func, .alloca));
    try std.testing.expectEqual(@as(usize, 0), countOp(func, .load));
    try std.testing.expectEqual(@as(usize, 1), countOp(func, .splat));
}

test "mem2reg promotes a vector local across a branch" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, vector_source);
    const func = module.findFunction("pick").?;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    try std.testing.expect(try mem2reg.promoteScalarAllocas(arena_state.allocator(), func));
    try verifier.verifyModule(alloc, module);
    try std.testing.expectEqual(@as(usize, 0), countOp(func, .alloca));
    try std.testing.expectEqual(@as(usize, 1), countOp(func, .splat));
}

test "mem2reg promotes a 256-bit vector local" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx,
        \\func @double(%v: v8xi32) -> v8xi32 {
        \\entry:
        \\  %one = const.i64 1
        \\  %slot = alloca.v8xi32 %one, align 32
        \\  store.v8xi32 %slot, %v, align 32
        \\  %x = load.v8xi32 %slot, align 32
        \\  %y = add.v8xi32 %x, %x
        \\  ret %y
        \\}
        \\
    );
    const func = module.findFunction("double").?;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    try std.testing.expect(try mem2reg.promoteScalarAllocas(arena_state.allocator(), func));
    try verifier.verifyModule(alloc, module);
    try expectNoMemoryOps(func);
}
