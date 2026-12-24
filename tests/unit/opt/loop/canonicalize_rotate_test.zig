const std = @import("std");
const ir = @import("../../../../src/ir/ir.zig");
const text = @import("../../../../src/ir/text.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/interp.zig");
const jit_mod = @import("../../../../src/jit/jit.zig");
const optimize = @import("../../../../src/opt/optimize.zig");
const canonicalize = @import("../../../../src/opt/loop/canonicalize.zig");
const rotate = @import("../../../../src/opt/loop/rotate.zig");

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

fn evalJit(module: *ir.Module, name: []const u8, args: []const i64) !i64 {
    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = 2 });
    const raw = jit.lookup(name) orelse return error.MissingFunction;
    const Fn2 = *const fn (i64, i64) callconv(.c) i64;
    if (args.len != 2) return error.InvalidArguments;
    const compiled: Fn2 = @ptrCast(@alignCast(raw));
    return compiled(args[0], args[1]);
}

const multi_entry_source =
    \\global @slot: i64 = 0
    \\
    \\func @multi_entry(%x: i64, %c: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %cond = icmp.ne.i64 %c, %z
    \\  brif %cond, left, right
    \\left:
    \\  %slot_l = global.addr @slot
    \\  store.i64 %slot_l, %x, align 8
    \\  br loop(%x, %z)
    \\right:
    \\  %slot_r = global.addr @slot
    \\  store.i64 %slot_r, %z, align 8
    \\  br loop(%z, %x)
    \\loop(%i: i64, %acc: i64):
    \\  %more = icmp.ne.i64 %i, %z
    \\  brif %more, body, done(%acc)
    \\body:
    \\  %one = const.i64 1
    \\  %sum = add.i64 %acc, %i
    \\  %next = sub.i64 %i, %one
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
;

test "canonicalization builds a preheader for multiple entries and is idempotent" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, multi_entry_source);
    const opt = try parseModule(&opt_ctx, multi_entry_source);
    const func = opt.findFunction("multi_entry").?;

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    try std.testing.expect(try canonicalize.canonicalizeLoops(arena.allocator(), func));
    try std.testing.expectEqual(@as(usize, 1), countBlocksWithPrefix(func, canonicalize.preheader_prefix));
    try std.testing.expect(!try canonicalize.canonicalizeLoops(arena.allocator(), func));
    try verifier.verifyModule(alloc, opt);

    const arg_sets = [_][]const i64{
        &.{ 0, 0 },
        &.{ 5, 0 },
        &.{ 0, 5 },
        &.{ 4, 1 },
        &.{ 2, 1 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "multi_entry", &arg_sets);

    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(opt, .{});
    const raw = jit.lookup("multi_entry") orelse return error.MissingFunction;
    const compiled: *const fn (i64, i64) callconv(.c) i64 = @ptrCast(@alignCast(raw));
    for (arg_sets[0..3]) |args| {
        const expected = try evalInt(&opt_ctx, opt, "multi_entry", args);
        defer expected.deinit(alloc);
        try std.testing.expectEqual(@as(i64, @bitCast(@as(u64, @truncate(expected.bits)))), compiled(args[0], args[1]));
    }
}

const multi_backedge_source =
    \\func @multi_backedge(%n: i64, %c: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  br loop(%n, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %more = icmp.sgt.i64 %i, %z
    \\  brif %more, body, done(%acc)
    \\body:
    \\  %one = const.i64 1
    \\  %next = sub.i64 %i, %one
    \\  %cond = icmp.ne.i64 %c, %z
    \\  brif %cond, left, right
    \\left:
    \\  %la = add.i64 %acc, %i
    \\  br loop(%next, %la)
    \\right:
    \\  %ra = sub.i64 %acc, %next
    \\  br loop(%next, %ra)
    \\done(%r: i64):
    \\  ret %r
    \\}
;

test "canonicalization merges multiple backedges into one latch block" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, multi_backedge_source);
    const opt = try parseModule(&opt_ctx, multi_backedge_source);
    const func = opt.findFunction("multi_backedge").?;

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    try std.testing.expect(try canonicalize.canonicalizeLoops(arena.allocator(), func));
    try std.testing.expectEqual(@as(usize, 1), countBlocksWithPrefix(func, canonicalize.latch_prefix));
    try std.testing.expect(!try canonicalize.canonicalizeLoops(arena.allocator(), func));
    try verifier.verifyModule(alloc, opt);

    const arg_sets = [_][]const i64{
        &.{ 0, 0 },
        &.{ 3, 0 },
        &.{ 4, 1 },
        &.{ 5, -2 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "multi_backedge", &arg_sets);
}

const rotate_source =
    \\global @slot: i64 = 0
    \\
    \\func @rotate_loop(%n: i64, %x: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  %cond = icmp.sgt.i64 %n, %z
    \\  brif %cond, loop(%n, %z), done(%z)
    \\loop(%i: i64, %acc: i64):
    \\  %more = icmp.sgt.i64 %i, %z
    \\  brif %more, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %x
    \\  %divisor = add.i64 %x, %i
    \\  %quotient = udiv.safe.i64 %sum, %divisor
    \\  %total = add.i64 %sum, %quotient
    \\  %slot = global.addr @slot
    \\  store.i64 %slot, %total, align 8
    \\  %next = sub.i64 %i, %one
    \\  br loop(%next, %total)
    \\done(%r: i64):
    \\  ret %r
    \\}
;

