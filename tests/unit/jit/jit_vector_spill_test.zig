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
        0, 6 => a +% b,
        1 => a -% b,
        2, 7 => a ^ b,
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

const floats = 14;
const cases = 8;
const picks = [cases][]const u8{ "add", "sub", "xor", "and", "or", "mul", "add", "xor" };
const words = 16;
const first_case = 100;

// NOTE: a jump table parks a general register in a vector register, which no value may be using.
fn picked(which: usize, a: u64, b: u64) u64 {
    return switch (which) {
        0, 6 => a +% b,
        1 => a -% b,
        2, 7 => a ^ b,
        3 => a & b,
        4 => a | b,
        5 => a *% b,
        else => 0,
    };
}

fn switching(source: *std.ArrayList(u8)) !void {
    try source.print(gpa, "func @g(%in: ptr, %which: i64, %out: ptr) -> f64 {{\nentry:\n", .{});
    for (0..floats) |i| {
        try source.print(gpa, "  %o{d} = const.i64 {d}\n  %p{d} = ptradd %in, %o{d}\n", .{ i, i * 8, i, i });
        try source.print(gpa, "  %v{d} = load.f64 %p{d}, align 8\n", .{ i, i });
    }
    for (0..words) |i| {
        try source.print(gpa, "  %io{d} = const.i64 {d}\n  %ip{d} = ptradd %in, %io{d}\n", .{ i, i * 8, i, i });
        try source.print(gpa, "  %w{d} = load.i64 %ip{d}, align 8\n", .{ i, i });
    }
    try source.print(gpa, "  %zero = const.i64 0\n  switch %which, other", .{});
    for (0..cases) |i| {
        try source.print(gpa, ", {d} c{d}", .{ first_case + i, i });
    }
    try source.print(gpa, "\nother:\n  br done(%zero)\n", .{});
    for (0..cases) |i| {
        try source.print(gpa, "c{d}:\n  %n{d} = {s}.i64 %w1, %w2\n  store.i64 %out, %n{d}, align 8\n  br done(%n{d})\n", .{ i, i, picks[i], i, i });
    }
    try source.print(gpa, "done(%k: i64):\n  %a0 = sitofp.f64 %k\n", .{});
    for (0..floats) |i| {
        try source.print(gpa, "  %a{d} = fadd.f64 %a{d}, %v{d}\n", .{ i + 1, i, i });
    }
    try source.print(gpa, "  %b0 = add.i64 %k, %w0\n", .{});
    for (1..words) |i| {
        try source.print(gpa, "  %b{d} = xor.i64 %b{d}, %w{d}\n", .{ i, i - 1, i });
    }
    try source.print(gpa, "  %f = sitofp.f64 %b{d}\n  %r = fadd.f64 %a{d}, %f\n  ret %r\n}}\n", .{
        words - 1,
        floats,
    });
}

test "a jump table leaves the values in vector registers alone" {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);
    try switching(&source);

    var input: [words]u64 = undefined;
    for (&input, 0..) |*word, at| {
        const value: f64 = @floatFromInt(at * 100 + 1);
        word.* = @bitCast(value);
    }

    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try text.parseModule(gpa, &ctx, source.items);
    var jit = Jit.init(gpa);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = 2 });
    const g: *const fn (*const [words]u64, i64, *u64) callconv(.c) f64 = @ptrCast(@alignCast(jit.lookup("g").?));

    for (0..cases + 1) |which| {
        const chosen: i64 = @bitCast(picked(which, input[1], input[2]));
        var mixed = chosen +% @as(i64, @bitCast(input[0]));
        for (input[1..]) |word| mixed ^= @bitCast(word);
        var sum: f64 = @floatFromInt(chosen);
        for (input[0..floats]) |word| sum += @as(f64, @bitCast(word));
        const expected = sum + @as(f64, @floatFromInt(mixed));
        var stored: u64 = 0;
        try std.testing.expectEqual(expected, g(&input, @intCast(first_case + which), &stored));
        try std.testing.expectEqual(@as(u64, @bitCast(chosen)), stored);
    }
}
