const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const binary = @import("../../../../src/ir/binary/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");
const optimize = @import("../../../../src/opt/mod.zig");
const memory = @import("../../../../src/opt/mem/memory.zig");

const alloc = std.testing.allocator;

fn parseModule(ctx: *ir.Context, source: []const u8) !*ir.Module {
    return text.parseModule(alloc, ctx, source);
}

fn runMemoryPass(module: *ir.Module) !bool {
    try verifier.verifyModule(alloc, module);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    var changed = false;
    for (module.functions.items) |func| {
        const func_changed = try memory.optimizeMemory(temp, func);
        changed = changed or func_changed;
    }
    try verifier.verifyModule(alloc, module);
    return changed;
}

fn optimizeChecked(module: *ir.Module) !void {
    try verifier.verifyModule(alloc, module);
    try optimize.optimizeModule(alloc, module, 1);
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

fn lookup(comptime Fn: type, jit: *jit_mod.Jit, name: []const u8) !Fn {
    const raw = jit.lookup(name) orelse return error.MissingFunction;
    return @ptrCast(@alignCast(raw));
}

const load_source =
    \\global @g: i64 = 7
    \\func @forward(%x: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i64, align 8
    \\  store.i64 %slot, %x, align 8
    \\  %v = load.i64 %slot, align 8
    \\  %r = add.i64 %v, 1
    \\  ret %r
    \\}
    \\func @forward_param(%p: ptr, %x: i64) -> i64 {
    \\entry:
    \\  store.i64 %p, %x, align 8
    \\  %v = load.i64 %p, align 8
    \\  ret %v
    \\}
    \\func @redundant() -> i64 {
    \\entry:
    \\  %p = global.addr @g
    \\  %a = load.i64 %p, align 8
    \\  %b = load.i64 %p, align 8
    \\  %r = add.i64 %a, %b
    \\  ret %r
    \\}
    \\func @volatile_loads() -> i64 {
    \\entry:
    \\  %p = global.addr @g
    \\  %a = load.i64 %p, align 8, volatile
    \\  %b = load.i64 %p, align 8, volatile
    \\  %r = add.i64 %a, %b
    \\  ret %r
    \\}
    \\func @secret_load(%x: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i64, align 8
    \\  store.i64 %slot, %x, align 8
    \\  %v = secret load.i64 %slot, align 8
    \\  ret %v
    \\}
    \\func @frame_load(%x: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i64, align 8
    \\  store.i64 %slot, %x, align 8
    \\  %v = load.i64 %slot, align 8, frame_state(%x)
    \\  ret %v
    \\}
    \\func @poison_store() -> i8 {
    \\entry:
    \\  %slot = alloca.i8, align 1
    \\  %p = add.i8 127, 1, nsw
    \\  store.i8 %slot, %p, align 1
    \\  %v = load.i8 %slot, align 1
    \\  ret %v
    \\}
;

test "memory pass forwards stores and removes redundant loads" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, load_source);
    const opt = try parseModule(&opt_ctx, load_source);
    try std.testing.expect(try runMemoryPass(opt));

    const forward = opt.findFunction("forward").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(forward, .load));
    try std.testing.expectEqual(@as(usize, 1), countOp(forward, .store));

    const forward_param = opt.findFunction("forward_param").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(forward_param, .load));
    try std.testing.expectEqual(@as(usize, 1), countOp(forward_param, .store));

    const redundant = opt.findFunction("redundant").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(redundant, .load));

    const volatile_loads = opt.findFunction("volatile_loads").?;
    try std.testing.expectEqual(@as(usize, 2), countOp(volatile_loads, .load));

    const secret_load = opt.findFunction("secret_load").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(secret_load, .load));
    try std.testing.expectEqual(@as(usize, 1), countOp(secret_load, .store));

    const frame_load = opt.findFunction("frame_load").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(frame_load, .load));
    try std.testing.expectEqual(@as(usize, 1), countOp(frame_load, .store));

    const poison_store = opt.findFunction("poison_store").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(poison_store, .load));
    try std.testing.expectEqual(@as(usize, 1), countOp(poison_store, .store));

    const forward_args = [_][]const i64{
        &.{0},
        &.{5},
        &.{-3},
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "forward", &forward_args);

    const secret_args = [_][]const i64{
        &.{0},
        &.{9},
        &.{-4},
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "secret_load", &secret_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "frame_load", &secret_args);

    const no_args = [_][]const i64{&.{}};
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "redundant", &no_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "volatile_loads", &no_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "poison_store", &no_args);
}