test "loop rotation creates a guarded bottom-tested loop and preserves results" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, rotate_source);
    const opt = try parseModule(&opt_ctx, rotate_source);
    try optimizeChecked(opt, 2);

    const func = opt.findFunction("rotate_loop").?;
    try std.testing.expectEqual(@as(usize, 1), countBlocksWithPrefix(func, rotate.guard_prefix));
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    try std.testing.expect(!try rotate.rotateLoops(arena.allocator(), func));

    const printed = try text.printModule(alloc, opt);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, rotate.guard_prefix) != null);

    const arg_sets = [_][]const i64{
        &.{ 0, 7 },
        &.{ 1, 7 },
        &.{ 5, 3 },
        &.{ 7, -2 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "rotate_loop", &arg_sets);

    for (arg_sets) |args| {
        const expected = try evalInt(&opt_ctx, opt, "rotate_loop", args);
        defer expected.deinit(alloc);
        const got = try evalJit(opt, "rotate_loop", args);
        try std.testing.expectEqual(@as(i64, @bitCast(@as(u64, @truncate(expected.bits)))), got);
    }
}

test "loop canonicalization and rotation are gated to O2" {
    var o1_ctx = try ir.Context.init(alloc);
    defer o1_ctx.deinit();
    const o1_rotate = try parseModule(&o1_ctx, rotate_source);
    try optimizeChecked(o1_rotate, 1);
    const o1_func = o1_rotate.findFunction("rotate_loop").?;
    try std.testing.expectEqual(@as(usize, 0), countBlocksWithPrefix(o1_func, rotate.guard_prefix));

    var o1_entry_ctx = try ir.Context.init(alloc);
    defer o1_entry_ctx.deinit();
    const o1_entry = try parseModule(&o1_entry_ctx, multi_entry_source);
    try optimizeChecked(o1_entry, 1);
    const o1_entry_func = o1_entry.findFunction("multi_entry").?;
    try std.testing.expectEqual(@as(usize, 0), countBlocksWithPrefix(o1_entry_func, canonicalize.preheader_prefix));

    var o2_entry_ctx = try ir.Context.init(alloc);
    defer o2_entry_ctx.deinit();
    const o2_entry = try parseModule(&o2_entry_ctx, multi_entry_source);
    try optimizeChecked(o2_entry, 2);
    const o2_entry_func = o2_entry.findFunction("multi_entry").?;
    try std.testing.expectEqual(@as(usize, 1), countBlocksWithPrefix(o2_entry_func, canonicalize.preheader_prefix));
}

const rotate_latch_source =
    \\func @rotate_latch(%n: i64, %x: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %one = const.i64 1
    \\  %cond = icmp.sgt.i64 %n, %z
    \\  brif %cond, loop(%n, %z), done(%z)
    \\loop(%i: i64, %acc: i64):
    \\  %more = icmp.sgt.i64 %i, %z
    \\  brif %more, body, done(%acc)
    \\body:
    \\  %sum = add.i64 %acc, %x
    \\  %divisor = add.i64 %x, %i
    \\  %quotient = udiv.safe.i64 %sum, %divisor
    \\  %total = add.i64 %sum, %quotient
    \\  br latch
    \\latch:
    \\  %next = sub.i64 %i, %one
    \\  br loop(%next, %total)
    \\done(%r: i64):
    \\  ret %r
    \\}
;

test "loop rotation moves the header condition into a separate latch block" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, rotate_latch_source);
    const opt = try parseModule(&opt_ctx, rotate_latch_source);
    try optimizeChecked(opt, 2);

    const func = opt.findFunction("rotate_latch").?;
    try std.testing.expectEqual(@as(usize, 1), countBlocksWithPrefix(func, rotate.guard_prefix));

    const arg_sets = [_][]const i64{
        &.{ 0, 1 },
        &.{ 1, 1 },
        &.{ 4, 3 },
        &.{ 6, 0 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "rotate_latch", &arg_sets);

    var jit_ctx = try ir.Context.init(alloc);
    defer jit_ctx.deinit();
    const jit_module = try parseModule(&jit_ctx, rotate_latch_source);
    try optimizeChecked(jit_module, 2);
    for (arg_sets) |args| {
        const expected = try evalInt(&opt_ctx, opt, "rotate_latch", args);
        defer expected.deinit(alloc);
        const got = try evalJit(jit_module, "rotate_latch", args);
        try std.testing.expectEqual(@as(i64, @bitCast(@as(u64, @truncate(expected.bits)))), got);
    }
}

const rotate_unsafe_source =
    \\func @rotate_unsafe(%n: i64, %x: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  br loop(%n, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %q = udiv.safe.i64 %i, %x
    \\  %more = icmp.sgt.i64 %q, %z
    \\  brif %more, body, done(%acc)
    \\body:
    \\  %one = const.i64 1
    \\  %next = sub.i64 %i, %one
    \\  %sum = add.i64 %acc, %next
    \\  br loop(%next, %sum)
    \\done(%r: i64):
    \\  ret %r
    \\}
;

test "loop rotation skips header conditions with trapping or unsafe operations" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, rotate_unsafe_source);
    const opt = try parseModule(&opt_ctx, rotate_unsafe_source);
    try optimizeChecked(opt, 2);
    const func = opt.findFunction("rotate_unsafe").?;
    try std.testing.expectEqual(@as(usize, 0), countBlocksWithPrefix(func, rotate.guard_prefix));

    const arg_sets = [_][]const i64{
        &.{ 0, 1 },
        &.{ 5, 1 },
        &.{ 6, 2 },
        &.{ 5, 0 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "rotate_unsafe", &arg_sets);
}
