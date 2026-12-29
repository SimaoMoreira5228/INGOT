const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const types = @import("../../../src/ir/types.zig");
const text = @import("../../../src/ir/text/mod.zig");
const interp = @import("../../../src/interp/mod.zig");
const value = @import("../../../src/interp/value.zig");
const object = @import("../../../src/emit/mod.zig");
const Jit = @import("../../../src/jit/mod.zig").Jit;
const host_cpu = @import("../../../src/ir/host_cpu.zig");

const gpa = std.testing.allocator;

const Lane = enum { i8, i16, i32, i64, f32, f64 };

const Result = enum { same, narrower, wider, float32, float64, int32, mask, scalar };

const Case = struct {
    op: ir.VectorOp,
    lanes: []const Lane,
    result: Result = .same,
    imms: []const u8 = &.{0},
};

const bytes_words = [_]Lane{ .i8, .i16 };
const up_to_words = [_]Lane{ .i8, .i16, .i32 };
const floats = [_]Lane{ .f32, .f64 };

const cases = [_]Case{
    .{ .op = .add_sat_s, .lanes = &bytes_words },
    .{ .op = .add_sat_u, .lanes = &bytes_words },
    .{ .op = .sub_sat_s, .lanes = &bytes_words },
    .{ .op = .sub_sat_u, .lanes = &bytes_words },
    .{ .op = .avg_u, .lanes = &bytes_words },
    .{ .op = .min_s, .lanes = &up_to_words },
    .{ .op = .min_u, .lanes = &up_to_words },
    .{ .op = .max_s, .lanes = &up_to_words },
    .{ .op = .max_u, .lanes = &up_to_words },
    .{ .op = .abs, .lanes = &up_to_words },
    .{ .op = .sign, .lanes = &up_to_words },
    .{ .op = .clmul, .lanes = &.{.i64} },
    .{ .op = .mul_high_s, .lanes = &.{.i16} },
    .{ .op = .mul_high_u, .lanes = &.{.i16} },
    .{ .op = .mul_round_s, .lanes = &.{.i16} },
    .{ .op = .shuffle_bytes, .lanes = &.{.i8} },
    .{ .op = .permute, .lanes = &.{.i32} },
    .{ .op = .shl_each, .lanes = &.{ .i32, .i64 } },
    .{ .op = .lshr_each, .lanes = &.{ .i32, .i64 } },
    .{ .op = .ashr_each, .lanes = &.{.i32} },
    .{ .op = .fmin, .lanes = &floats },
    .{ .op = .fmax, .lanes = &floats },
    .{ .op = .sqrt, .lanes = &floats },
    .{ .op = .round, .lanes = &floats, .imms = &.{ 0, 1, 2, 3 } },
    .{ .op = .pack_s, .lanes = &.{ .i16, .i32 }, .result = .narrower },
    .{ .op = .pack_u, .lanes = &.{ .i16, .i32 }, .result = .narrower },
    .{ .op = .mul_add_words, .lanes = &.{.i16}, .result = .wider },
    .{ .op = .mul_add_bytes, .lanes = &.{.i8}, .result = .wider },
    .{ .op = .mul_even_s, .lanes = &.{.i32}, .result = .wider },
    .{ .op = .mul_even_u, .lanes = &.{.i32}, .result = .wider },
    .{ .op = .sum_abs_diff, .lanes = &.{.i8}, .result = .wider },
    .{ .op = .shl_all, .lanes = &.{ .i16, .i32, .i64 } },
    .{ .op = .lshr_all, .lanes = &.{ .i16, .i32, .i64 } },
    .{ .op = .ashr_all, .lanes = &.{ .i16, .i32 } },
    .{ .op = .convert, .lanes = &.{.i32}, .result = .float32 },
    .{ .op = .convert, .lanes = &.{.i32}, .result = .float64 },
    .{ .op = .convert, .lanes = &.{.f32}, .result = .float64 },
    .{ .op = .convert, .lanes = &.{.f64}, .result = .float32 },
    .{ .op = .convert, .lanes = &floats, .result = .int32 },
    .{ .op = .convert_trunc, .lanes = &floats, .result = .int32 },
    .{ .op = .fcompare, .lanes = &floats, .result = .mask, .imms = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 17, 30 } },
    .{ .op = .move_mask, .lanes = &.{ .i8, .i32, .i64, .f32, .f64 }, .result = .scalar },
    .{ .op = .test_zero, .lanes = &.{ .i8, .i64 }, .result = .scalar },
    .{ .op = .test_carry, .lanes = &.{ .i8, .i64 }, .result = .scalar },
};