const dse_source =
    \\extern @ext: i64
    \\global @g: i64 = 0
    \\func @overwrite(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i64, align 8
    \\  store.i64 %slot, %x, align 8
    \\  store.i64 %slot, %y, align 8
    \\  %v = load.i64 %slot, align 8
    \\  ret %v
    \\}
    \\func @observed(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i64, align 8
    \\  store.i64 %slot, %x, align 8
    \\  %lo = load.i32 %slot, align 4
    \\  %ext = sext.i64 %lo
    \\  store.i64 %slot, %y, align 8
    \\  %v = load.i64 %slot, align 8
    \\  %r = add.i64 %ext, %v
    \\  ret %r
    \\}
    \\func @called(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i64, align 8
    \\  store.i64 %slot, %x, align 8
    \\  %c = call.i64 @ext(%x)
    \\  store.i64 %slot, %y, align 8
    \\  %v = load.i64 %slot, align 8
    \\  ret %v
    \\}
    \\func @volatile_store(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i64, align 8
    \\  store.i64 %slot, %x, align 8
    \\  store.i64 %slot, %y, align 8, volatile
    \\  %v = load.i64 %slot, align 8
    \\  ret %v
    \\}
    \\func @partial_alias(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i8 16, align 8
    \\  %p = ptradd %slot, 4
    \\  store.i64 %slot, %x, align 8
    \\  store.i64 %p, 7, align 8
    \\  store.i64 %slot, %y, align 8
    \\  %v = load.i64 %slot, align 8
    \\  ret %v
    \\}
    \\func @disjoint_global(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i64, align 8
    \\  store.i64 %slot, %x, align 8
    \\  %gp = global.addr @g
    \\  store.i64 %gp, %y, align 8
    \\  store.i64 %slot, %y, align 8
    \\  %v = load.i64 %slot, align 8
    \\  ret %v
    \\}
    \\func @param_store(%p: ptr, %x: i64, %y: i64) -> i64 {
    \\entry:
    \\  store.i64 %p, %x, align 8
    \\  store.i64 %p, %y, align 8
    \\  %v = load.i64 %p, align 8
    \\  ret %v
    \\}
;

test "memory pass removes only unobserved overwritten stores" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, dse_source);
    const opt = try parseModule(&opt_ctx, dse_source);
    try std.testing.expect(try runMemoryPass(opt));

    const overwrite = opt.findFunction("overwrite").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(overwrite, .store));
    try std.testing.expectEqual(@as(usize, 0), countOp(overwrite, .load));

    const observed = opt.findFunction("observed").?;
    try std.testing.expectEqual(@as(usize, 2), countOp(observed, .store));
    try std.testing.expectEqual(@as(usize, 1), countOp(observed, .load));

    const called = opt.findFunction("called").?;
    try std.testing.expectEqual(@as(usize, 2), countOp(called, .store));
    try std.testing.expectEqual(@as(usize, 0), countOp(called, .load));
    try std.testing.expectEqual(@as(usize, 1), countOp(called, .call));

    const volatile_store = opt.findFunction("volatile_store").?;
    try std.testing.expectEqual(@as(usize, 2), countOp(volatile_store, .store));
    try std.testing.expectEqual(@as(usize, 1), countOp(volatile_store, .load));

    const partial_alias = opt.findFunction("partial_alias").?;
    try std.testing.expectEqual(@as(usize, 3), countOp(partial_alias, .store));
    try std.testing.expectEqual(@as(usize, 0), countOp(partial_alias, .load));

    const disjoint_global = opt.findFunction("disjoint_global").?;
    try std.testing.expectEqual(@as(usize, 2), countOp(disjoint_global, .store));
    try std.testing.expectEqual(@as(usize, 0), countOp(disjoint_global, .load));

    const param_store = opt.findFunction("param_store").?;
    try std.testing.expectEqual(@as(usize, 2), countOp(param_store, .store));
    try std.testing.expectEqual(@as(usize, 0), countOp(param_store, .load));

    const args = [_][]const i64{
        &.{ 1, 2 },
        &.{ -1, 5 },
        &.{ 300, -7 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "overwrite", &args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "observed", &args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "volatile_store", &args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "partial_alias", &args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "disjoint_global", &args);
}

