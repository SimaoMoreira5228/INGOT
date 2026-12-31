const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const lower = @import("../../../src/mir/lower/mod.zig");
const layout = @import("../../../src/mir/layout.zig");

const alloc = std.testing.allocator;

fn orderOf(arena: std.mem.Allocator, source: []const u8) ![]u32 {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    const config = lower.LowerConfig{};
    const func = try lower.lower(arena, module.findFunction("f").?, &config);

    return layout.blockOrder(arena, func);
}

test "a loop is laid out before the exit block that is listed inside it" {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const order = try orderOf(arena_state.allocator(),
        \\func @f(%n: i64) -> i64 {
        \\entry:
        \\  %zero = const.i64 0
        \\  br head(%zero)
        \\head(%i: i64):
        \\  %more = icmp.ult.i64 %i, %n
        \\  brif %more, body, exit
        \\exit:
        \\  ret %i
        \\body:
        \\  %one = const.i64 1
        \\  %next = add.i64 %i, %one
        \\  br head(%next)
        \\}
        \\
    );

    try std.testing.expectEqualSlices(u32, &.{ 0, 3, 1, 2 }, order);
}

test "a join is laid out after both of its arms, whatever its number" {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const order = try orderOf(arena_state.allocator(),
        \\func @f(%c: i1, %a: i64, %b: i64) -> i64 {
        \\entry:
        \\  brif %c, yes, no
        \\join(%value: i64):
        \\  ret %value
        \\yes:
        \\  br join(%a)
        \\no:
        \\  br join(%b)
        \\}
        \\
    );

    try std.testing.expectEqualSlices(u32, &.{ 0, 2, 3, 1 }, order);
}
