const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const Jit = @import("../../../src/jit/mod.zig").Jit;

const gpa = std.testing.allocator;

const Op = enum { add, sub, mul, udiv, sdiv, urem, srem, @"and", @"or", xor, shl, lshr, ashr };
const Predicate = enum { eq, ne, slt, sle, sgt, sge, ult, ule, ugt, uge };

fn reference(comptime T: type, op: Op, a: T, b: T) T {
    const info = @typeInfo(T).vector;
    const Signed = @Int(.signed, @bitSizeOf(info.child));
    const Amount = @Vector(info.len, std.math.Log2Int(info.child));
    const signed_a: @Vector(info.len, Signed) = @bitCast(a);
    const signed_b: @Vector(info.len, Signed) = @bitCast(b);
    return switch (op) {
        .add => a +% b,
        .sub => a -% b,
        .mul => a *% b,
        .udiv => a / b,
        .sdiv => @bitCast(@divTrunc(signed_a, signed_b)),
        .urem => a % b,
        .srem => @bitCast(@rem(signed_a, signed_b)),
        .@"and" => a & b,
        .@"or" => a | b,
        .xor => a ^ b,
        .shl => a << @as(Amount, @intCast(b)),
        .lshr => a >> @as(Amount, @intCast(b)),
        .ashr => @bitCast(signed_a >> @as(Amount, @intCast(b))),
    };
}

fn compare(comptime T: type, predicate: Predicate, a: T, b: T) T {
    const info = @typeInfo(T).vector;
    const Signed = @Vector(info.len, @Int(.signed, @bitSizeOf(info.child)));
    const signed_a: Signed = @bitCast(a);
    const signed_b: Signed = @bitCast(b);
    const held = switch (predicate) {
        .eq => a == b,
        .ne => a != b,
        .slt => signed_a < signed_b,
        .sle => signed_a <= signed_b,
        .sgt => signed_a > signed_b,
        .sge => signed_a >= signed_b,
        .ult => a < b,
        .ule => a <= b,
        .ugt => a > b,
        .uge => a >= b,
    };
    return @select(info.child, held, @as(T, @splat(std.math.maxInt(info.child))), @as(T, @splat(0)));
}

fn Binary(comptime T: type) type {
    return *const fn (T, T) callconv(.c) T;
}

fn checkIntegers(comptime T: type, level: u8) !void {
    const info = @typeInfo(T).vector;
    const name = std.fmt.comptimePrint("v{d}xi{d}", .{ info.len, @bitSizeOf(info.child) });

    var source: std.Io.Writer.Allocating = .init(gpa);
    defer source.deinit();
    const out = &source.writer;
    try out.writeAll("module @m {\n");
    for (std.enums.values(Op)) |op| {
        try out.print("func @{t}(%a: {s}, %b: {s}) -> {s} {{\nentry:\n", .{ op, name, name, name });
        try out.print("  %r = {t}.{s} %a, %b\n  ret %r\n}}\n", .{ op, name });
    }
    for (std.enums.values(Predicate)) |predicate| {
        try out.print("func @{t}(%a: {s}, %b: {s}) -> {s} {{\nentry:\n", .{ predicate, name, name, name });
        try out.print("  %c = icmp.{t}.{s} %a, %b\n", .{ predicate, name });
        try out.print("  %ones = splat.{s} -1\n  %zeros = splat.{s} 0\n", .{ name, name });
        try out.writeAll("  %r = select %c, %ones, %zeros\n  ret %r\n}\n");
    }
    try out.writeAll("}\n");

    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try text.parseModule(gpa, &ctx, source.written());
    var jit = Jit.init(gpa);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = level });

    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    for (0..50) |_| {
        var first: [info.len]info.child = undefined;
        var other: [info.len]info.child = undefined;
        var divisors: [info.len]info.child = undefined;
        var amounts: [info.len]info.child = undefined;
        for (&first, &other, &divisors, &amounts) |*x, *y, *divisor, *amount| {
            x.* = random.int(info.child);
            y.* = if (random.boolean()) x.* else random.int(info.child);
            // NOTE: positive and below the signed minimum's magnitude, so no quotient overflows.
            divisor.* = 1 + random.uintLessThan(info.child, std.math.maxInt(info.child) / 2);
            amount.* = random.uintLessThan(info.child, @bitSizeOf(info.child));
        }
        const a: T = first;
        const b: T = other;
        const divisor: T = divisors;
        const amount: T = amounts;
        for (std.enums.values(Op)) |op| {
            const second = switch (op) {
                .udiv, .sdiv, .urem, .srem => divisor,
                .shl, .lshr, .ashr => amount,
                else => b,
            };
            var buffer: [16]u8 = undefined;
            const symbol = try std.fmt.bufPrint(&buffer, "{t}", .{op});
            const function: Binary(T) = @ptrCast(@alignCast(jit.lookup(symbol).?));
            std.testing.expectEqual(reference(T, op, a, second), function(a, second)) catch |err| {
                std.debug.print("{t} {s} at -O{d}\n", .{ op, name, level });
                return err;
            };
        }
        for (std.enums.values(Predicate)) |predicate| {
            var buffer: [16]u8 = undefined;
            const symbol = try std.fmt.bufPrint(&buffer, "{t}", .{predicate});
            const function: Binary(T) = @ptrCast(@alignCast(jit.lookup(symbol).?));
            std.testing.expectEqual(compare(T, predicate, a, b), function(a, b)) catch |err| {
                std.debug.print("icmp.{t} {s} at -O{d}\n", .{ predicate, name, level });
                return err;
            };
        }
    }
}