const alias_source =
    \\global @g1: i64 = 11
    \\global @g2: i64 = 22
    \\func @offsets_disjoint(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i8 32, align 8
    \\  %p0 = ptradd %buf, 0
    \\  %p8 = ptradd %buf, 8
    \\  store.i64 %p0, %x, align 8
    \\  store.i64 %p8, %y, align 8
    \\  %v = load.i64 %p0, align 8
    \\  ret %v
    \\}
    \\func @offsets_canonical(%x: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i8 32, align 8
    \\  %p = ptradd %buf, 8
    \\  %q = ptradd %buf, 8
    \\  store.i64 %p, %x, align 8
    \\  %v = load.i64 %q, align 8
    \\  ret %v
    \\}
    \\func @offsets_overlap(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i8 32, align 8
    \\  %p0 = ptradd %buf, 0
    \\  %p4 = ptradd %buf, 4
    \\  store.i64 %p0, %x, align 8
    \\  store.i64 %p4, %y, align 8
    \\  %v = load.i64 %p0, align 8
    \\  ret %v
    \\}
    \\func @unknown_offset(%x: i64, %off: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i8 32, align 8
    \\  %q = ptradd %buf, %off
    \\  store.i64 %buf, %x, align 8
    \\  %v = load.i64 %q, align 8
    \\  ret %v
    \\}
    \\func @unknown_offset_store(%x: i64, %off: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i8 32, align 8
    \\  %q = ptradd %buf, %off
    \\  store.i64 %buf, %x, align 8
    \\  store.i32 %q, 7, align 4
    \\  %v = load.i64 %buf, align 8
    \\  ret %v
    \\}
    \\func @alloca_roots(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %a = alloca.i64, align 8
    \\  %b = alloca.i64, align 8
    \\  store.i64 %a, %x, align 8
    \\  store.i64 %b, %y, align 8
    \\  store.i64 %a, %y, align 8
    \\  %v = load.i64 %a, align 8
    \\  ret %v
    \\}
    \\func @global_roots(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %p1 = global.addr @g1
    \\  %p2 = global.addr @g2
    \\  store.i64 %p1, %x, align 8
    \\  store.i64 %p2, %y, align 8
    \\  %v = load.i64 %p1, align 8
    \\  ret %v
    \\}
    \\func @unknown_roots_may_alias(%p: ptr, %q: ptr, %x: i64, %y: i64) -> i64 {
    \\entry:
    \\  store.i64 %p, %x, align 8
    \\  store.i64 %q, %y, align 8
    \\  %v = load.i64 %p, align 8
    \\  ret %v
    \\}
    \\func @unknown_root_exact(%p: ptr, %x: i64) -> i64 {
    \\entry:
    \\  store.i64 %p, %x, align 8
    \\  %v = load.i64 %p, align 8
    \\  ret %v
    \\}
    \\func @unknown_load_observes(%p: ptr, %x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i64, align 8
    \\  store.i64 %slot, %x, align 8
    \\  %q = load.ptr %p, align 8
    \\  %other = load.i64 %q, align 8
    \\  store.i64 %slot, %y, align 8
    \\  %v = load.i64 %slot, align 8
    \\  ret %v
    \\}
    \\func @block_boundary(%x: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i64, align 8
    \\  store.i64 %slot, %x, align 8
    \\  br next
    \\next:
    \\  %v = load.i64 %slot, align 8
    \\  ret %v
    \\}
    \\func @loop_boundary(%n: i64, %x: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %slot = alloca.i64, align 8
    \\  store.i64 %slot, %x, align 8
    \\  %c = icmp.sgt.i64 %n, %z
    \\  brif %c, loop(%n, %z), exit(%z)
    \\loop(%i: i64, %acc: i64):
    \\  %v = load.i64 %slot, align 8
    \\  %acc2 = add.i64 %acc, %v
    \\  %one = const.i64 1
    \\  %i2 = sub.i64 %i, %one
    \\  %more = icmp.sgt.i64 %i2, %z
    \\  brif %more, loop(%i2, %acc2), exit2(%acc2)
    \\exit(%r: i64):
    \\  ret %r
    \\exit2(%r2: i64):
    \\  ret %r2
    \\}
