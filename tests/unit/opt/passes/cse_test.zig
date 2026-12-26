const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const cse = @import("../../../../src/opt/passes/cse.zig");
const dce = @import("../../../../src/opt/passes/dce.zig");

const alloc = std.testing.allocator;

const source =
    \\func @dominated(%c: i1, %x: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 5
    \\  brif %c, left, right
    \\left:
    \\  %b = add.i64 %x, 5
    \\  %r = add.i64 %b, 1
    \\  ret %r
    \\right:
    \\  ret %a
    \\}
    \\func @siblings(%c: i1, %x: i64) -> i64 {
    \\entry:
    \\  brif %c, left, right
    \\left:
    \\  %l = add.i64 %x, 5
    \\  ret %l
    \\right:
    \\  %r = add.i64 %x, 5
    \\  ret %r
    \\}
    \\
;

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

test "global cse reuses dominated values and not sibling values" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    try verifier.verifyModule(alloc, module);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();
    const dominated = module.findFunction("dominated").?;
    try std.testing.expect(try cse.globalCse(temp, dominated));
    _ = try dce.deadCodeElimination(temp, dominated);
    try verifier.verifyModule(alloc, module);
    try std.testing.expectEqual(@as(usize, 2), countOp(dominated, .add));

    const siblings = module.findFunction("siblings").?;
    try std.testing.expect(!try cse.globalCse(temp, siblings));
    try std.testing.expectEqual(@as(usize, 2), countOp(siblings, .add));
    try verifier.verifyModule(alloc, module);

    const i64_ty = try ctx.typeInt(64);
    const i1_ty = try ctx.typeInt(1);
    const func = module.findFunction("dominated").?;
    for ([_]i64{ 0, 3, -4 }) |x| {
        for ([_]u8{ 0, 1 }) |c| {
            const result = try interp.evalFunction(alloc, func, &.{
                .{ .ty = i1_ty, .bits = c },
                .{ .ty = i64_ty, .bits = @as(u64, @bitCast(x)) },
            });
            defer result.deinit(alloc);
            const expected: i64 = if (c == 1) x + 6 else x + 5;
            try std.testing.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @truncate(result.bits)));
        }
    }
}

test "global cse forwards chained expressions and branch arguments" {
    const chained =
        \\func @chained(%x: i64) -> i64 {
        \\entry:
        \\  %a = add.i64 %x, 5
        \\  %b = add.i64 %x, 5
        \\  %c = mul.i64 %a, 2
        \\  %d = mul.i64 %b, 2
        \\  %keep = add.i64 %d, 1, frame_state(%b, %d)
        \\  br done(%keep)
        \\done(%result: i64):
        \\  ret %result
        \\}
        \\
    ;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, chained);
    try verifier.verifyModule(alloc, module);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const func = module.findFunction("chained").?;
    try std.testing.expect(try cse.globalCse(arena.allocator(), func));
    _ = try dce.deadCodeElimination(arena.allocator(), func);
    try verifier.verifyModule(alloc, module);
    try std.testing.expectEqual(@as(usize, 2), countOp(func, .add));
    try std.testing.expectEqual(@as(usize, 1), countOp(func, .mul));
    var checked_frame = false;
    for (func.values.items) |value| {
        if (value.frame_state.len != 2) continue;
        try std.testing.expect(value.frame_state[1] == value.operands[0]);
        try std.testing.expect(value.frame_state[0] == value.operands[0].operands[0]);
        checked_frame = true;
    }
    try std.testing.expect(checked_frame);
    const ty = try ctx.typeInt(64);
    const result = try interp.evalFunction(alloc, func, &.{.{ .ty = ty, .bits = 7 }});
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 25), @as(u64, @truncate(result.bits)));
}
