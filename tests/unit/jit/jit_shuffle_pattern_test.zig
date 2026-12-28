const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const Jit = @import("../../../src/jit/mod.zig").Jit;
const host_cpu = @import("../../../src/jit/host_cpu.zig");

const gpa = std.testing.allocator;

// NOTE: the masks of every single-instruction form, with the sources both ways round.
fn unpackMask(comptime T: type, comptime bytes: usize, high: bool, first: usize) [bytes / @sizeOf(T)]u32 {
    const lanes = bytes / @sizeOf(T);
    const per_half: usize = 16 / @sizeOf(T);
    var mask: [lanes]u32 = undefined;
    for (&mask, 0..) |*lane, i| {
        const source = first ^ (i % per_half % 2);
        const base = i / per_half * per_half + if (high) per_half / 2 else 0;
        lane.* = @intCast(source * lanes + base + i % per_half / 2);
    }
    return mask;
}

fn dwordMask(comptime bytes: usize, order: u8, first: usize) [bytes / 4]u32 {
    var mask: [bytes / 4]u32 = undefined;
    for (&mask, 0..) |*lane, i| {
        const pick = order >> @intCast(i % 4 * 2) & 3;
        lane.* = @intCast(first * (bytes / 4) + i / 4 * 4 + pick);
    }
    return mask;
}

fn check(comptime T: type, comptime bytes: usize, avx2: bool, mask: [bytes / @sizeOf(T)]u32) !void {
    const lanes = bytes / @sizeOf(T);
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);
    const name = std.fmt.comptimePrint("v{d}xi{d}", .{ lanes, @bitSizeOf(T) });
    try source.print(gpa, "func @f(%a: ptr, %b: ptr, %out: ptr) -> void {{\nentry:\n  %x = load.{s} %a, align 1\n  %y = load.{s} %b, align 1\n  %r = shuffle.{s} %x, %y, [", .{ name, name, name });
    for (mask, 0..) |lane, i| try source.print(gpa, "{s}{d}", .{ if (i == 0) "" else ", ", lane });
    try source.print(gpa, "]\n  store.{s} %out, %r, align 1\n  ret\n}}\n", .{name});

    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try text.parseModule(gpa, &ctx, source.items);
    var jit = Jit.init(gpa);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = 2, .features = .{ .avx2 = avx2 } });
    const f: *const fn (*const [lanes]T, *const [lanes]T, *[lanes]T) callconv(.c) void =
        @ptrCast(@alignCast(jit.lookup("f").?));

    var a: [lanes]T = undefined;
    var b: [lanes]T = undefined;
    var out: [lanes]T = undefined;
    for (&a, &b, 0..) |*x, *y, i| {
        x.* = @intCast(i + 1);
        y.* = @intCast(i + 100);
    }
    f(&a, &b, &out);
    for (mask, out) |lane, got| {
        try std.testing.expectEqual(if (lane < lanes) a[lane] else b[lane - lanes], got);
    }
}

fn checkUnpacks(comptime bytes: usize, avx2: bool) !void {
    for ([_]bool{ false, true }) |high| {
        for ([_]usize{ 0, 1 }) |first| {
            try check(u8, bytes, avx2, unpackMask(u8, bytes, high, first));
            try check(u16, bytes, avx2, unpackMask(u16, bytes, high, first));
            try check(u32, bytes, avx2, unpackMask(u32, bytes, high, first));
            try check(u64, bytes, avx2, unpackMask(u64, bytes, high, first));
        }
    }
}

test "shuffles that x86 has one instruction for pick the right lanes" {
    try checkUnpacks(16, false);
    var order: usize = 0;
    while (order < 256) : (order += 27) {
        for ([_]usize{ 0, 1 }) |first| {
            try check(u32, 16, false, dwordMask(16, @intCast(order), first));
        }
    }

    if (!host_cpu.hasAvx2()) return;
    try checkUnpacks(16, true);
    try checkUnpacks(32, true);
    order = 0;
    while (order < 256) : (order += 27) {
        for ([_]usize{ 0, 1 }) |first| {
            try check(u32, 32, true, dwordMask(32, @intCast(order), first));
        }
    }
    for (0..4) |low| {
        for (0..4) |upper| {
            var mask: [4]u32 = undefined;
            const halves = [_]u32{ @intCast(low * 2), @intCast(upper * 2) };
            for (&mask, 0..) |*lane, i| lane.* = halves[i / 2] + @as(u32, @intCast(i % 2));
            try check(u64, 32, true, mask);
        }
    }
}
