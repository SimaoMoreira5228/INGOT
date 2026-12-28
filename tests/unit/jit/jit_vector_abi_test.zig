const std = @import("std");
const builtin = @import("builtin");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const object = @import("../../../src/emit/mod.zig");
const host_cpu = @import("../../../src/jit/host_cpu.zig");
const Jit = @import("../../../src/jit/mod.zig").Jit;

const gpa = std.testing.allocator;

const Lanes = @Vector(8, u32);
const Small = @Vector(4, u32);
const Pair = extern struct { a: u64, b: u64 };

const Many = fn (Lanes, Lanes, Lanes, Lanes, Lanes, Lanes, Lanes, Lanes, u64, Lanes, Small, Lanes) callconv(.c) Lanes;

fn weighted(a: Lanes, b: Lanes, c: Lanes, d: Lanes, e: Lanes, f: Lanes, g: Lanes, h: Lanes, n: u64, i: Lanes, s: Small, j: Lanes) callconv(.c) Lanes {
    var sum: Lanes = @splat(@truncate(n +% s[0] +% s[3] *% 7));
    for ([_]Lanes{ a, b, c, d, e, f, g, h, i, j }, 1..) |value, weight| {
        sum +%= value *% @as(Lanes, @splat(@intCast(weight)));
    }
    return sum;
}

const many_source = blk: {
    var params: []const u8 = "";
    var body: []const u8 = "";
    var last: []const u8 = "%small";
    for (.{ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j" }, 1..) |name, weight| {
        body = body ++ std.fmt.comptimePrint(
            \\  %k{[s]s} = const.i32 {[w]d}
            \\  %w{[s]s} = splat.v8xi32 %k{[s]s}
            \\  %m{[s]s} = mul.v8xi32 %{[s]s}, %w{[s]s}
            \\  %t{[s]s} = add.v8xi32 {[last]s}, %m{[s]s}
            \\
        , .{ .s = name, .w = weight, .last = last });
        last = "%t" ++ name;
    }
    params = "%a: v8xi32, %b: v8xi32, %c: v8xi32, %d: v8xi32, %e: v8xi32, %f: v8xi32, %g: v8xi32, %h: v8xi32, " ++
        "%n: i64, %i: v8xi32, %s: v4xi32, %j: v8xi32";
    break :blk "func @weighted(" ++ params ++ ") -> v8xi32 {\n" ++
        "entry:\n" ++
        "  %s0 = extract.0 %s\n" ++
        "  %s3 = extract.3 %s\n" ++
        "  %seven = const.i32 7\n" ++
        "  %s7 = mul.i32 %s3, %seven\n" ++
        "  %n32 = trunc.i32 %n\n" ++
        "  %x = add.i32 %n32, %s0\n" ++
        "  %y = add.i32 %x, %s7\n" ++
        "  %small = splat.v8xi32 %y\n" ++
        body ++
        "  ret " ++ last ++ "\n}\n" ++
        \\func @forward(%callee: ptr, %p: ptr, %out: ptr) -> void {
        \\entry:
        \\  %a = load.v8xi32 %p, align 4
        \\  %q = ptradd %p, 32
        \\  %b = load.v8xi32 %q, align 4
        \\  %s = load.v4xi32 %p, align 4
        \\  %n = const.i64 11
        \\  %r = call.v8xi32 %callee(%a, %b, %a, %b, %a, %b, %a, %b, %n, %a, %s, %b)
        \\  store.v8xi32 %out, %r, align 4
        \\  ret
        \\}
        \\
    ;
};

test "256-bit vectors cross the C ABI in both directions" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .windows) return error.SkipZigTest;
    // NOTE: the Zig side only uses `ymm` registers when the tests are built for AVX2.
    if (!builtin.cpu.has(.x86, .avx2) or !host_cpu.hasAvx2()) return error.SkipZigTest;

    const a: Lanes = .{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const b: Lanes = .{ 10, 20, 30, 40, 50, 60, 70, 80 };
    const s: Small = .{ 1, 2, 3, 4 };
    const expected = weighted(a, b, a, b, a, b, a, b, 11, a, s, b);

    for ([_]u8{ 0, 2 }) |level| {
        var ctx = try ir.Context.init(gpa);
        defer ctx.deinit();
        const module = try text.parseModule(gpa, &ctx, many_source);
        var jit = Jit.init(gpa);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = level, .features = .{ .avx2 = true } });

        const compiled: *const Many = @ptrCast(@alignCast(jit.lookup("weighted") orelse return error.TestUnexpectedResult));
        try std.testing.expectEqual(expected, compiled(a, b, a, b, a, b, a, b, 11, a, s, b));

        const Forward = *const fn (*const Many, *const [2]Lanes, *Lanes) callconv(.c) void;
        const forward: Forward = @ptrCast(@alignCast(jit.lookup("forward") orelse return error.TestUnexpectedResult));
        const input = [2]Lanes{ a, b };
        var out: Lanes = undefined;
        forward(&weighted, &input, &out);
        const first: Small = .{ a[0], a[1], a[2], a[3] };
        try std.testing.expectEqual(weighted(a, b, a, b, a, b, a, b, 11, a, first, b), out);
    }
}

