const std = @import("std");
const ir = @import("../../../../src/ir/ir.zig");
const text = @import("../../../../src/ir/text.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/interp.zig");
const jit_mod = @import("../../../../src/jit/jit.zig");
const optimize = @import("../../../../src/opt/optimize.zig");
const licm = @import("../../../../src/opt/loop/licm.zig");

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

fn findValue(func: *ir.Function, name: []const u8) ?*ir.Value {
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.name) |value_name| {
                if (std.mem.eql(u8, value_name, name)) return value;
            }
        }
    }
    for (func.blocks.items) |block| {
        for (block.params.items) |param| {
            if (param.name) |value_name| {
                if (std.mem.eql(u8, value_name, name)) return param;
            }
        }
    }
    return null;
}

fn instructionPosition(block: *ir.Block, target: *ir.Value) ?usize {
    var index: usize = 0;
    var cur = block.first;
    while (cur) |value| : (cur = value.next) {
        if (value == target) return index;
        index += 1;
    }
    return null;
}

fn countOpInBlock(block: *ir.Block, op: ir.Op) usize {
    var count: usize = 0;
    var cur = block.first;
    while (cur) |value| : (cur = value.next) {
        if (value.op == op) count += 1;
    }
    return count;
}

const source =
    \\func @hoist(%n: i64, %x: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.sgt.i64 %n, %z
    \\  brif %c, loop(%n, %z), exit(%z)
    \\loop(%i: i64, %acc: i64):
    \\  %a = add.i64 %x, 7
    \\  %b = mul.i64 %a, 3
    \\  %acc2 = add.i64 %acc, %b
    \\  %one = const.i64 1
    \\  %i2 = sub.i64 %i, %one
    \\  %more = icmp.sgt.i64 %i2, %z
    \\  brif %more, loop(%i2, %acc2), exit(%acc2)
    \\exit(%r: i64):
    \\  ret %r
    \\}
    \\func @div_not_hoisted(%n: i64, %x: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.sgt.i64 %n, %z
    \\  brif %c, loop(%n, %z), exit(%z)
    \\loop(%i: i64, %acc: i64):
    \\  %d = udiv.i64 %x, %x
    \\  %acc2 = add.i64 %acc, %d
    \\  %one = const.i64 1
    \\  %i2 = sub.i64 %i, %one
    \\  %more = icmp.sgt.i64 %i2, %z
    \\  brif %more, loop(%i2, %acc2), exit(%acc2)
    \\exit(%r: i64):
    \\  ret %r
    \\}
    \\func @nested(%n: i64, %x: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.sgt.i64 %n, %z
    \\  brif %c, outer(%n, %z), exit(%z)
    \\outer(%oi: i64, %oacc: i64):
    \\  %oi2 = sub.i64 %oi, 1
    \\  %more_o = icmp.sgt.i64 %oi2, %z
    \\  brif %more_o, inner(%n, %oacc), outer_exit(%x)
    \\inner(%j: i64, %iacc: i64):
    \\  %v = add.i64 %oi, 5
    \\  %w = mul.i64 %x, 2
    \\  %iacc2 = add.i64 %iacc, %v
    \\  %iacc3 = add.i64 %iacc2, %w
    \\  %j2 = sub.i64 %j, 1
    \\  %more_i = icmp.sgt.i64 %j2, %z
    \\  brif %more_i, inner(%j2, %iacc3), outer_next(%iacc3)
    \\outer_next(%r: i64):
    \\  br outer(%oi2, %r)
    \\outer_exit(%r2: i64):
    \\  ret %r2
    \\exit(%r3: i64):
    \\  ret %r3
    \\}
;