fn laneBits(lane: Lane) u32 {
    return switch (lane) {
        .i8 => 8,
        .i16 => 16,
        .i32, .f32 => 32,
        .i64, .f64 => 64,
    };
}

const Shape = struct {
    buffer: [32]u8 = undefined,
    len: usize = 0,
    bytes: u32 = 0,

    fn vector(lanes: u32, lane: []const u8, bits: u32) !Shape {
        var shape = Shape{ .bytes = lanes * bits / 8 };
        shape.len = (try std.fmt.bufPrint(&shape.buffer, "v{d}x{s}", .{ lanes, lane })).len;
        return shape;
    }

    fn name(self: *const Shape) []const u8 {
        return self.buffer[0..self.len];
    }
};

const Instance = struct {
    name: []const u8,
    operand: Shape,
    result: Shape,
    result_name: []const u8,
    second_is_count: bool,
    binary: bool,
    lane: Lane,
};

fn resultShape(case: Case, lane: Lane, lanes: u32) !?Shape {
    const bits = laneBits(lane);
    switch (case.result) {
        .same => return try Shape.vector(lanes, @tagName(lane), bits),
        .scalar => return Shape{ .bytes = 4 },
        .mask => return try Shape.vector(lanes, if (bits == 32) "i32" else "i64", bits),
        .narrower => return try Shape.vector(lanes * 2, if (bits == 32) "i16" else "i8", bits / 2),
        .wider => {
            const wide: u32 = if (case.op == .sum_abs_diff or case.op == .mul_even_s or case.op == .mul_even_u)
                64
            else
                bits * 2;
            const name = switch (wide) {
                16 => "i16",
                32 => "i32",
                else => "i64",
            };
            return try Shape.vector(lanes * bits / wide, name, wide);
        },
        .float32, .float64, .int32 => {
            const wide: u32 = if (case.result == .float64) 64 else 32;
            const total = lanes * wide;
            if (total < 128 or total % 128 != 0 or (case.result != .int32 and lane == .f64 and wide == 64)) return null;
            return try Shape.vector(lanes, switch (case.result) {
                .float32 => "f32",
                .float64 => "f64",
                else => "i32",
            }, wide);
        },
    }
}

