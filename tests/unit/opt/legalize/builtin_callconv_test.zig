const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");

const alloc = std.testing.allocator;

const source =
    \\func fast @double(%x: i64) -> i64 {
    \\entry:
    \\  %r = add.i64 %x, %x
    \\  ret %r
    \\}
    \\
    \\func cold @quad(%x: i64) -> i64 {
    \\entry:
    \\  %d = call.i64 fast @double(%x)
    \\  %r = call.i64 fast @double(%d)
    \\  ret %r
    \\}
    \\
;

test "jit compiles the fast and cold conventions" {
    for ([_]u8{ 0, 2 }) |opt_level| {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const module = try text.parseModule(alloc, &ctx, source);

        var jit = jit_mod.Jit.init(alloc);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = opt_level });

        const Quad = *const fn (i64) callconv(.c) i64;
        const quad: Quad = @ptrCast(@alignCast(jit.lookup("quad").?));
        try std.testing.expectEqual(44, quad(11));
    }
}
