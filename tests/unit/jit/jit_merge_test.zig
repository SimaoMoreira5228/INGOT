const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const Jit = @import("../../../src/jit/mod.zig").Jit;

const alloc = std.testing.allocator;

test "byte loads and stores keep their meaning once merged" {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(alloc);
    for ([_]bool{ false, true }) |big| {
        const name = if (big) "big" else "little";
        try source.print(alloc, "func @read_{s}(%p: ptr) -> i32 {{\nentry:\n", .{name});
        for (0..4) |i| {
            const shift = if (big) 24 - i * 8 else i * 8;
            try source.print(alloc,
                \\  %at{d} = const.i64 {d}
                \\  %p{d} = ptradd %p, %at{d}
                \\  %b{d} = load.i8 %p{d}
                \\  %w{d} = zext.i32 %b{d}
                \\  %by{d} = const.i32 {d}
                \\  %s{d} = shl.i32 %w{d}, %by{d}
                \\
            , .{ i, i + 1, i, i, i, i, i, i, i, shift, i, i, i });
        }
        // NOTE: the ORs sit in a later block than the loads, as they can after inlining.
        try source.appendSlice(alloc,
            \\  br join
            \\join:
            \\  %x = or.i32 %s0, %s1
            \\  %y = or.i32 %s2, %s3
            \\  %r = or.i32 %x, %y
            \\  ret %r
            \\}
            \\
        );
        try source.print(alloc, "func @write_{s}(%p: ptr, %v: i32) -> void {{\nentry:\n", .{name});
        for (0..4) |i| {
            const shift = if (big) 24 - i * 8 else i * 8;
            try source.print(alloc,
                \\  %at{d} = const.i64 {d}
                \\  %p{d} = ptradd %p, %at{d}
                \\  %by{d} = const.i32 {d}
                \\  %s{d} = lshr.i32 %v, %by{d}
                \\  %b{d} = trunc.i8 %s{d}
                \\  store.i8 %p{d}, %b{d}
                \\
            , .{ i, i + 1, i, i, i, shift, i, i, i, i, i, i });
        }
        try source.appendSlice(alloc, "  ret\n}\n");
    }

    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source.items);
    var jit = Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{});
    const Read = *const fn ([*]const u8) callconv(.c) u32;
    const Write = *const fn ([*]u8, u32) callconv(.c) void;

    const bytes = [_]u8{ 0xee, 0x81, 0x92, 0xa3, 0xb4, 0xee };
    inline for (.{ .{ "little", std.builtin.Endian.little }, .{ "big", std.builtin.Endian.big } }) |case| {
        const read: Read = @ptrCast(@alignCast(jit.lookup("read_" ++ case[0]) orelse return error.TestUnexpectedResult));
        const write: Write = @ptrCast(@alignCast(jit.lookup("write_" ++ case[0]) orelse return error.TestUnexpectedResult));
        try std.testing.expectEqual(std.mem.readInt(u32, bytes[1..5], case[1]), read(&bytes));
        var out: [6]u8 = @splat(0xee);
        write(&out, std.mem.readInt(u32, bytes[1..5], case[1]));
        try std.testing.expectEqualSlices(u8, &bytes, &out);
    }
}