const Stacked = extern struct { lanes: [8]u32 };

fn readStacked(n: u64, value: Stacked) callconv(.c) u64 {
    var sum = n;
    for (value.lanes, 1..) |lane, weight| sum += lane * weight;
    return sum;
}

test "unnamed 256-bit arguments of a variadic call go on the stack" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .windows) return error.SkipZigTest;
    if (!host_cpu.hasAvx2()) return error.SkipZigTest;
    // NOTE: a struct this large is read from where System V puts an unnamed `__m256`.
    const source =
        \\func @f(%callee: ptr, %p: ptr) -> i64 {
        \\entry:
        \\  %v = load.v8xi32 %p, align 4
        \\  %n = const.i64 100
        \\  %r = call.i64 %callee(%n, ..., %v)
        \\  ret %r
        \\}
        \\
    ;
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try text.parseModule(gpa, &ctx, source);
    var jit = Jit.init(gpa);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = 2, .features = .{ .avx2 = true } });

    const F = *const fn (*const fn (u64, Stacked) callconv(.c) u64, *const Stacked) callconv(.c) u64;
    const f: F = @ptrCast(@alignCast(jit.lookup("f") orelse return error.TestUnexpectedResult));
    const input: Stacked = .{ .lanes = .{ 1, 2, 3, 4, 5, 6, 7, 8 } };
    try std.testing.expectEqual(readStacked(100, input), f(&readStacked, &input));
}

test "vector arguments leave the integer registers to a following struct" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .windows) return error.SkipZigTest;
    const source =
        \\struct @pair size 16 align 8 { i64 0, i64 8 }
        \\func @f(%a: v4xi32, %b: v4xi32, %c: v4xi32, %d: v4xi32, %e: v4xi32, %g: v4xi32, %p: ptr byval @pair) -> i64 {
        \\entry:
        \\  %x = load.i64 %p
        \\  %q = ptradd %p, 8
        \\  %y = load.i64 %q
        \\  %h = const.i64 100
        \\  %m = mul.i64 %x, %h
        \\  %r = add.i64 %m, %y
        \\  ret %r
        \\}
        \\
    ;
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try text.parseModule(gpa, &ctx, source);
    var jit = Jit.init(gpa);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = 2 });

    const F = *const fn (Small, Small, Small, Small, Small, Small, Pair) callconv(.c) u64;
    const f: F = @ptrCast(@alignCast(jit.lookup("f") orelse return error.TestUnexpectedResult));
    const v: Small = .{ 1, 2, 3, 4 };
    try std.testing.expectEqual(@as(u64, 305), f(v, v, v, v, v, v, .{ .a = 3, .b = 5 }));
}
