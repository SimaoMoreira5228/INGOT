const std = @import("std");
const builtin = @import("builtin");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const Jit = @import("../../../src/jit/mod.zig").Jit;

const alloc = std.testing.allocator;

const Kernel = *const fn (*const anyopaque, *const anyopaque, *anyopaque) callconv(.c) void;

test "x86 byte and halfword lanes compute like scalars" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;

    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx,
        \\func @bytes(%a: ptr, %b: ptr, %o: ptr) -> void {
        \\entry:
        \\  %x = load.v16xi8 %a, align 16
        \\  %y = load.v16xi8 %b, align 16
        \\  %lane = extract.15 %y
        \\  %s = splat.v16xi8 %lane
        \\  %d = sub.v16xi8 %x, %s
        \\  %p = shuffle.v16xi8 %d, %y, [0, 17, 2, 19, 4, 21, 6, 23, 8, 25, 10, 27, 12, 29, 14, 31]
        \\  %q = insert.3.v16xi8 %p, 99
        \\  %r = add.v16xi8 %q, %x
        \\  store.v16xi8 %o, %r, align 16
        \\  ret
        \\}
        \\func @halves(%a: ptr, %b: ptr, %o: ptr) -> void {
        \\entry:
        \\  %x = load.v8xi16 %a, align 16
        \\  %y = load.v8xi16 %b, align 16
        \\  %m = mul.v8xi16 %x, %y
        \\  %lane = extract.7 %x
        \\  %s = splat.v8xi16 %lane
        \\  %r = add.v8xi16 %m, %s
        \\  store.v8xi16 %o, %r, align 16
        \\  ret
        \\}
        \\
    );

    var jit = Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{});
    const bytes: Kernel = @ptrCast(@alignCast(jit.lookup("bytes") orelse return error.TestUnexpectedResult));
    const halves: Kernel = @ptrCast(@alignCast(jit.lookup("halves") orelse return error.TestUnexpectedResult));

    var random = std.Random.DefaultPrng.init(1);
    for (0..64) |_| {
        var a: [16]u8 align(16) = undefined;
        var b: [16]u8 align(16) = undefined;
        var out: [16]u8 align(16) = undefined;
        random.random().bytes(&a);
        random.random().bytes(&b);
        bytes(&a, &b, &out);
        for (0..16) |i| {
            var picked: u8 = if (i % 2 == 0) a[i] -% b[15] else b[i];
            if (i == 3) picked = 99;
            try std.testing.expectEqual(picked +% a[i], out[i]);
        }

        var c: [8]u16 align(16) = undefined;
        var d: [8]u16 align(16) = undefined;
        var wide: [8]u16 align(16) = undefined;
        random.random().bytes(std.mem.asBytes(&c));
        random.random().bytes(std.mem.asBytes(&d));
        halves(&c, &d, &wide);
        for (0..8) |i| try std.testing.expectEqual(c[i] *% d[i] +% c[7], wide[i]);
    }
}