fn writeCase(
    arena: std.mem.Allocator,
    out: *std.Io.Writer,
    list: *std.ArrayList(Instance),
    case: Case,
    lane: Lane,
    total: u32,
    imm: u8,
) !void {
    const bits = laneBits(lane);
    const lanes = total / bits;
    const operand = try Shape.vector(lanes, @tagName(lane), bits);
    const result = (try resultShape(case, lane, lanes)) orelse return;
    if (result.bytes > 64) return;
    const result_name: []const u8 = if (case.result == .scalar) "i32" else try arena.dupe(u8, result.name());
    const count = switch (case.op) {
        .shl_all, .lshr_all, .ashr_all => true,
        else => false,
    };
    const name = try std.fmt.allocPrint(arena, "{t}_{s}_{s}_{d}", .{ case.op, operand.name(), result_name, imm });
    const binary = case.op.operandCount() == 2;
    try list.append(arena, .{
        .name = name,
        .operand = operand,
        .result = result,
        .result_name = result_name,
        .second_is_count = count,
        .binary = binary,
        .lane = lane,
    });

    const second = if (count) "i64" else operand.name();
    var immediate: [8]u8 = undefined;
    const suffix = if (case.op.immediateLimit() > 0) try std.fmt.bufPrint(&immediate, "{d}.", .{imm}) else "";
    const arguments = if (binary) "%a, %b" else "%a";

    try out.print("func @pure_{s}(%a: {s}, %b: {s}) -> {s} {{\nentry:\n", .{ name, operand.name(), second, result_name });
    try out.print("  %r = vector.{t}.{s}{s} {s}\n  ret %r\n}}\n", .{ case.op, suffix, result_name, arguments });

    try out.print("func @{s}(%pa: ptr, %pb: ptr, %out: ptr) -> void {{\nentry:\n", .{name});
    try out.print("  %a = load.{s} %pa, align 1\n  %b = load.{s} %pb, align 1\n", .{ operand.name(), second });
    try out.print("  %r = vector.{t}.{s}{s} {s}\n", .{ case.op, suffix, result_name, arguments });
    try out.print("  store.{s} %out, %r, align 1\n  ret\n}}\n", .{result_name});
}

fn randomFloat(comptime T: type, random: std.Random) T {
    const special = [_]T{
        0.0,                  -0.0,             1.5,
        2.5,                  -2.5,             -0.5,
        std.math.inf(T),      -std.math.inf(T), std.math.nan(T),
        2147483648.0,         -2147483648.0,    3.0e9,
        std.math.floatMin(T), 1.0,              -1.0,
    };
    if (random.boolean()) return special[random.uintLessThan(usize, special.len)];
    return @as(T, @floatFromInt(random.intRangeAtMost(i32, -100000, 100000))) / 8;
}

fn fill(random: std.Random, lane: Lane, out: []u8) void {
    var at: usize = 0;
    while (at < out.len) {
        switch (lane) {
            .f32 => {
                std.mem.writeInt(u32, out[at..][0..4], @bitCast(randomFloat(f32, random)), .little);
                at += 4;
            },
            .f64 => {
                std.mem.writeInt(u64, out[at..][0..8], @bitCast(randomFloat(f64, random)), .little);
                at += 8;
            },
            else => {
                const step = laneBits(lane) / 8;
                var word = random.int(u64);
                switch (random.uintLessThan(u8, 6)) {
                    0 => word %= 80,
                    1 => word = std.math.maxInt(u64),
                    2 => word = @as(u64, 1) << @intCast(step * 8 - 1),
                    3 => word = (@as(u64, 1) << @intCast(step * 8 - 1)) - 1,
                    else => {},
                }
                var bytes: [8]u8 = undefined;
                std.mem.writeInt(u64, &bytes, word, .little);
                @memcpy(out[at..][0..step], bytes[0..step]);
                at += step;
            },
        }
    }
}

fn argument(arena: std.mem.Allocator, ty: *const types.Type, bytes: []const u8) !value.Result {
    if (!ty.isVector()) return value.makeResult(ty, std.mem.readInt(u64, bytes[0..8], .little), false);
    const elem = ty.elem.?;
    const step = elem.bits / 8;
    const elements = try arena.alloc(value.Result, ty.lanes);
    for (elements, 0..) |*element, index| {
        var word: [16]u8 = @splat(0);
        @memcpy(word[0..step], bytes[index * step ..][0..step]);
        element.* = value.makeResult(elem, std.mem.readInt(u128, &word, .little), false);
    }
    return value.Result.fromVector(ty, elements);
}

fn flatten(result: value.Result, out: []u8) void {
    if (!result.ty.isVector()) {
        std.mem.writeInt(u32, out[0..4], @truncate(result.bits), .little);
        return;
    }
    const step = result.ty.elem.?.bits / 8;
    for (result.elements, 0..) |element, index| {
        var word: [16]u8 = undefined;
        std.mem.writeInt(u128, &word, element.bits, .little);
        @memcpy(out[index * step ..][0..step], word[0..step]);
    }
}

