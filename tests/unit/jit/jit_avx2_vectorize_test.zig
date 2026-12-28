const std = @import("std");
const builtin = @import("builtin");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const opt = @import("../../../src/opt/mod.zig");
const encode = @import("x86_64_gen");
const host_cpu = @import("../../../src/jit/host_cpu.zig");
const Jit = @import("../../../src/jit/mod.zig").Jit;

const gpa = std.testing.allocator;

fn loop(comptime name: []const u8, comptime shift: u8, comptime carried: []const u8, comptime body: []const u8) []const u8 {
    const reduces = carried.len != 0;
    return "func @" ++ name ++ "(%a: ptr, %b: ptr, %out: ptr, %n: i64) -> " ++ (if (reduces) carried else "void") ++ " {\n" ++
        "entry:\n" ++
        "  %zero = const.i64 0\n" ++
        "  %one = const.i64 1\n" ++
        std.fmt.comptimePrint("  %shift = const.i64 {d}\n", .{shift}) ++
        (if (reduces) "  %start = const." ++ carried ++ " 0\n  br header(%zero, %start)\n" else "  br header(%zero)\n") ++
        (if (reduces) "header(%i: i64, %acc: " ++ carried ++ "):\n" else "header(%i: i64):\n") ++
        "  %more = icmp.slt.i64 %i, %n\n" ++
        "  brif %more, body, exit\n" ++
        "body:\n" ++
        "  %off = shl.i64 %i, %shift\n" ++
        "  %pa = ptradd %a, %off\n" ++
        "  %pb = ptradd %b, %off\n" ++
        "  %po = ptradd %out, %off\n" ++
        body ++
        "  %next = add.i64 %i, %one\n" ++
        (if (reduces) "  br header(%next, %sum)\n" else "  br header(%next)\n") ++
        "exit:\n" ++
        (if (reduces) "  ret %acc\n}\n" else "  ret\n}\n");
}

const loops = loop("scale", 2, "",
    \\  %x = load.i32 %pa, align 4
    \\  %y = load.i32 %pb, align 4
    \\  %m = mul.i32 %x, %y
    \\  %r = add.i32 %m, %x
    \\  store.i32 %po, %r, align 4
    \\
) ++ loop("total", 2, "i32",
    \\  %x = load.i32 %pa, align 4
    \\  %sum = add.i32 %acc, %x
    \\
) ++ loop("saxpy", 2, "",
    \\  %x = load.f32 %pa, align 4
    \\  %y = load.f32 %pb, align 4
    \\  %m = fmul.f32 %x, %y
    \\  %r = fadd.f32 %m, %y
    \\  store.f32 %po, %r, align 4
    \\
) ++ loop("mix", 0, "",
    \\  %x = load.i8 %pa, align 1
    \\  %y = load.i8 %pb, align 1
    \\  %m = xor.i8 %x, %y
    \\  %r = add.i8 %m, %x
    \\  store.i8 %po, %r, align 1
    \\
);

// NOTE: eight adjacent stores, for the straight-line vectorizer.
fn straight() []const u8 {
    var body: []const u8 = "func @eight(%a: ptr, %b: ptr, %out: ptr, %n: i64) -> void {\nentry:\n";
    for (0..8) |lane| {
        body = body ++ std.fmt.comptimePrint(
            \\  %pa{[i]d} = ptradd %a, {[at]d}
            \\  %pb{[i]d} = ptradd %b, {[at]d}
            \\  %po{[i]d} = ptradd %out, {[at]d}
            \\  %x{[i]d} = load.i32 %pa{[i]d}, align 4
            \\  %y{[i]d} = load.i32 %pb{[i]d}, align 4
            \\  %r{[i]d} = add.i32 %x{[i]d}, %y{[i]d}
            \\
        , .{ .i = lane, .at = lane * 4 });
    }
    for (0..8) |lane| body = body ++ std.fmt.comptimePrint("  store.i32 %po{d}, %r{d}, align 4\n", .{ lane, lane });
    return body ++ "  ret\n}\n";
}

const source = loops ++ straight();

const Kernel = *const fn ([*]const u32, [*]const u32, [*]u32, i64) callconv(.c) void;
const Total = *const fn ([*]const u32, [*]const u32, [*]u32, i64) callconv(.c) u32;
const Floats = *const fn ([*]const f32, [*]const f32, [*]f32, i64) callconv(.c) void;
const Bytes = *const fn ([*]const u8, [*]const u8, [*]u8, i64) callconv(.c) void;

