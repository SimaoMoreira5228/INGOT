const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const optimize = @import("../../../../src/opt/mod.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");

const alloc = std.testing.allocator;

test "a fixed size memcmp tested against zero becomes loads" {
    for ([_]usize{ 1, 2, 4, 8, 16 }) |length| {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const source = try std.fmt.allocPrint(alloc,
            \\func @f(%a: ptr, %b: ptr) -> i32 {{
            \\entry:
            \\  %n = const.i64 {d}
            \\  %r = call.i32 @memcmp(%a, %b, %n)
            \\  %z = const.i32 0
            \\  %equal = icmp.eq.i32 %r, %z
            \\  %wide = zext.i32 %equal
            \\  ret %wide
            \\}}
        , .{length});
        defer alloc.free(source);
        const module = try text.parseModule(alloc, &ctx, source);
        try optimize.optimizeModuleWithOptions(alloc, module, 2, .{ .unaligned_memory = true });
        try verifier.verifyModule(alloc, module);

        const printed = try text.printModule(alloc, module);
        defer alloc.free(printed);
        try std.testing.expect(std.mem.indexOf(u8, printed, "call") == null);

        var jit = jit_mod.Jit.init(alloc);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = 2 });
        const address = jit.lookup("f") orelse return error.MissingFunction;
        const equal: *const fn ([*]const u8, [*]const u8) callconv(.c) i32 = @ptrCast(@alignCast(address));

        const lhs: [17]u8 = @splat(5);
        var rhs: [17]u8 = @splat(5);
        rhs[16] = 6;
        try std.testing.expectEqual(@as(i32, 1), equal(&lhs, &rhs));
        for (0..length) |index| {
            rhs[index] = 4;
            try std.testing.expectEqual(@as(i32, 0), equal(&lhs, &rhs));
            rhs[index] = 5;
        }
    }
}

test "a memcmp whose order is used stays a call" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx,
        \\func @f(%a: ptr, %b: ptr) -> i32 {
        \\entry:
        \\  %n = const.i64 4
        \\  %r = call.i32 @memcmp(%a, %b, %n)
        \\  ret %r
        \\}
    );
    try optimize.optimizeModuleWithOptions(alloc, module, 2, .{ .unaligned_memory = true });

    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "@memcmp") != null);
}