test "integer vector operations match lane-wise arithmetic" {
    for ([_]u8{ 0, 2 }) |level| {
        try checkIntegers(@Vector(16, u8), level);
        try checkIntegers(@Vector(8, u16), level);
        try checkIntegers(@Vector(4, u32), level);
        try checkIntegers(@Vector(2, u64), level);
        try checkIntegers(@Vector(8, u8), level);
        try checkIntegers(@Vector(4, u16), level);
        try checkIntegers(@Vector(2, u32), level);
    }
}

fn checkFloats(comptime T: type, comptime Mask: type, level: u8) !void {
    const info = @typeInfo(T).vector;
    const bits = @bitSizeOf(info.child);
    const name = std.fmt.comptimePrint("v{d}xf{d}", .{ info.len, bits });
    const mask = std.fmt.comptimePrint("v{d}xi{d}", .{ info.len, bits });
    const operations = [_][]const u8{ "fadd", "fsub", "fmul", "fdiv" };
    const predicates = [_][]const u8{ "oeq", "olt", "ole", "ogt", "oge" };

    var source: std.Io.Writer.Allocating = .init(gpa);
    defer source.deinit();
    const out = &source.writer;
    try out.writeAll("module @m {\n");
    for (operations) |op| {
        try out.print("func @{s}(%a: {s}, %b: {s}) -> {s} {{\nentry:\n", .{ op, name, name, name });
        try out.print("  %r = {s}.{s} %a, %b\n  ret %r\n}}\n", .{ op, name });
    }
    for (predicates) |predicate| {
        try out.print("func @{s}(%a: {s}, %b: {s}) -> {s} {{\nentry:\n", .{ predicate, name, name, mask });
        try out.print("  %c = fcmp.{s}.{s} %a, %b\n", .{ predicate, name });
        try out.print("  %ones = splat.{s} -1\n  %zeros = splat.{s} 0\n", .{ mask, mask });
        try out.writeAll("  %r = select %c, %ones, %zeros\n  ret %r\n}\n");
    }
    try out.writeAll("}\n");

    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try text.parseModule(gpa, &ctx, source.written());
    var jit = Jit.init(gpa);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = level });

    var first: [info.len]info.child = undefined;
    var other: [info.len]info.child = undefined;
    for (&first, &other, 0..) |*x, *y, i| {
        x.* = @floatFromInt(i + 3);
        y.* = if (i % 2 == 0) x.* else 1.5;
    }
    if (info.len > 2) first[2] = std.math.nan(info.child);
    const a: T = first;
    const b: T = other;

    const expected_values = [_]T{ a + b, a - b, a * b, a / b };
    for (operations, expected_values) |op, expected| {
        const function: Binary(T) = @ptrCast(@alignCast(jit.lookup(op).?));
        const got: Mask = @bitCast(function(a, b));
        try std.testing.expectEqual(@as(Mask, @bitCast(expected)), got);
    }
    const expected_masks = [_]@Vector(info.len, bool){ a == b, a < b, a <= b, a > b, a >= b };
    for (predicates, expected_masks) |predicate, held| {
        const function: *const fn (T, T) callconv(.c) Mask = @ptrCast(@alignCast(jit.lookup(predicate).?));
        const expected = @select(std.meta.Child(Mask), held, @as(Mask, @splat(std.math.maxInt(std.meta.Child(Mask)))), @as(Mask, @splat(0)));
        try std.testing.expectEqual(expected, function(a, b));
    }
}