const capacity = 96;

test "code vectorized for AVX2 computes what its scalar form computes" {
    if (builtin.cpu.arch != .x86_64 or !host_cpu.hasAvx2()) return error.SkipZigTest;

    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const probe = try text.parseModule(gpa, &ctx, source);
    try opt.optimizeModuleWithOptions(gpa, probe, 3, .{ .unit = encode.findVecUnit("avx2"), .unaligned_memory = true });
    for (probe.functions.items) |func| {
        var widest: u64 = 0;
        for (func.values.items) |value| {
            if (value.ty.isVector()) widest = @max(widest, value.ty.totalBits());
        }
        errdefer std.debug.print("{s} reached {d} bits\n", .{ func.name, widest });
        try std.testing.expectEqual(@as(u64, 256), widest);
    }

    var jit = Jit.init(gpa);
    defer jit.deinit();
    try jit.addModule(try text.parseModule(gpa, &ctx, source), .{ .opt_level = 3, .features = .{ .avx2 = true } });
    const scale: Kernel = @ptrCast(@alignCast(jit.lookup("scale") orelse return error.TestUnexpectedResult));
    const total: Total = @ptrCast(@alignCast(jit.lookup("total") orelse return error.TestUnexpectedResult));
    const saxpy: Floats = @ptrCast(@alignCast(jit.lookup("saxpy") orelse return error.TestUnexpectedResult));
    const mix: Bytes = @ptrCast(@alignCast(jit.lookup("mix") orelse return error.TestUnexpectedResult));

    const eight: Kernel = @ptrCast(@alignCast(jit.lookup("eight") orelse return error.TestUnexpectedResult));

    var prng = std.Random.DefaultPrng.init(0xa7);
    const random = prng.random();
    var a: [capacity]u32 = undefined;
    var b: [capacity]u32 = undefined;
    for (&a, &b) |*x, *y| {
        x.* = random.int(u32);
        y.* = random.int(u32);
    }
    var x_floats: [capacity]f32 = undefined;
    var y_floats: [capacity]f32 = undefined;
    for (&x_floats, &y_floats) |*x, *y| {
        x.* = @floatFromInt(random.intRangeAtMost(i16, -100, 100));
        y.* = @floatFromInt(random.intRangeAtMost(i16, -100, 100));
    }

    var sums: [capacity]u32 = @splat(0);
    eight(&a, &b, &sums, 0);
    for (0..8) |i| try std.testing.expectEqual(a[i] +% b[i], sums[i]);
    try std.testing.expectEqual(@as(u32, 0), sums[8]);

    // NOTE: trip counts past two 32-lane steps reach every remainder loop.
    for (0..72) |n| {
        for ([_]usize{ 0, 1, 3 }) |skew| {
            var words: [capacity]u32 = @splat(0x55);
            var expected: [capacity]u32 = words;
            scale(a[skew..].ptr, &b, words[skew..].ptr, @intCast(n));
            var sum: u32 = 0;
            for (0..n) |i| {
                expected[skew + i] = a[skew + i] *% b[i] +% a[skew + i];
                sum +%= a[skew + i];
            }
            try std.testing.expectEqual(expected, words);
            try std.testing.expectEqual(sum, total(a[skew..].ptr, &b, &words, @intCast(n)));

            // NOTE: an output overlapping the input must be seen element by element.
            var shared = a;
            var model = a;
            scale(&shared, &b, shared[skew..].ptr, @intCast(n));
            for (0..n) |i| model[skew + i] = model[i] *% b[i] +% model[i];
            try std.testing.expectEqual(model, shared);

            var floats: [capacity]f32 = @splat(1);
            var float_model = floats;
            saxpy(x_floats[skew..].ptr, &y_floats, &floats, @intCast(n));
            for (0..n) |i| float_model[i] = x_floats[skew + i] * y_floats[i] + y_floats[i];
            try std.testing.expectEqual(float_model, floats);

            var bytes: [capacity]u8 = @splat(9);
            var byte_model = bytes;
            const left = std.mem.sliceAsBytes(&a);
            const right = std.mem.sliceAsBytes(&b);
            mix(left[skew..].ptr, right.ptr, &bytes, @intCast(n));
            for (0..n) |i| byte_model[i] = (left[skew + i] ^ right[i]) +% left[skew + i];
            try std.testing.expectEqual(byte_model, bytes);
        }
    }
}