const Kernel = *const fn (*const [64]u8, *const [64]u8, *[64]u8) callconv(.c) void;

fn check(total: u32) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var source: std.Io.Writer.Allocating = .init(gpa);
    defer source.deinit();
    var instances: std.ArrayList(Instance) = .empty;
    for (cases) |case| {
        for (case.lanes) |lane| {
            for (case.imms) |imm| {
                if (case.op == .permute and total != 256) continue;
                if (case.op == .move_mask and total / laneBits(lane) > 32) continue;
                try writeCase(arena, &source.writer, &instances, case, lane, total, imm);
            }
        }
    }

    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try text.parseModule(gpa, &ctx, source.written());
    var functions: std.StringHashMapUnmanaged(*ir.Function) = .empty;
    for (module.functions.items) |func| try functions.put(arena, func.name, func);

    const Build = struct { features: object.TargetFeatures, level: u8 };
    var builds: std.ArrayList(Build) = .empty;
    try builds.append(arena, .{ .features = .{}, .level = 0 });
    try builds.append(arena, .{ .features = .{}, .level = 2 });
    if (host_cpu.hasSsse3()) try builds.append(arena, .{ .features = .{ .ssse3 = true }, .level = 2 });
    if (host_cpu.hasSse41()) try builds.append(arena, .{ .features = .{ .sse41 = true }, .level = 2 });
    if (host_cpu.hasAvx2()) {
        try builds.append(arena, .{ .features = .{ .avx2 = true }, .level = 0 });
        try builds.append(arena, .{ .features = .{ .avx2 = true }, .level = 2 });
    }

    const jits = try arena.alloc(Jit, builds.items.len);
    var started: usize = 0;
    defer for (jits[0..started]) |*jit| jit.deinit();
    for (builds.items, jits) |build, *jit| {
        const copy = try text.parseModule(gpa, &ctx, source.written());
        jit.* = Jit.init(gpa);
        started += 1;
        try jit.addModule(copy, .{ .opt_level = build.level, .features = build.features });
    }

    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    for (instances.items) |instance| {
        const pure = functions.get(try std.fmt.allocPrint(arena, "pure_{s}", .{instance.name})).?;
        for (0..24) |_| {
            var a: [64]u8 = @splat(0);
            var b: [64]u8 = @splat(0);
            fill(random, instance.lane, a[0..instance.operand.bytes]);
            fill(random, instance.lane, b[0..instance.operand.bytes]);
            if (instance.second_is_count) {
                std.mem.writeInt(u64, b[0..8], random.uintLessThan(u64, 72), .little);
            }

            var scratch: std.heap.ArenaAllocator = .init(gpa);
            defer scratch.deinit();
            const arguments = [_]value.Result{
                try argument(scratch.allocator(), pure.params.items[0].ty, &a),
                try argument(scratch.allocator(), pure.params.items[1].ty, &b),
            };
            const evaluated = try interp.evalFunction(gpa, pure, &arguments);
            defer evaluated.deinit(gpa);
            var expected: [64]u8 = @splat(0);
            flatten(evaluated, &expected);

            for (builds.items, jits) |build, *jit| {
                const kernel: Kernel = @ptrCast(@alignCast(jit.lookup(instance.name).?));
                var actual: [64]u8 = @splat(0);
                kernel(&a, &b, &actual);
                const size = instance.result.bytes;
                std.testing.expectEqualSlices(u8, expected[0..size], actual[0..size]) catch |err| {
                    std.debug.print("{s} at -O{d}, features {d}: a={x} b={x}\n", .{
                        instance.name,
                        build.level,
                        build.features.bits(),
                        a[0..instance.operand.bytes],
                        b[0..instance.operand.bytes],
                    });
                    return err;
                };
            }
        }
    }
}

