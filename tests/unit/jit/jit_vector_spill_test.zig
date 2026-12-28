const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const Jit = @import("../../../src/jit/mod.zig").Jit;
const host_cpu = @import("../../../src/jit/host_cpu.zig");

const gpa = std.testing.allocator;

const live = 24;
const lanes = 8;
const ops = [_][]const u8{ "add", "sub", "xor", "and", "or", "mul" };

fn apply(op: usize, a: u32, b: u32) u32 {
    return switch (op) {
        0 => a +% b,
        1 => a -% b,
        2 => a ^ b,
        3 => a & b,
        4 => a | b,
        else => a *% b,
    };
}

// NOTE: more vectors are live than there are registers, and each is used on both sides of an operation.
fn program(source: *std.ArrayList(u8)) !void {
    try source.print(gpa, "func @f(%in: ptr, %out: ptr) -> void {{\nentry:\n", .{});
    for (0..live) |i| {
        try source.print(gpa, "  %o{d} = const.i64 {d}\n  %p{d} = ptradd %in, %o{d}\n", .{ i, i * 32, i, i });
        try source.print(gpa, "  %v{d} = load.v8xi32 %p{d}, align 4\n", .{ i, i });
    }
    for (0..live) |i| {
        const op = ops[i % ops.len];
        try source.print(gpa, "  %r{d} = {s}.v8xi32 %v{d}, %v{d}\n", .{ i, op, i, (i + 7) % live });
    }
    for (0..live) |i| {
        try source.print(gpa, "  %s{d} = sub.v8xi32 %v{d}, %r{d}\n", .{ i, live - 1 - i, i });
        try source.print(gpa, "  %q{d} = ptradd %out, %o{d}\n  store.v8xi32 %q{d}, %s{d}, align 4\n", .{ i, i, i, i });
    }
    try source.print(gpa, "  ret\n}}\n", .{});
}

test "vector operations read spilled operands on either side" {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);
    try program(&source);

    var input: [live * lanes]u32 = undefined;
    for (&input, 0..) |*word, i| {
        word.* = @truncate((i + 1) *% 0x9e3779b9);
    }

    for ([_]bool{ false, true }) |avx2| {
        if (avx2 and !host_cpu.hasAvx2()) continue;
        var ctx = try ir.Context.init(gpa);
        defer ctx.deinit();
        const module = try text.parseModule(gpa, &ctx, source.items);
        var jit = Jit.init(gpa);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = 2, .features = .{ .avx2 = avx2 } });
        const f: *const fn (*const [live * lanes]u32, *[live * lanes]u32) callconv(.c) void =
            @ptrCast(@alignCast(jit.lookup("f").?));

        var out: [live * lanes]u32 = undefined;
        f(&input, &out);
        for (out, 0..) |got, i| {
            const vector = i / lanes;
            const lane = i % lanes;
            const other = input[(vector + 7) % live * lanes + lane];
            const result = apply(vector % ops.len, input[vector * lanes + lane], other);
            try std.testing.expectEqual(input[(live - 1 - vector) * lanes + lane] -% result, got);
        }
    }
}