test "floating vector operations match lane-wise arithmetic" {
    for ([_]u8{ 0, 2 }) |level| {
        try checkFloats(@Vector(4, f32), @Vector(4, u32), level);
        try checkFloats(@Vector(2, f64), @Vector(2, u64), level);
        try checkFloats(@Vector(2, f32), @Vector(2, u32), level);
    }
}

const V = @Vector(4, u32);

fn hostSum(a: V, b: V, c: V, d: V, e: V, f: V, g: V, h: V, i: V, x: u64, j: V) callconv(.c) V {
    const weighted = a +% b *% @as(V, @splat(2)) +% c +% d +% e +% f +% g +% h +% i *% @as(V, @splat(100));
    return weighted +% j *% @as(V, @splat(1000)) +% @as(V, @splat(@truncate(x)));
}

test "vectors pass in registers and on the stack in both directions" {
    const source =
        \\module @m {
        \\func @forward(%a: v4xi32, %b: v4xi32, %c: v4xi32, %d: v4xi32, %e: v4xi32, %f: v4xi32, %g: v4xi32, %h: v4xi32, %i: v4xi32, %x: i64, %j: v4xi32, %host: ptr) -> v4xi32 {
        \\entry:
        \\  %first = call.v4xi32 %host(%a, %b, %c, %d, %e, %f, %g, %h, %i, %x, %j)
        \\  %second = call.v4xi32 %host(%j, %i, %h, %g, %f, %e, %d, %c, %b, %x, %a)
        \\  %sum = add.v4xi32 %first, %second
        \\  %kept = add.v4xi32 %sum, %a
        \\  ret %kept
        \\}
        \\}
    ;
    const Forward = *const fn (V, V, V, V, V, V, V, V, V, u64, V, *const @TypeOf(hostSum)) callconv(.c) V;
    var values: [10]V = undefined;
    for (&values, 0..) |*value, i| value.* = .{ @intCast(i), @intCast(i + 10), @intCast(i * 7), 1 };
    const v = values;
    const expected = hostSum(v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7], v[8], 5, v[9]) +%
        hostSum(v[9], v[8], v[7], v[6], v[5], v[4], v[3], v[2], v[1], 5, v[0]) +% v[0];

    for ([_]u8{ 0, 2 }) |level| {
        var ctx = try ir.Context.init(gpa);
        defer ctx.deinit();
        const module = try text.parseModule(gpa, &ctx, source);
        var jit = Jit.init(gpa);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = level });
        const forward: Forward = @ptrCast(@alignCast(jit.lookup("forward").?));
        try std.testing.expectEqual(expected, forward(v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7], v[8], 5, v[9], &hostSum));
    }
}

test "a shift count chosen at run time is not taken for a constant" {
    const source =
        \\module @m {
        \\func @shift(%a: v4xi32, %count: i32) -> v4xi32 {
        \\entry:
        \\  %width = const.i32 32
        \\  %last = const.i32 31
        \\  %inside = icmp.ult.i32 %count, %width
        \\  %clamped = select %inside, %count, %last
        \\  %amounts = splat.v4xi32 %clamped
        \\  %r = shl.v4xi32 %a, %amounts
        \\  ret %r
        \\}
        \\}
    ;
    const V4 = @Vector(4, u32);
    for ([_]u8{ 0, 2 }) |level| {
        var ctx = try ir.Context.init(gpa);
        defer ctx.deinit();
        const module = try text.parseModule(gpa, &ctx, source);
        var jit = Jit.init(gpa);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = level });
        const shift: *const fn (V4, u32) callconv(.c) V4 = @ptrCast(@alignCast(jit.lookup("shift").?));
        const value: V4 = .{ 1, 2, 3, 0x80000001 };
        try std.testing.expectEqual(value << @as(@Vector(4, u5), @splat(3)), shift(value, 3));
        try std.testing.expectEqual(value, shift(value, 0));
    }
}
