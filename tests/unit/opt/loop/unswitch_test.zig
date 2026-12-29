const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");
const optimize = @import("../../../../src/opt/mod.zig");
const unswitch = @import("../../../../src/opt/loop/unswitch.zig");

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

fn evalJit(module: *ir.Module, name: []const u8, args: []const i64) !i64 {
    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = 2 });
    const raw = jit.lookup(name) orelse return error.MissingFunction;
    const Fn4 = *const fn (i64, i64, i64, i64) callconv(.c) i64;
    if (args.len != 4) return error.InvalidArguments;
    const compiled: Fn4 = @ptrCast(@alignCast(raw));
    return compiled(args[0], args[1], args[2], args[3]);
}

const source =
    \\global @slot: i64 = 0
    \\
    \\func @unswitch_mem(%n: i64, %x: i64, %y: i64, %flag: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %slot = global.addr @slot
    \\  %cond = icmp.ne.i64 %flag, %z
    \\  br loop(%n, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %more = icmp.sgt.i64 %i, %z
    \\  brif %more, body, exit(%acc)
    \\body:
    \\  brif %cond, then, else
    \\then:
    \\  %v = add.i64 %acc, %x
    \\  store.i64 %slot, %v, align 8
    \\  br join(%v)
    \\else:
    \\  %w = sub.i64 %acc, %y
    \\  store.i64 %slot, %w, align 8
    \\  br join(%w)
    \\join(%res: i64):
    \\  %one = const.i64 1
    \\  %next = sub.i64 %i, %one
    \\  br loop(%next, %res)
    \\exit(%r: i64):
    \\  ret %r
    \\}
    \\
    \\func @unswitch_hoisted(%n: i64, %x: i64, %y: i64, %flag: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %slot = global.addr @slot
    \\  br loop(%n, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %more = icmp.sgt.i64 %i, %z
    \\  brif %more, body, exit(%acc)
    \\body:
    \\  %bit = and.i64 %flag, 1
    \\  %cond = icmp.ne.i64 %bit, %z
    \\  brif %cond, then, else
    \\then:
    \\  %v = add.i64 %acc, %x
    \\  store.i64 %slot, %v, align 8
    \\  br join(%v)
    \\else:
    \\  %w = sub.i64 %acc, %y
    \\  store.i64 %slot, %w, align 8
    \\  br join(%w)
    \\join(%res: i64):
    \\  %one = const.i64 1
    \\  %next = sub.i64 %i, %one
    \\  br loop(%next, %res)
    \\exit(%r: i64):
    \\  ret %r
    \\}
    \\
    \\func @unswitch_trapping_condition(%n: i64, %x: i64, %y: i64, %flag: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %slot = global.addr @slot
    \\  br loop(%n, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %more = icmp.sgt.i64 %i, %z
    \\  brif %more, body, exit(%acc)
    \\body:
    \\  %q = udiv.i64 %x, %y
    \\  %cond = icmp.ne.i64 %q, %z
    \\  brif %cond, then, else
    \\then:
    \\  %v = add.i64 %acc, %x
    \\  store.i64 %slot, %v, align 8
    \\  br join(%v)
    \\else:
    \\  %w = sub.i64 %acc, %y
    \\  store.i64 %slot, %w, align 8
    \\  br join(%w)
    \\join(%res: i64):
    \\  %one = const.i64 1
    \\  %next = sub.i64 %i, %one
    \\  br loop(%next, %res)
    \\exit(%r: i64):
    \\  ret %r
    \\}
    \\
    \\func @unswitch_secret_condition(%n: i64, %x: i64, %y: i64, %flag: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %slot = global.addr @slot
    \\  %cond = secret icmp.ne.i64 %flag, %z
    \\  br loop(%n, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %more = icmp.sgt.i64 %i, %z
    \\  brif %more, body, exit(%acc)
    \\body:
    \\  brif %cond, then, else
    \\then:
    \\  %v = add.i64 %acc, %x
    \\  store.i64 %slot, %v, align 8
    \\  br join(%v)
    \\else:
    \\  %w = sub.i64 %acc, %y
    \\  store.i64 %slot, %w, align 8
    \\  br join(%w)
    \\join(%res: i64):
    \\  %one = const.i64 1
    \\  %next = sub.i64 %i, %one
    \\  br loop(%next, %res)
    \\exit(%r: i64):
    \\  ret %r
    \\}
;

const jit_source = globalsource ++ unswitch_mem_function;
const globalsource =
    \\global @slot: i64 = 0
    \\
;
const unswitch_mem_function =
    \\func @unswitch_mem(%n: i64, %x: i64, %y: i64, %flag: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %slot = global.addr @slot
    \\  %cond = icmp.ne.i64 %flag, %z
    \\  br loop(%n, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %more = icmp.sgt.i64 %i, %z
    \\  brif %more, body, exit(%acc)
    \\body:
    \\  brif %cond, then, else
    \\then:
    \\  %v = add.i64 %acc, %x
    \\  store.i64 %slot, %v, align 8
    \\  br join(%v)
    \\else:
    \\  %w = sub.i64 %acc, %y
    \\  store.i64 %slot, %w, align 8
    \\  br join(%w)
    \\join(%res: i64):
    \\  %one = const.i64 1
    \\  %next = sub.i64 %i, %one
    \\  br loop(%next, %res)
    \\exit(%r: i64):
    \\  ret %r
    \\}
    \\
;

test "unswitches loop invariant branch with memory arms" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, source);
    const opt = try parseModule(&opt_ctx, source);
    try optimizeChecked(opt, 2);

    const printed = try text.printModule(alloc, opt);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "__ingot_unswitch") != null);

    const arg_sets = [_][]const i64{
        &.{ 0, 3, 5, 0 },
        &.{ 0, 3, 5, 1 },
        &.{ 1, 7, 2, 2 },
        &.{ 4, 3, 5, 0 },
        &.{ 4, 3, 5, 1 },
        &.{ 6, 10, 4, -1 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "unswitch_mem", &arg_sets);

    var jit_ctx = try ir.Context.init(alloc);
    defer jit_ctx.deinit();
    const jit_module = try parseModule(&jit_ctx, jit_source);
    for (arg_sets) |args| {
        const expected = try evalInt(&opt_ctx, opt, "unswitch_mem", args);
        defer expected.deinit(alloc);
        const got = try evalJit(jit_module, "unswitch_mem", args);
        try std.testing.expectEqual(@as(i64, @bitCast(@as(u64, @truncate(expected.bits)))), got);
    }
}

test "unswitches invariants after licm hoists condition" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, source);
    const opt = try parseModule(&opt_ctx, source);
    try optimizeChecked(opt, 2);

    const printed = try text.printModule(alloc, opt);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "__ingot_unswitch") != null);

    const arg_sets = [_][]const i64{
        &.{ 0, 4, 9, 2 },
        &.{ 3, 4, 9, 2 },
        &.{ 3, 4, 9, 3 },
        &.{ 5, -2, 6, 0 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "unswitch_hoisted", &arg_sets);
}

