const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const Jit = @import("../../../src/jit/mod.zig").Jit;

const alloc = std.testing.allocator;

test "a comparison read after its block is threaded away keeps its value" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx,
        \\func @f(%x: i32) -> i32 {
        \\entry:
        \\  %zero = const.i32 0
        \\  %nonzero = icmp.ne.i32 %x, %zero
        \\  brif %nonzero, yes, join(%zero)
        \\yes:
        \\  %one = const.i32 1
        \\  br join(%one)
        \\join(%p: i32):
        \\  %set = icmp.ne.i32 %p, %zero
        \\  brif %set, taken, other
        \\taken:
        \\  br done
        \\other:
        \\  br done
        \\done:
        \\  %wide = zext.i32 %set
        \\  %seven = const.i32 7
        \\  %r = mul.i32 %wide, %seven
        \\  ret %r
        \\}
        \\
    );

    var jit = Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = 1 });
    const F = *const fn (i32) callconv(.c) i32;
    const f: F = @ptrCast(@alignCast(jit.lookup("f") orelse return error.TestUnexpectedResult));

    try std.testing.expectEqual(@as(i32, 7), f(5));
    try std.testing.expectEqual(@as(i32, 0), f(0));
}
