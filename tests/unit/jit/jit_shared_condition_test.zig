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

test "a comparison of a widened bool with zero keeps its negation" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx,
        \\func @f(%x: i32) -> i32 {
        \\entry:
        \\  %two = const.i32 2
        \\  %big = icmp.sge.i32 %x, %two
        \\  %wide = zext.i32 %big
        \\  %zero = const.i32 0
        \\  %not = icmp.eq.i32 %wide, %zero
        \\  %again = zext.i32 %not
        \\  %set = icmp.ne.i32 %again, %zero
        \\  brif %set, small, large
        \\small:
        \\  %a = const.i32 10
        \\  ret %a
        \\large:
        \\  %b = const.i32 20
        \\  ret %b
        \\}
        \\
    );

    var jit = Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = 0 });
    const F = *const fn (i32) callconv(.c) i32;
    const f: F = @ptrCast(@alignCast(jit.lookup("f") orelse return error.TestUnexpectedResult));

    try std.testing.expectEqual(@as(i32, 10), f(0));
    try std.testing.expectEqual(@as(i32, 20), f(5));
}

test "zero arguments made between a comparison and its branch keep the flags" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx,
        \\func @f(%x: i64, %limit: i64) -> i64 {
        \\entry:
        \\  %big = icmp.sgt.i64 %x, %limit
        \\  %zero = const.i64 0
        \\  %ten = const.i64 10
        \\  brif %big, join(%zero, %ten), join(%ten, %zero)
        \\join(%a: i64, %b: i64):
        \\  %tens = mul.i64 %a, %ten
        \\  %r = add.i64 %tens, %b
        \\  ret %r
        \\}
        \\
    );

    var jit = Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = 0 });
    const F = *const fn (i64, i64) callconv(.c) i64;
    const f: F = @ptrCast(@alignCast(jit.lookup("f") orelse return error.TestUnexpectedResult));

    try std.testing.expectEqual(@as(i64, 10), f(5, 3));
    try std.testing.expectEqual(@as(i64, 100), f(3, 5));
}
