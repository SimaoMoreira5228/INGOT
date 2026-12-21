const std = @import("std");
const ir = @import("ir/ir.zig");
const text = @import("ir/text.zig");
const interp = @import("interp/interp.zig");

const loop_source =
    \\func @sum(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.sgt.i64 %n, %z
    \\  brif %c, head(%n, %z), done(%z)
    \\head(%i: i64, %acc: i64):
    \\  %acc2 = add.i64 %acc, %i
    \\  %one = const.i64 1
    \\  %i2 = sub.i64 %i, %one
    \\  %more = icmp.sgt.i64 %i2, %z
    \\  brif %more, head(%i2, %acc2), done(%acc2)
    \\done(%r: i64):
    \\  ret %r
    \\}
;

test "parse, print, and interpret a loop" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();

    const module = try text.parseModule(std.testing.allocator, &ctx, loop_source);
    const func = module.findFunction("sum") orelse return error.MissingFunction;
    const i64_ty = try ctx.typeInt(64);

    const result = try interp.evalFunction(std.testing.allocator, func, &.{
        .{ .ty = i64_ty, .bits = 5 },
    });
    try std.testing.expectEqual(@as(u128, 15), result.bits);

    const printed = try text.printModule(std.testing.allocator, module);
    defer std.testing.allocator.free(printed);

    var ctx2 = try ir.Context.init(std.testing.allocator);
    defer ctx2.deinit();
    const reparsed = try text.parseModule(std.testing.allocator, &ctx2, printed);
    const func2 = reparsed.findFunction("sum") orelse return error.MissingFunction;
    const i64_ty2 = try ctx2.typeInt(64);
    const result2 = try interp.evalFunction(std.testing.allocator, func2, &.{
        .{ .ty = i64_ty2, .bits = 9 },
    });
    try std.testing.expectEqual(@as(u128, 45), result2.bits);
}
