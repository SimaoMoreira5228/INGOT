const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const object = @import("../../../src/emit/mod.zig");
const Jit = @import("../../../src/jit/mod.zig").Jit;
const host_cpu = @import("../../../src/jit/host_cpu.zig");

const gpa = std.testing.allocator;

const Op = enum { add, sub, mul, @"and", @"or", xor, shl, lshr, ashr };
const FloatOp = enum { fadd, fsub, fmul, fdiv };
const Predicate = enum { eq, ne, slt, sle, sgt, sge, ult, ule, ugt, uge };

fn reference(comptime T: type, op: Op, a: T, b: T) T {
    const info = @typeInfo(T).vector;
    const Signed = @Vector(info.len, @Int(.signed, @bitSizeOf(info.child)));
    const Amount = @Vector(info.len, std.math.Log2Int(info.child));
    const amount: Amount = @intCast(b & @as(T, @splat(@bitSizeOf(info.child) - 1)));
    return switch (op) {
        .add => a +% b,
        .sub => a -% b,
        .mul => a *% b,
        .@"and" => a & b,
        .@"or" => a | b,
        .xor => a ^ b,
        .shl => a << amount,
        .lshr => a >> amount,
        .ashr => @bitCast(@as(Signed, @bitCast(a)) >> amount),
    };
}

