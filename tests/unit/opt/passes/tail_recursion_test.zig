const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const tail_recursion = @import("../../../../src/opt/passes/tail_recursion.zig");
const recursive_inline = @import("../../../../src/opt/passes/recursive_inline.zig");

const alloc = std.testing.allocator;

const source =
    \\func @fib(%n: i64) -> i64 {
    \\entry:
    \\  %c = icmp.ult.i64 %n, 2
    \\  brif %c, base, recurse
    \\base:
    \\  ret %n
    \\recurse:
    \\  %a = sub.i64 %n, 1
    \\  %x = call.i64 @fib(%a)
    \\  %b = sub.i64 %n, 2
    \\  %y = call.i64 @fib(%b)
    \\  %r = add.i64 %x, %y
    \\  ret %r
    \\}
    \\
    \\func @factorial(%n: i64) -> i64 {
    \\entry:
    \\  %c = icmp.ult.i64 %n, 2
    \\  brif %c, base, recurse
    \\base:
    \\  %one = const.i64 1
    \\  ret %one
    \\recurse:
    \\  %a = sub.i64 %n, 1
    \\  %x = call.i64 @factorial(%a)
    \\  %r = mul.i64 %n, %x
    \\  ret %r
    \\}
    \\
    \\func @gcd(%a: i64, %b: i64) -> i64 {
    \\entry:
    \\  %c = icmp.eq.i64 %b, 0
    \\  brif %c, done, recurse
    \\done:
    \\  ret %a
    \\recurse:
    \\  %m = urem.i64 %a, %b
    \\  %r = call.i64 @gcd(%b, %m)
    \\  ret %r
    \\}
    \\
    \\func @triangle(%n: i64, %acc: i64) -> i64 {
    \\entry:
    \\  %c = icmp.eq.i64 %n, 0
    \\  brif %c, done, recurse
    \\done:
    \\  br out(%acc)
    \\recurse:
    \\  %a = sub.i64 %n, 1
    \\  %s = add.i64 %acc, %n
    \\  %x = call.i64 @triangle(%a, %s)
    \\  br out(%x)
    \\out(%r: i64):
    \\  ret %r
    \\}
    \\
;

fn evaluate(func: *ir.Function, args: []const u64) !u128 {
    var inputs: [2]interp.Result = undefined;
    for (args, 0..) |arg, i| {
        inputs[i] = .{
            .ty = func.params.items[i].ty,
            .bits = arg,
        };
    }

    const result = try interp.evalFunction(alloc, func, inputs[0..args.len]);
    defer result.deinit(alloc);

    return result.bits;
}

fn selfCallCount(func: *ir.Function) usize {
    var count: usize = 0;
    for (func.values.items) |value| {
        if (value.block != null and value.op == .call) count += 1;
    }
    return count;
}

fn expectRewrite(name: []const u8, remaining_calls: usize, args: []const []const u64) !void {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    const func = module.findFunction(name).?;

    var expected: [8]u128 = undefined;
    for (args, 0..) |set, i| {
        expected[i] = try evaluate(func, set);
    }

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    try std.testing.expect(try tail_recursion.eliminateTailRecursion(arena.allocator(), func));
    try verifier.verifyModule(alloc, module);
    try std.testing.expectEqual(remaining_calls, selfCallCount(func));

    for (args, 0..) |set, i| {
        try std.testing.expectEqual(expected[i], try evaluate(func, set));
    }
}

test "accumulates the second recursive call of a sum" {
    try expectRewrite("fib", 1, &.{ &.{0}, &.{1}, &.{2}, &.{11} });
}

test "accumulates a product" {
    try expectRewrite("factorial", 0, &.{ &.{0}, &.{1}, &.{5}, &.{20} });
}

test "turns a plain self tail call into a loop" {
    try expectRewrite("gcd", 0, &.{ &.{ 0, 0 }, &.{ 12, 18 }, &.{ 1071, 462 } });
}

test "loops a self tail call that reaches the return through another block" {
    try expectRewrite("triangle", 0, &.{ &.{ 0, 0 }, &.{ 1, 0 }, &.{ 100, 7 } });
}

test "inlines a looped recursive function into itself without changing results" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    const func = module.findFunction("fib").?;
    const expected = try evaluate(func, &.{15});

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    try std.testing.expect(try tail_recursion.eliminateTailRecursion(arena.allocator(), func));
    try std.testing.expect(try recursive_inline.expandSelfRecursion(arena.allocator(), func));
    try verifier.verifyModule(alloc, module);

    try std.testing.expectEqual(4, module.functions.items.len);
    try std.testing.expectEqual(expected, try evaluate(func, &.{15}));
}
