const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const opt = @import("../../../src/opt/mod.zig");

const alloc = std.testing.allocator;

fn tablesAfter(source: []const u8) !usize {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    try opt.optimizeModule(alloc, module, 2);
    try verifier.verifyModule(alloc, module);
    return module.globals.items.len;
}

test "a switch that only picks a constant becomes a table load" {
    try std.testing.expectEqual(@as(usize, 1), try tablesAfter(
        \\func @f(%x: i32) -> i64 {
        \\entry:
        \\  %a = const.i64 10
        \\  %b = const.i64 20
        \\  %c = const.i64 30
        \\  %d = const.i64 40
        \\  %z = const.i64 0
        \\  switch %x, done(%z), -1 one, 0 done(%b), 1 done(%c), 2 done(%d)
        \\one:
        \\  br done(%a)
        \\done(%r: i64):
        \\  ret %r
        \\}
    ));
}

test "a switch that only returns constants becomes a table load" {
    try std.testing.expectEqual(@as(usize, 1), try tablesAfter(
        \\func @f(%x: i32) -> i64 {
        \\entry:
        \\  %z = const.i64 0
        \\  switch %x, none, 0 one, 1 two, 2 three, 4 one
        \\one:
        \\  %a = const.i64 10
        \\  ret %a
        \\two:
        \\  %b = const.i64 20
        \\  ret %b
        \\three:
        \\  %c = const.i64 30
        \\  ret %c
        \\none:
        \\  ret %z
        \\}
    ));
}

test "a switch with a computing case or sparse values stays a search" {
    try std.testing.expectEqual(@as(usize, 0), try tablesAfter(
        \\func @f(%x: i64) -> i64 {
        \\entry:
        \\  %a = const.i64 10
        \\  switch %x, done(%a), 0 done(%a), 1 done(%a), 2 done(%a), 3 more
        \\more:
        \\  %s = add.i64 %x, %x
        \\  br done(%s)
        \\done(%r: i64):
        \\  ret %r
        \\}
    ));
    try std.testing.expectEqual(@as(usize, 0), try tablesAfter(
        \\func @f(%x: i64) -> i64 {
        \\entry:
        \\  %a = const.i64 10
        \\  switch %x, done(%a), 0 done(%a), 100 done(%a), 200 done(%a), 300 done(%a)
        \\done(%r: i64):
        \\  ret %r
        \\}
    ));
}