fn holds(comptime T: type, predicate: Predicate, a: T, b: T) @Vector(@typeInfo(T).vector.len, bool) {
    const info = @typeInfo(T).vector;
    const Signed = @Vector(info.len, @Int(.signed, @bitSizeOf(info.child)));
    const signed_a: Signed = @bitCast(a);
    const signed_b: Signed = @bitCast(b);
    return switch (predicate) {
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
}

fn randomVector(comptime T: type, random: std.Random) T {
    const info = @typeInfo(T).vector;
    var lanes: [info.len]info.child = undefined;
    for (&lanes) |*lane| {
        lane.* = if (random.boolean()) random.int(info.child) else random.uintLessThan(info.child, 4);
    }
    return lanes;
}

fn Binary(comptime T: type) type {
    return *const fn (*const T, *const T, *T) callconv(.c) void;
}

const Harness = struct {
    ctx: ir.Context,
    jit: Jit,

    fn init(self: *Harness, source: []const u8, options: object.CompileOptions) !void {
        self.ctx = try ir.Context.init(gpa);
        errdefer self.ctx.deinit();
        const module = try text.parseModule(gpa, &self.ctx, source);
        self.jit = Jit.init(gpa);
        errdefer self.jit.deinit();
        try self.jit.addModule(module, options);
    }

    fn deinit(self: *Harness) void {
        self.jit.deinit();
        self.ctx.deinit();
    }

    fn lookup(self: *Harness, comptime T: type, name: []const u8) !Binary(T) {
        return @ptrCast(@alignCast(self.jit.lookup(name) orelse return error.TestUnexpectedResult));
    }
};

fn writeFunction(out: *std.Io.Writer, name: []const u8, type_name: []const u8, body: []const u8) !void {
    try out.print("func @{s}(%pa: ptr, %pb: ptr, %out: ptr) -> void {{\nentry:\n", .{name});
    try out.print("  %a = load.{s} %pa, align 1\n  %b = load.{s} %pb, align 1\n", .{ type_name, type_name });
    try out.print("{s}  store.{s} %out, %r, align 1\n  ret\n}}\n", .{ body, type_name });
}

fn checkIntegers(comptime T: type, options: object.CompileOptions) !void {
    const info = @typeInfo(T).vector;
    const name = std.fmt.comptimePrint("v{d}xi{d}", .{ info.len, @bitSizeOf(info.child) });
    var source: std.Io.Writer.Allocating = .init(gpa);
    defer source.deinit();
    var body: [1024]u8 = undefined;
    for (std.enums.values(Op)) |op| {
        const lines = switch (op) {
            // NOTE: 32-bit and 64-bit shift amounts wrap, so only narrower lanes need the mask in the IR.
            .shl, .lshr, .ashr => if (@bitSizeOf(info.child) >= 32)
                try std.fmt.bufPrint(&body, "  %r = {t}.{s} %a, %b\n", .{ op, name })
            else
                try std.fmt.bufPrint(&body,
                    \\  %limit = const.i{d} {d}
                    \\  %low = splat.{s} %limit
                    \\  %amount = and.{s} %b, %low
                    \\  %r = {t}.{s} %a, %amount
                    \\
                , .{ @bitSizeOf(info.child), @bitSizeOf(info.child) - 1, name, name, op, name }),
            else => try std.fmt.bufPrint(&body, "  %r = {t}.{s} %a, %b\n", .{ op, name }),
        };
        try writeFunction(&source.writer, @tagName(op), name, lines);
    }
    for (std.enums.values(Predicate)) |predicate| {
        const lines = try std.fmt.bufPrint(&body,
            \\  %c = icmp.{t}.{s} %a, %b
            \\  %r = select %c, %a, %b
            \\
        , .{ predicate, name });
        try writeFunction(&source.writer, @tagName(predicate), name, lines);
    }

    var harness: Harness = undefined;
    try harness.init(source.written(), options);
    defer harness.deinit();
    var prng = std.Random.DefaultPrng.init(0x1d);
    for (0..40) |_| {
        const a = randomVector(T, prng.random());
        const b = randomVector(T, prng.random());
        var out: T = undefined;
        for (std.enums.values(Op)) |op| {
            (try harness.lookup(T, @tagName(op)))(&a, &b, &out);
            try std.testing.expectEqual(reference(T, op, a, b), out);
        }
        for (std.enums.values(Predicate)) |predicate| {
            (try harness.lookup(T, @tagName(predicate)))(&a, &b, &out);
            try std.testing.expectEqual(@select(info.child, holds(T, predicate, a, b), a, b), out);
        }
    }
}

fn checkFloats(comptime T: type, options: object.CompileOptions) !void {
    const info = @typeInfo(T).vector;
    const name = std.fmt.comptimePrint("v{d}xf{d}", .{ info.len, @bitSizeOf(info.child) });
    var source: std.Io.Writer.Allocating = .init(gpa);
    defer source.deinit();
    var body: [256]u8 = undefined;
    for (std.enums.values(FloatOp)) |op| {
        const lines = try std.fmt.bufPrint(&body, "  %r = {t}.{s} %a, %b\n", .{ op, name });
        try writeFunction(&source.writer, @tagName(op), name, lines);
    }
    const negate = try std.fmt.bufPrint(&body,
        \\  %n = fneg.{s} %a
        \\  %m = fabs.{s} %b
        \\  %c = fcmp.olt.{s} %n, %m
        \\  %r = select %c, %n, %m
        \\
    , .{ name, name, name });
    try writeFunction(&source.writer, "choose", name, negate);

    var harness: Harness = undefined;
    try harness.init(source.written(), options);
    defer harness.deinit();
    var prng = std.Random.DefaultPrng.init(0x2e);
    for (0..40) |_| {
        var first: [info.len]info.child = undefined;
        var other: [info.len]info.child = undefined;
        for (&first, &other) |*x, *y| {
            x.* = @floatFromInt(prng.random().intRangeAtMost(i16, -200, 200));
            y.* = @floatFromInt(prng.random().intRangeAtMost(i16, 1, 200));
        }
        const a: T = first;
        const b: T = other;
        var out: T = undefined;
        for (std.enums.values(FloatOp)) |op| {
            (try harness.lookup(T, @tagName(op)))(&a, &b, &out);
            const expected = switch (op) {
                .fadd => a + b,
                .fsub => a - b,
                .fmul => a * b,
                .fdiv => a / b,
            };
            try std.testing.expectEqual(expected, out);
        }
        (try harness.lookup(T, "choose"))(&a, &b, &out);
        try std.testing.expectEqual(@select(info.child, -a < @abs(b), -a, @abs(b)), out);
    }
}

fn checkAll(options: object.CompileOptions) !void {
    try checkIntegers(@Vector(32, u8), options);
    try checkIntegers(@Vector(16, u16), options);
    try checkIntegers(@Vector(8, u32), options);
    try checkIntegers(@Vector(4, u64), options);
    try checkIntegers(@Vector(16, u32), options);
    try checkFloats(@Vector(8, f32), options);
    try checkFloats(@Vector(4, f64), options);
}

test "wide vectors split into 128-bit registers match Zig's vector semantics" {
    if (@import("builtin").cpu.arch != .x86_64) return error.SkipZigTest;
    try checkAll(.{ .opt_level = 0 });
    try checkAll(.{ .opt_level = 2 });
}

test "wide vectors in AVX2 registers match Zig's vector semantics" {
    if (@import("builtin").cpu.arch != .x86_64 or !host_cpu.hasAvx2()) return error.SkipZigTest;
    const features: object.TargetFeatures = .{ .avx2 = true };
    try checkAll(.{ .opt_level = 0, .features = features });
    try checkAll(.{ .opt_level = 2, .features = features });
}

test "wide vector code compiles for targets without 256-bit registers" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const source =
        \\func @f(%a: v8xi32, %b: v8xi32, %p: ptr) -> v8xi32 {
        \\entry:
        \\  %sum = add.v8xi32 %a, %b
        \\  %less = icmp.slt.v8xi32 %sum, %a
        \\  %chosen = select %less, %sum, %b
        \\  %bits = bitcast.i8 %less
        \\  store.i8 %p, %bits
        \\  ret %chosen
        \\}
        \\
    ;
    for ([_]object.Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        const module = try text.parseModule(gpa, &ctx, source);
        const bytes = try object.emitObjectBytesForArch(gpa, module, .{ .opt_level = 2 }, arch);
        gpa.free(bytes);
    }
}