test "licm hoists loop invariant chains and keeps variant values" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, source);
    const opt = try parseModule(&opt_ctx, source);
    try optimizeChecked(opt);

    const func = opt.findFunction("hoist").?;
    const entry = func.findBlock("entry").?;
    const loop_block = func.findBlock("loop").?;
    const a = findValue(func, "a") orelse return error.MissingValue;
    const b = findValue(func, "b") orelse return error.MissingValue;
    const acc2 = findValue(func, "acc2") orelse return error.MissingValue;
    const i2_value = findValue(func, "i2") orelse return error.MissingValue;

    try std.testing.expectEqual(entry, a.block.?);
    try std.testing.expectEqual(entry, b.block.?);
    try std.testing.expectEqual(loop_block, acc2.block.?);
    try std.testing.expectEqual(loop_block, i2_value.block.?);

    const a_pos = instructionPosition(entry, a).?;
    const b_pos = instructionPosition(entry, b).?;
    try std.testing.expect(a_pos < b_pos);

    const arg_sets = [_][]const i64{
        &.{ 0, 3 },
        &.{ 1, -2 },
        &.{ 5, 4 },
        &.{ 3, 0 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "hoist", &arg_sets);
}

test "licm does not hoist trapping operations" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, source);
    const opt = try parseModule(&opt_ctx, source);
    try optimizeChecked(opt);

    const div_func = opt.findFunction("div_not_hoisted").?;
    const loop_block = div_func.findBlock("loop").?;
    const d = findValue(div_func, "d") orelse return error.MissingValue;
    try std.testing.expectEqual(loop_block, d.block.?);
    try std.testing.expectEqual(@as(usize, 1), countOpInBlock(loop_block, .udiv));

    const arg_sets = [_][]const i64{
        &.{ 0, 0 },
        &.{ 0, 7 },
        &.{ 2, 4 },
        &.{ 3, -5 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "div_not_hoisted", &arg_sets);

    const skipped = try evalInt(&opt_ctx, opt, "div_not_hoisted", &.{ 0, 0 });
    defer skipped.deinit(alloc);
    try std.testing.expect(!skipped.poison);
    try std.testing.expectEqual(@as(u128, 0), skipped.bits);
}

test "licm handles nested loops" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, source);
    const opt = try parseModule(&opt_ctx, source);
    try optimizeChecked(opt);

    const func = opt.findFunction("nested").?;
    const entry = func.findBlock("entry").?;
    const outer = func.findBlock("outer").?;
    const inner = func.findBlock("inner").?;
    const w = findValue(func, "w") orelse return error.MissingValue;
    const iacc = func.findBlock("inner").?.params.items[1];

    try std.testing.expectEqual(entry, w.block.?);
    try std.testing.expectEqual(inner, iacc.block.?);
    try std.testing.expectEqual(@as(usize, 1), countOpInBlock(inner, .add));
    try std.testing.expectEqual(@as(usize, 0), countOpInBlock(inner, .mul));
    try std.testing.expect(countOpInBlock(outer, .add) >= 1);

    const arg_sets = [_][]const i64{
        &.{ 0, 5 },
        &.{ 1, -3 },
        &.{ 2, 7 },
        &.{ 4, 0 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "nested", &arg_sets);
}

test "licm pass keeps module verifiable individually" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, source);
    try verifier.verifyModule(alloc, module);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    const func = module.findFunction("hoist").?;
    const changed = try licm.hoistLoopInvariants(temp, func);
    try std.testing.expect(changed);
    try verifier.verifyModule(alloc, module);
}

test "jit compiles optimized loops with hoisted invariants" {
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

    const hoist_func = jit_module.findFunction("hoist").?;
    const hoist_entry = hoist_func.findBlock("entry").?;
    const hoisted = findValue(hoist_func, "b") orelse return error.MissingValue;
    try std.testing.expectEqual(hoist_entry, hoisted.block.?);

    const raw = jit.lookup("hoist") orelse return error.MissingFunction;
    const hoist_fn: *const fn (i64, i64) callconv(.c) i64 = @ptrCast(@alignCast(raw));

    const arg_sets = [_][2]i64{
        .{ 0, 3 },
        .{ 1, -2 },
        .{ 5, 4 },
        .{ 3, 0 },
    };
    for (arg_sets) |args| {
        const interpreted = try evalInt(&orig_ctx, orig, "hoist", &args);
        defer interpreted.deinit(alloc);
        const expected: i64 = @bitCast(@as(u64, @truncate(interpreted.bits)));
        try std.testing.expectEqual(expected, hoist_fn(args[0], args[1]));
    }
}
