const std = @import("std");
const ir = @import("../../../src/ir/ir.zig");
const text = @import("../../../src/ir/text.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const interp = @import("../../../src/interp/interp.zig");
const optimize = @import("../../../src/opt/optimize.zig");
const ranges = @import("../../../src/analysis/ranges.zig");

const alloc = std.testing.allocator;

fn parseModule(ctx: *ir.Context, input: []const u8) !*ir.Module {
    return text.parseModule(alloc, ctx, input);
}

fn optimizeChecked(module: *ir.Module) !void {
    try verifier.verifyModule(alloc, module);
    try optimize.optimizeModule(alloc, module, 2);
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

const source =
    \\func @masked(%x: i64) -> i64 {
    \\entry:
    \\  %m = and.i64 %x, 7
    \\  %len = const.i64 8
    \\  check.bounds %m, %len, trap 1
    \\  ret %x
    \\}
    \\
    \\func @shifted(%x: i64) -> i64 {
    \\entry:
    \\  %m = and.i64 %x, 255
    \\  %u = lshr.i64 %m, 4
    \\  %len = const.i64 16
    \\  check.bounds %u, %len, trap 2
    \\  ret %x
    \\}
    \\
    \\func @zext_byte(%x: i64) -> i64 {
    \\entry:
    \\  %b = trunc.i8 %x
    \\  %u = zext.i64 %b
    \\  %len = const.i64 256
    \\  check.bounds %u, %len, trap 3
    \\  ret %x
    \\}
    \\
    \\func @add_const(%x: i64) -> i64 {
    \\entry:
    \\  %m = and.i64 %x, 7
    \\  %one = const.i64 1
    \\  %t = add.i64 %m, %one
    \\  %len = const.i64 9
    \\  check.bounds %t, %len, trap 4
    \\  ret %x
    \\}
    \\
    \\func @branch_refine(%x: i64) -> i64 {
    \\entry:
    \\  %ten = const.i64 10
    \\  %c = icmp.ult.i64 %x, %ten
    \\  brif %c, ok, out
    \\ok:
    \\  %limit = const.i64 10
    \\  check.bounds %x, %limit, trap 5
    \\  ret %x
    \\out:
    \\  ret %x
    \\}
    \\
    \\func @not_proven(%x: i64) -> i64 {
    \\entry:
    \\  %one = const.i64 1
    \\  %t = add.i64 %x, %one
    \\  %len = const.i64 8
    \\  check.bounds %t, %len, trap 6
    \\  ret %t
    \\}
    \\
    \\func @select_range(%x: i64, %y: i64, %c: i1) -> i64 {
    \\entry:
    \\  %m = and.i64 %x, 3
    \\  %n = and.i64 %y, 5
    \\  %v = select %c, %m, %n
    \\  %len = const.i64 6
    \\  check.bounds %v, %len, trap 7
    \\  ret %x
    \\}
    \\
    \\func @loop_mask(%n: i64) -> i64 {
    \\entry:
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  br head(%zero, %zero)
    \\head(%i: i64, %acc: i64):
    \\  %more = icmp.slt.i64 %i, %n
    \\  brif %more, body, done(%acc)
    \\body:
    \\  %m = and.i64 %i, 3
    \\  %len = const.i64 4
    \\  check.bounds %m, %len, trap 8
    \\  %next = add.i64 %i, %one
    \\  %a2 = add.i64 %acc, %m
    \\  br head(%next, %a2)
    \\done(%res: i64):
    \\  ret %res
    \\}
    \\
    \\func @wide_not_proven(%x: i128) -> i128 {
    \\entry:
    \\  %m = and.i128 %x, 7
    \\  %len = const.i128 8
    \\  check.bounds %m, %len, trap 9
    \\  ret %x
    \\}
;

fn evalInt(ctx: *ir.Context, module: *ir.Module, name: []const u8, args: []const i64) !interp.Result {
    _ = ctx;
    const func = module.findFunction(name) orelse return error.MissingFunction;
    var inputs: [4]interp.Result = undefined;
    if (args.len > inputs.len or args.len != func.params.items.len) return error.ArgumentCountMismatch;
    for (func.params.items, args, 0..) |param, arg, i| {
        if (!param.ty.isInt() or param.ty.bits > 64) return error.UnsupportedType;
        const raw: u128 = @as(u64, @bitCast(arg));
        const bits = if (param.ty.bits >= 64) raw else raw & ((@as(u128, 1) << @intCast(param.ty.bits)) - 1);
        inputs[i] = .{ .ty = param.ty, .bits = bits };
    }
    return interp.evalFunction(alloc, func, inputs[0..args.len]);
}

test "range comparison refinement narrows bounds" {
    const left = ranges.Range.full(8);
    const ten = ranges.Range.singleton(10, 8);
    const refined = ranges.refineCmp(.ult, true, left, ten);
    try std.testing.expectEqual(@as(u64, 0), refined.left.lo);
    try std.testing.expectEqual(@as(u64, 9), refined.left.hi);
    try std.testing.expectEqual(@as(u64, 10), refined.right.lo);
    try std.testing.expectEqual(@as(u64, 10), refined.right.hi);

    const inverted = ranges.refineCmp(.uge, false, left, ten);
    try std.testing.expectEqual(@as(u64, 9), inverted.left.hi);

    const signed_left = ranges.Range.singleton(0xf0, 8);
    const signed_right = ranges.Range.singleton(0x10, 8);
    const unchanged = ranges.refineCmp(.slt, true, signed_left, signed_right);
    try std.testing.expectEqual(@as(u64, 0xf0), unchanged.left.lo);
}

test "range analysis removes proven bounds checks and preserves unproven ones" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    const orig = try parseModule(&orig_ctx, source);

    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const opt = try parseModule(&opt_ctx, source);
    try optimizeChecked(opt);

    for ([_][]const u8{ "masked", "shifted", "zext_byte", "add_const", "branch_refine", "select_range", "loop_mask" }) |name| {
        const func = opt.findFunction(name).?;
        try std.testing.expectEqual(@as(usize, 0), countOp(func, .check_bounds));
    }
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("not_proven").?, .check_bounds));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("wide_not_proven").?, .check_bounds));

    for ([_]i64{ std.math.minInt(i64), -100, -1, 0, 3, 7, 1000, std.math.maxInt(i64) }) |x| {
        const before = try evalInt(&orig_ctx, orig, "masked", &.{x});
        defer before.deinit(alloc);
        const after = try evalInt(&opt_ctx, opt, "masked", &.{x});
        defer after.deinit(alloc);
        try std.testing.expectEqual(before.bits, after.bits);
    }
    for ([_]i64{ -10, 0, 5, 7 }) |x| {
        const before = try evalInt(&orig_ctx, orig, "branch_refine", &.{x});
        defer before.deinit(alloc);
        const after = try evalInt(&opt_ctx, opt, "branch_refine", &.{x});
        defer after.deinit(alloc);
        try std.testing.expectEqual(before.bits, after.bits);
    }
    for ([_]i64{ 0, 1, 6, 10 }) |n| {
        const before = try evalInt(&orig_ctx, orig, "loop_mask", &.{n});
        defer before.deinit(alloc);
        const after = try evalInt(&opt_ctx, opt, "loop_mask", &.{n});
        defer after.deinit(alloc);
        try std.testing.expectEqual(before.bits, after.bits);
    }
    try std.testing.expectError(error.Trapped, evalInt(&orig_ctx, orig, "not_proven", &.{7}));
    try std.testing.expectError(error.Trapped, evalInt(&opt_ctx, opt, "not_proven", &.{7}));
    const ok_before = try evalInt(&orig_ctx, orig, "not_proven", &.{1});
    defer ok_before.deinit(alloc);
    const ok_after = try evalInt(&opt_ctx, opt, "not_proven", &.{1});
    defer ok_after.deinit(alloc);
    try std.testing.expectEqual(ok_before.bits, ok_after.bits);
}