;

test "memory pass tracks pointer provenance and disjoint roots" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, alias_source);
    const opt = try parseModule(&opt_ctx, alias_source);
    try std.testing.expect(try runMemoryPass(opt));

    const offsets_disjoint = opt.findFunction("offsets_disjoint").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(offsets_disjoint, .load));
    try std.testing.expectEqual(@as(usize, 2), countOp(offsets_disjoint, .store));

    const offsets_canonical = opt.findFunction("offsets_canonical").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(offsets_canonical, .load));
    try std.testing.expectEqual(@as(usize, 1), countOp(offsets_canonical, .store));

    const offsets_overlap = opt.findFunction("offsets_overlap").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(offsets_overlap, .load));
    try std.testing.expectEqual(@as(usize, 2), countOp(offsets_overlap, .store));

    const unknown_offset = opt.findFunction("unknown_offset").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(unknown_offset, .load));
    try std.testing.expectEqual(@as(usize, 1), countOp(unknown_offset, .store));

    const unknown_offset_store = opt.findFunction("unknown_offset_store").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(unknown_offset_store, .load));
    try std.testing.expectEqual(@as(usize, 2), countOp(unknown_offset_store, .store));

    const alloca_roots = opt.findFunction("alloca_roots").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(alloca_roots, .load));
    try std.testing.expectEqual(@as(usize, 2), countOp(alloca_roots, .store));

    const global_roots = opt.findFunction("global_roots").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(global_roots, .load));
    try std.testing.expectEqual(@as(usize, 2), countOp(global_roots, .store));

    const unknown_roots = opt.findFunction("unknown_roots_may_alias").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(unknown_roots, .load));
    try std.testing.expectEqual(@as(usize, 2), countOp(unknown_roots, .store));

    const unknown_exact = opt.findFunction("unknown_root_exact").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(unknown_exact, .load));
    try std.testing.expectEqual(@as(usize, 1), countOp(unknown_exact, .store));

    const unknown_observes = opt.findFunction("unknown_load_observes").?;
    try std.testing.expectEqual(@as(usize, 2), countOp(unknown_observes, .load));
    try std.testing.expectEqual(@as(usize, 2), countOp(unknown_observes, .store));

    const block_boundary = opt.findFunction("block_boundary").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(block_boundary, .load));
    try std.testing.expectEqual(@as(usize, 1), countOp(block_boundary, .store));

    const loop_boundary = opt.findFunction("loop_boundary").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(loop_boundary, .load));
    try std.testing.expectEqual(@as(usize, 1), countOp(loop_boundary, .store));

    const pair_args = [_][]const i64{
        &.{ 3, 5 },
        &.{ -2, 9 },
        &.{ 0, 0 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "offsets_disjoint", &pair_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "offsets_overlap", &pair_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "alloca_roots", &pair_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "global_roots", &pair_args);

    const single_args = [_][]const i64{
        &.{0},
        &.{7},
        &.{-9},
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "offsets_canonical", &single_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "block_boundary", &single_args);

    const offset_args = [_][]const i64{
        &.{ 13, 0 },
        &.{ 29, 8 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "unknown_offset", &offset_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "unknown_offset_store", &offset_args);

    const loop_args = [_][]const i64{
        &.{ 0, 4 },
        &.{ 3, 5 },
        &.{ 6, -1 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "loop_boundary", &loop_args);
}

const pipeline_source =
    \\global @counter: i64 = 7
    \\func @accum(%x: i64) -> i64 {
    \\entry:
    \\  %p = global.addr @counter
    \\  %old = load.i64 %p, align 8
    \\  %new = add.i64 %old, %x
    \\  store.i64 %p, %new, align 8
    \\  ret %new
    \\}
    \\func @load_counter() -> i64 {
    \\entry:
    \\  %p = global.addr @counter
    \\  %v = load.i64 %p, align 8
    \\  ret %v
    \\}
    \\func @local_chain(%x: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i64, align 8
    \\  %p = ptradd %slot, 0
    \\  store.i64 %p, %x, align 8
    \\  %v = load.i64 %p, align 8
    \\  %r = add.i64 %v, %v
    \\  store.i64 %p, %r, align 8
    \\  %w = load.i64 %p, align 8
    \\  ret %w
    \\}
    \\func @loop_sum(%n: i64) -> i64 {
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
;

test "optimized memory modules round-trip and match interpreter and jit" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, pipeline_source);
    const opt = try parseModule(&opt_ctx, pipeline_source);
    try optimizeChecked(opt);

    const local_chain = opt.findFunction("local_chain").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(local_chain, .alloca));
    try std.testing.expectEqual(@as(usize, 0), countOp(local_chain, .load));
    try std.testing.expectEqual(@as(usize, 0), countOp(local_chain, .store));

    const accum = opt.findFunction("accum").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(accum, .load));
    try std.testing.expectEqual(@as(usize, 1), countOp(accum, .store));

    const single_args = [_][]const i64{
        &.{-4},
        &.{0},
        &.{6},
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "local_chain", &single_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "accum", &single_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "loop_sum", &single_args);

    const no_args = [_][]const i64{&.{}};
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "load_counter", &no_args);

    const printed = try text.printModule(alloc, opt);
    defer alloc.free(printed);
    const reparsed = try parseModule(&opt_ctx, printed);
    try verifier.verifyModule(alloc, reparsed);

    const bytes = try binary.encodeModule(alloc, opt);
    defer alloc.free(bytes);
    const decoded = try binary.decodeModule(alloc, &opt_ctx, bytes);
    try verifier.verifyModule(alloc, decoded);
    const decoded_text = try text.printModule(alloc, decoded);
    defer alloc.free(decoded_text);
    try std.testing.expectEqualStrings(printed, decoded_text);

    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(opt, .{ .opt_level = 0 });

    const Unary = *const fn (i64) callconv(.c) i64;
    const Nullary = *const fn () callconv(.c) i64;
    const local_chain_fn = try lookup(Unary, &jit, "local_chain");
    const accum_fn = try lookup(Unary, &jit, "accum");
    const loop_sum_fn = try lookup(Unary, &jit, "loop_sum");
    const load_counter_fn = try lookup(Nullary, &jit, "load_counter");

    const expect_chain = [_]i64{ 0, 6, -3 };
    for (expect_chain) |arg| {
        const interpreted = try evalInt(&orig_ctx, orig, "local_chain", &.{arg});
        defer interpreted.deinit(alloc);
        const expected: i64 = @bitCast(@as(u64, @truncate(interpreted.bits)));
        try std.testing.expectEqual(expected, local_chain_fn(arg));
    }

    for ([_]i64{ 0, 4, 10 }) |arg| {
        const interpreted = try evalInt(&orig_ctx, orig, "loop_sum", &.{arg});
        defer interpreted.deinit(alloc);
        const expected: i64 = @bitCast(@as(u64, @truncate(interpreted.bits)));
        try std.testing.expectEqual(expected, loop_sum_fn(arg));
    }

    try std.testing.expectEqual(@as(i64, 7), load_counter_fn());
    try std.testing.expectEqual(@as(i64, 12), accum_fn(5));
}