test "128-bit vector operations match the interpreter with and without AVX2" {
    if (@import("builtin").cpu.arch != .x86_64) return error.SkipZigTest;
    try check(128);
}

test "256-bit vector operations match the interpreter with and without AVX2" {
    if (@import("builtin").cpu.arch != .x86_64) return error.SkipZigTest;
    try check(256);
}

test "512-bit vector operations match the interpreter with and without AVX2" {
    if (@import("builtin").cpu.arch != .x86_64) return error.SkipZigTest;
    try check(512);
}

fn checkShuffles(comptime T: type, comptime width: usize, seed: u64) !void {
    const info = @typeInfo(T).vector;
    const Out = @Vector(width, info.child);
    const result_name = std.fmt.comptimePrint("v{d}xi{d}", .{ width, @bitSizeOf(info.child) });
    const name = std.fmt.comptimePrint("v{d}xi{d}", .{ info.len, @bitSizeOf(info.child) });
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();

    var source: std.Io.Writer.Allocating = .init(gpa);
    defer source.deinit();
    var masks: [60][width]u32 = undefined;
    for (&masks, 0..) |*mask, number| {
        const half = info.len / 2;
        for (mask, 0..) |*index, lane| {
            index.* = @intCast(switch (number % 4) {
                0 => random.uintLessThan(usize, info.len * 2),
                1 => lane % info.len + if (random.boolean()) info.len else @as(usize, 0),
                2 => (lane + half) % info.len,
                else => random.uintLessThan(usize, info.len),
            });
        }
        try source.writer.print("func @s{d}(%pa: ptr, %pb: ptr, %out: ptr) -> void {{\nentry:\n", .{number});
        try source.writer.print("  %a = load.{s} %pa, align 1\n  %b = load.{s} %pb, align 1\n", .{ name, name });
        try source.writer.print("  %r = shuffle.{s} %a, %b, [", .{result_name});
        for (mask, 0..) |index, lane| try source.writer.print("{s}{d}", .{ if (lane > 0) ", " else "", index });
        try source.writer.print("]\n  store.{s} %out, %r, align 1\n  ret\n}}\n", .{result_name});
    }

    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    for ([_]u8{ 0, 2 }) |level| {
        var jit = Jit.init(gpa);
        defer jit.deinit();
        const module = try text.parseModule(gpa, &ctx, source.written());
        try jit.addModule(module, .{ .opt_level = level, .features = .{ .avx2 = true } });
        for (masks, 0..) |mask, number| {
            var label: [8]u8 = undefined;
            const found = jit.lookup(try std.fmt.bufPrint(&label, "s{d}", .{number})).?;
            const kernel: *const fn (*const T, *const T, *Out) callconv(.c) void = @ptrCast(@alignCast(found));
            var a: [info.len]info.child = undefined;
            var b: [info.len]info.child = undefined;
            for (&a, &b) |*x, *y| {
                x.* = random.int(info.child);
                y.* = random.int(info.child);
            }
            var expected: [width]info.child = undefined;
            for (&expected, mask) |*lane, index| {
                lane.* = if (index < info.len) a[index] else b[index - info.len];
            }
            const first: T = a;
            const second: T = b;
            var out: Out = undefined;
            kernel(&first, &second, &out);
            try std.testing.expectEqual(@as(Out, expected), out);
        }
    }
}

test "constant shuffles through vpshufb pick the named lanes" {
    if (@import("builtin").cpu.arch != .x86_64 or !host_cpu.hasAvx2()) return error.SkipZigTest;
    try checkShuffles(@Vector(32, u8), 32, 1);
    try checkShuffles(@Vector(16, u16), 16, 2);
    try checkShuffles(@Vector(8, u32), 8, 3);
    try checkShuffles(@Vector(4, u64), 4, 4);
    try checkShuffles(@Vector(16, u8), 16, 5);
    try checkShuffles(@Vector(4, u32), 4, 6);
    try checkShuffles(@Vector(32, u8), 16, 7);
    try checkShuffles(@Vector(8, u32), 4, 8);
    try checkShuffles(@Vector(4, u64), 2, 9);
    try checkShuffles(@Vector(16, u8), 32, 10);
    try checkShuffles(@Vector(4, u32), 8, 11);
    try checkShuffles(@Vector(2, u64), 4, 12);
}

