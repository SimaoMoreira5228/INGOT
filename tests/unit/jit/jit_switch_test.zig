const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const Jit = @import("../../../src/jit/mod.zig").Jit;

const alloc = std.testing.allocator;

test "a switch dispatched through a jump table picks the right case" {
    // NOTE: eight bits wide, with a hole at 5 and edges that need register moves.
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx,
        \\func @pick(%x: i64, %a: i64, %b: i64) -> i64 {
        \\entry:
        \\  %v = trunc.i8 %x
        \\  switch %v, other, 1 first(%a, %b), 2 first(%b, %a), 3 second, 4 third, 6 first(%a, %a), 7 second, 8 third, 9 second, 10 third
        \\first(%p: i64, %q: i64):
        \\  %d = sub.i64 %p, %q
        \\  ret %d
        \\second:
        \\  %s = add.i64 %a, %b
        \\  ret %s
        \\third:
        \\  %m = mul.i64 %a, %b
        \\  ret %m
        \\other:
        \\  %o = xor.i64 %a, %x
        \\  ret %o
        \\}
        \\
    );

    var jit = Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{});
    const Pick = *const fn (i64, i64, i64) callconv(.c) i64;
    const pick: Pick = @ptrCast(@alignCast(jit.lookup("pick") orelse return error.TestUnexpectedResult));

    const a = 100;
    const b = 7;
    var x: i64 = -3;
    while (x < 300) : (x += 1) {
        const expected: i64 = switch (@as(u8, @truncate(@as(u64, @bitCast(x))))) {
            1 => a - b,
            2 => b - a,
            3, 7, 9 => a + b,
            4, 8, 10 => a * b,
            6 => 0,
            else => a ^ x,
        };
        try std.testing.expectEqual(expected, pick(x, a, b));
    }
}
