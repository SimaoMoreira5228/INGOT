const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const opt = @import("../../../src/opt/mod.zig");
const Jit = @import("../../../src/jit/mod.zig").Jit;

const alloc = std.testing.allocator;

const source =
    \\func @update(%p: ptr, %v: i32) -> void {
    \\entry:
    \\  %one = const.i32 1
    \\  %big = const.i32 100000
    \\  %eight = const.i64 4
    \\  %q = ptradd %p, %eight
    \\  %a = load.i32 %p, align 4
    \\  %a1 = add.i32 %a, %one
    \\  store.i32 %p, %a1, align 4
    \\  %b = load.i32 %q, align 4
    \\  %b1 = sub.i32 %b, %v
    \\  store.i32 %q, %b1, align 4
    \\  %c = load.i32 %p, align 4
    \\  %c1 = xor.i32 %c, %big
    \\  store.i32 %p, %c1, align 4
    \\  ret
    \\}
    \\func @operate(%p: ptr, %v: i64) -> i64 {
    \\entry:
    \\  %a = load.i64 %p, align 8
    \\  %s = sub.i64 %v, %a
    \\  %b = load.i64 %p, align 8
    \\  %m = mul.i64 %s, %b
    \\  %c = load.i64 %p, align 8
    \\  %r = add.i64 %c, %m
    \\  ret %r
    \\}
    \\func @compare(%p: ptr, %v: i32) -> i32 {
    \\entry:
    \\  %zero = const.i32 0
    \\  %one = const.i32 1
    \\  %two = const.i32 2
    \\  %four = const.i32 4
    \\  %minus = const.i8 -3
    \\  %limit = const.i32 1000
    \\  %at = const.i64 4
    \\  %q = ptradd %p, %at
    \\  %a = load.i8 %p, align 1
    \\  %lt = icmp.slt.i8 %a, %minus
    \\  %first = select %lt, %one, %zero
    \\  %b = load.i8 %p, align 1
    \\  %above = icmp.ugt.i8 %b, %minus
    \\  %second = select %above, %two, %zero
    \\  %c = load.i32 %q, align 4
    \\  %less = icmp.slt.i32 %v, %c
    \\  %third = select %less, %four, %zero
    \\  %d = load.i32 %q, align 4
    \\  %big = icmp.ugt.i32 %d, %limit
    \\  %fourth = select %big, %limit, %zero
    \\  %x = add.i32 %first, %second
    \\  %y = add.i32 %third, %fourth
    \\  %r = add.i32 %x, %y
    \\  ret %r
    \\}
    \\func @ranges(%c: i8, %n: i32) -> i32 {
    \\entry:
    \\  %zero = const.i32 0
    \\  %one = const.i32 1
    \\  %two = const.i32 2
    \\  %four = const.i32 4
    \\  %low = const.i8 48
    \\  %high = const.i8 57
    \\  %upper = const.i8 69
    \\  %lower = const.i8 101
    \\  %from = const.i32 -5
    \\  %to = const.i32 9
    \\  %a = icmp.uge.i8 %c, %low
    \\  %a32 = zext.i32 %a
    \\  %b = icmp.ule.i8 %c, %high
    \\  %b32 = zext.i32 %b
    \\  %both = and.i32 %a32, %b32
    \\  %digit = icmp.ne.i32 %both, %zero
    \\  %first = select %digit, %one, %zero
    \\  %e = icmp.eq.i8 %c, %upper
    \\  %f = icmp.eq.i8 %c, %lower
    \\  %either = or.i1 %e, %f
    \\  %second = select %either, %two, %zero
    \\  %g = icmp.slt.i32 %n, %from
    \\  %h = icmp.sgt.i32 %n, %to
    \\  %outside = or.i1 %g, %h
    \\  %third = select %outside, %four, %zero
    \\  %x = add.i32 %first, %second
    \\  %r = add.i32 %x, %third
    \\  ret %r
    \\}
;

test "conditions and memory operands keep their meaning" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    try opt.optimizeModule(alloc, module, 2);

    var jit = Jit.init(alloc);
    defer jit.deinit();
    jit.addModule(module, .{ .opt_level = 2 }) catch |err| switch (err) {
        error.Unsupported => return error.SkipZigTest,
        else => return err,
    };
    const Update = *const fn (*[2]i32, i32) callconv(.c) void;
    const Operate = *const fn (*const i64, i64) callconv(.c) i64;
    const Compare = *const fn (*const [2]i32, i32) callconv(.c) i32;
    const Ranges = *const fn (u8, i32) callconv(.c) i32;
    const update: Update = @ptrCast(@alignCast(jit.lookup("update") orelse return error.TestUnexpectedResult));
    const operate: Operate = @ptrCast(@alignCast(jit.lookup("operate") orelse return error.TestUnexpectedResult));
    const compare: Compare = @ptrCast(@alignCast(jit.lookup("compare") orelse return error.TestUnexpectedResult));
    const ranges: Ranges = @ptrCast(@alignCast(jit.lookup("ranges") orelse return error.TestUnexpectedResult));

    var cells = [2]i32{ 41, 7 };
    update(&cells, 9);
    try std.testing.expectEqual([2]i32{ 42 ^ 100000, -2 }, cells);

    const stored: i64 = 1234567;
    try std.testing.expectEqual(stored +% (50 -% stored) *% stored, operate(&stored, 50));

    for ([_]i32{ 0, 1, -1, 127, -128, -3, -4, 1000, 1001, std.math.minInt(i32) }) |first| {
        for ([_]i32{ -1, 5, 2000 }) |second| {
            const memory = [2]i32{ first, second };
            const byte: u8 = @truncate(@as(u32, @bitCast(first)));
            var expected: i32 = 0;
            if (@as(i8, @bitCast(byte)) < -3) expected += 1;
            if (byte > 253) expected += 2;
            if (7 < second) expected += 4;
            if (@as(u32, @bitCast(second)) > 1000) expected += 1000;
            try std.testing.expectEqual(expected, compare(&memory, 7));
        }
    }

    for (0..256) |c| {
        const byte: u8 = @intCast(c);
        for ([_]i32{ std.math.minInt(i32), -6, -5, 0, 9, 10, std.math.maxInt(i32) }) |n| {
            var expected: i32 = 0;
            if (byte >= 48 and byte <= 57) expected += 1;
            if (byte == 'E' or byte == 'e') expected += 2;
            if (n < -5 or n > 9) expected += 4;
            try std.testing.expectEqual(expected, ranges(byte, n));
        }
    }
}