fn checkInserts(comptime T: type) !void {
    const info = @typeInfo(T).vector;
    const bits = @bitSizeOf(info.child);
    const Raw = @Int(.unsigned, bits);
    const Vector = @Vector(info.len, Raw);
    const name = std.fmt.comptimePrint("v{d}x{s}{d}", .{ info.len, if (@typeInfo(T).vector.child == f32 or info.child == f64) "f" else "i", bits });
    const scalar = std.fmt.comptimePrint("{s}{d}", .{ if (info.child == f32 or info.child == f64) "f" else "i", bits });

    var source: std.Io.Writer.Allocating = .init(gpa);
    defer source.deinit();
    for (0..info.len) |lane| {
        try source.writer.print("func @i{d}(%pa: ptr, %px: ptr, %out: ptr) -> void {{\nentry:\n", .{lane});
        try source.writer.print("  %a = load.{s} %pa, align 1\n  %x = load.{s} %px, align 1\n", .{ name, scalar });
        try source.writer.print("  %r = insert.{d}.{s} %a, %x\n", .{ lane, name });
        try source.writer.print("  store.{s} %out, %r, align 1\n  ret\n}}\n", .{name});
    }

    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    for ([_]u8{ 0, 2 }) |level| {
        var jit = Jit.init(gpa);
        defer jit.deinit();
        const module = try text.parseModule(gpa, &ctx, source.written());
        try jit.addModule(module, .{ .opt_level = level, .features = .{ .avx2 = true } });
        for (0..info.len) |lane| {
            var label: [8]u8 = undefined;
            const found = jit.lookup(try std.fmt.bufPrint(&label, "i{d}", .{lane})).?;
            const kernel: *const fn (*const Vector, *const Raw, *Vector) callconv(.c) void = @ptrCast(@alignCast(found));
            var a: [info.len]Raw = undefined;
            for (&a, 0..) |*element, index| element.* = @truncate(index *% 0x9e3779b97f4a7c15);
            const before: Vector = a;
            const given: Raw = @truncate(@as(u64, 0xfedcba9876543210));
            var out: Vector = undefined;
            kernel(&before, &given, &out);
            a[lane] = given;
            try std.testing.expectEqual(@as(Vector, a), out);
        }
    }
}

test "inserting a lane keeps the others" {
    if (@import("builtin").cpu.arch != .x86_64 or !host_cpu.hasAvx2()) return error.SkipZigTest;
    try checkInserts(@Vector(32, u8));
    try checkInserts(@Vector(16, u16));
    try checkInserts(@Vector(8, u32));
    try checkInserts(@Vector(4, u64));
    try checkInserts(@Vector(8, f32));
    try checkInserts(@Vector(4, f64));
    try checkInserts(@Vector(16, u8));
    try checkInserts(@Vector(4, f32));
}

test "vector operations compile for targets without vector instructions" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const source =
        \\func @f(%a: v32xi8, %b: v32xi8) -> i32 {
        \\entry:
        \\  %sum = vector.add_sat_u.v32xi8 %a, %b
        \\  %order = vector.shuffle_bytes.v32xi8 %sum, %b
        \\  %mask = vector.move_mask.i32 %order
        \\  ret %mask
        \\}
        \\
    ;
    for ([_]object.Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        const module = try text.parseModule(gpa, &ctx, source);
        const bytes = try object.emitObjectBytesForArch(gpa, module, .{ .opt_level = 2 }, arch);
        gpa.free(bytes);
    }
}