test "unswitch skips trapping and secret conditions" {
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const opt = try parseModule(&opt_ctx, source);
    try optimizeChecked(opt, 2);

    const printed = try text.printModule(alloc, opt);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "@unswitch_trapping_condition") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "@unswitch_secret_condition") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "secret icmp.ne.i64") != null);

    const zero_args = [_]i64{ 0, 1, 0, 1 };
    const skipped = try evalInt(&opt_ctx, opt, "unswitch_trapping_condition", &zero_args);
    defer skipped.deinit(alloc);
    try std.testing.expect(!skipped.poison);
    try std.testing.expectEqual(@as(u128, 0), skipped.bits);
}

test "unswitch is gated to O2 and above" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, source);
    try optimizeChecked(module, 1);
    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "__ingot_unswitch_guard") == null);
}

fn unswitched(input: []const u8) !bool {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, input);
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    _ = try unswitch.unswitchLoops(arena.allocator(), module.findFunction("guarded").?);
    try verifier.verifyModule(alloc, module);
    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);
    return std.mem.indexOf(u8, printed, "__ingot_unswitch") != null;
}

const guarded_source =
    \\func @guarded(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %positive = icmp.sgt.i64 %n, %z
    \\  brif %positive, enter, none
    \\none:
    \\  ret %z
    \\enter:
    \\  br loop(%n, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %more = icmp.sgt.i64 %i, %z
    \\  brif %more, body, exit(%acc)
    \\body:
    \\  brif %positive, taken, never
    \\taken:
    \\  %v = add.i64 %acc, %i
    \\  br join(%v)
    \\never:
    \\  %w = sub.i64 %acc, %i
    \\  br join(%w)
    \\join(%res: i64):
    \\  %one = const.i64 1
    \\  %next = sub.i64 %i, %one
    \\  br loop(%next, %res)
    \\exit(%r: i64):
    \\  ret %r
    \\}
;

const open_source =
    \\func @guarded(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %positive = icmp.sgt.i64 %n, %z
    \\  brif %positive, enter, enter
    \\none:
    \\  ret %z
    \\enter:
    \\  br loop(%n, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %more = icmp.sgt.i64 %i, %z
    \\  brif %more, body, exit(%acc)
    \\body:
    \\  brif %positive, taken, never
    \\taken:
    \\  %v = add.i64 %acc, %i
    \\  br join(%v)
    \\never:
    \\  %w = sub.i64 %acc, %i
    \\  br join(%w)
    \\join(%res: i64):
    \\  %one = const.i64 1
    \\  %next = sub.i64 %i, %one
    \\  br loop(%next, %res)
    \\exit(%r: i64):
    \\  ret %r
    \\}
;

test "a condition already decided on the way into a loop is not unswitched" {
    try std.testing.expect(try unswitched(open_source));
    try std.testing.expect(!try unswitched(guarded_source));
}
