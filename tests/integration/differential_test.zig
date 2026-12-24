const std = @import("std");
const ir = @import("../../src/ir/mod.zig");
const text = @import("../../src/ir/text/mod.zig");
const interp = @import("../../src/interp/mod.zig");
const jit_mod = @import("../../src/jit/mod.zig");
const atomics_ir = @embedFile("../fixtures/atomics/atomics.ig");

fn expectedAtomicAll(x: u64, bits: u7) u64 {
    const mask: u64 = if (bits == 64) ~@as(u64, 0) else (@as(u64, 1) << @as(u6, @intCast(bits))) - 1;
    const xm = x & mask;
    const old_add: u64 = 10;
    var mem: u64 = (10 +% xm) & mask;
    const old_sub = mem;
    mem = (mem -% xm) & mask;
    const old_xor = mem;
    mem = (mem ^ xm) & mask;
    const old_or = mem;
    mem = (mem | xm) & mask;
    const old_and = mem;
    mem = (mem & xm) & mask;
    const old_xchg = mem;
    mem = xm;
    const load = mem;
    const cx1 = mem;
    mem = 10 & mask;
    const cx2 = mem;
    const final = mem;
    return (old_add +% old_sub +% old_xor +% old_or +% old_and +% old_xchg +% load +% cx1 +% cx2 +% final) & mask;
}

const SourceCase = struct {
    source: []const u8,
    func: []const u8,
    arg: i64,
    expected: i64,
};

fn checkIntCase(source: []const u8, func_name: []const u8, arg: i64, expected: i64) !void {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();

    const module = try text.parseModule(std.testing.allocator, &ctx, source);
    const func = module.findFunction(func_name) orelse return error.MissingFunction;
    const i64_ty = try ctx.typeInt(64);

    const interpreted = try interp.evalFunction(std.testing.allocator, func, &.{
        .{ .ty = i64_ty, .bits = @as(u64, @bitCast(arg)) },
    });

    var jit = jit_mod.Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(module, .{});
    const addr = jit.lookup(func_name) orelse return error.MissingFunction;
    const compiled_fn: *const fn (i64) callconv(.c) i64 = @ptrCast(@alignCast(addr));
    const compiled = compiled_fn(arg);

    try std.testing.expectEqual(expected, @as(i64, @bitCast(@as(u64, @truncate(interpreted.bits)))));
    try std.testing.expectEqual(expected, compiled);
}

test "differential integer arithmetic and comparisons" {
    try checkIntCase(
        \\func @calc(%x: i64) -> i64 {
        \\entry:
        \\  %a = add.i64 %x, 7
        \\  %b = mul.i64 %a, 3
        \\  %c = sdiv.i64 %b, 2
        \\  %d = srem.i64 %c, 5
        \\  %e = shl.i64 %d, 4
        \\  %f = ashr.i64 %e, 1
        \\  %g = xor.i64 %f, 255
        \\  %h = and.i64 %g, 1023
        \\  %cmp = icmp.sgt.i64 %h, 100
        \\  %sel = select %cmp, %h, %x
        \\  ret %sel
        \\}
    ,
        "calc",
        11,
        239,
    );
}

test "differential loop and memory" {
    const source =
        \\func @sum(%n: i64) -> i64 {
        \\entry:
        \\  %buf = alloca.i64 10, align 8
        \\  %z = const.i64 0
        \\  %c = icmp.sgt.i64 %n, %z
        \\  brif %c, fill(%z), sum_loop(%z, %z)
        \\fill(%fi: i64):
        \\  %off = shl.i64 %fi, 3
        \\  %p = ptradd %buf, %off
        \\  %v = add.i64 %fi, 1
        \\  store.i64 %p, %v, align 8
        \\  %next = add.i64 %fi, 1
        \\  %more = icmp.slt.i64 %next, %n
        \\  brif %more, fill(%next), sum_loop(%z, %z)
        \\sum_loop(%si: i64, %sacc: i64):
        \\  %off2 = shl.i64 %si, 3
        \\  %p2 = ptradd %buf, %off2
        \\  %loaded = load.i64 %p2, align 8
        \\  %acc2 = add.i64 %sacc, %loaded
        \\  %next2 = add.i64 %si, 1
        \\  %more2 = icmp.slt.i64 %next2, %n
        \\  brif %more2, sum_loop(%next2, %acc2), done(%acc2)
        \\done(%r: i64):
        \\  ret %r
        \\}
    ;
    try checkIntCase(source, "sum", 10, 55);
}

test "differential recursion" {
    try checkIntCase(
        \\func @fact(%n: i64) -> i64 {
        \\entry:
        \\  %one = const.i64 1
        \\  %base = icmp.sle.i64 %n, %one
        \\  brif %base, done(%one), step(%n)
        \\step(%x: i64):
        \\  %m = sub.i64 %x, %one
        \\  %r = call.i64 @fact(%m)
        \\  %v = mul.i64 %x, %r
        \\  ret %v
        \\done(%v2: i64):
        \\  ret %v2
        \\}
    ,
        "fact",
        10,
        3628800,
    );
}

test "differential floats" {
    const source =
        \\func @fcalc(%x: f64) -> f64 {
        \\entry:
        \\  %two = const.f64 2.0
        \\  %a = fmul.f64 %x, %two
        \\  %b = fadd.f64 %a, %two
        \\  %c = fdiv.f64 %b, %two
        \\  %cmp = fcmp.ogt.f64 %c, %two
        \\  %sel = select %cmp, %c, %two
        \\  ret %sel
        \\}
    ;
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const module = try text.parseModule(std.testing.allocator, &ctx, source);
    const func = module.findFunction("fcalc") orelse return error.MissingFunction;
    const f64_ty = try ctx.typeFloat(64);
    const input: f64 = 3.5;
    const interpreted = try interp.evalFunction(std.testing.allocator, func, &.{
        .{ .ty = f64_ty, .bits = @as(u64, @bitCast(input)) },
    });

    var jit = jit_mod.Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(module, .{});
    const addr = jit.lookup("fcalc") orelse return error.MissingFunction;
    const compiled_fn: *const fn (f64) callconv(.c) f64 = @ptrCast(@alignCast(addr));
    const compiled = compiled_fn(input);
    const interp_value: f64 = @bitCast(@as(u64, @truncate(interpreted.bits)));
    try std.testing.expectApproxEqAbs(@as(f64, 4.5), interp_value, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 4.5), compiled, 1e-12);
}

test "differential atomics across widths and pointer cmpxchg" {
    const gpa = std.testing.allocator;
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try text.parseModule(gpa, &ctx, atomics_ir);

    var jit = jit_mod.Jit.init(gpa);
    defer jit.deinit();
    try jit.addModule(module, .{});

    const fn64 = module.findFunction("i64_all") orelse return error.MissingFunction;
    const j64: *const fn (i64) callconv(.c) i64 = @ptrCast(@alignCast(jit.lookup("i64_all").?));
    const i64_ty = try ctx.typeInt(64);
    for ([_]i64{ 5, -3 }) |x| {
        const interpreted = try interp.evalFunction(gpa, fn64, &.{
            .{ .ty = i64_ty, .bits = @as(u128, @as(u64, @bitCast(@as(i64, x)))) },
        });
        const expected = expectedAtomicAll(@bitCast(@as(i64, x)), 64);
        try std.testing.expectEqual(expected, @as(u64, @truncate(interpreted.bits)));
        try std.testing.expectEqual(expected, @as(u64, @bitCast(j64(x))));
    }

    const fn32 = module.findFunction("i32_all") orelse return error.MissingFunction;
    const j32: *const fn (i32) callconv(.c) i32 = @ptrCast(@alignCast(jit.lookup("i32_all").?));
    const i32_ty = try ctx.typeInt(32);
    for ([_]i32{ 5, -3 }) |x| {
        const interpreted = try interp.evalFunction(gpa, fn32, &.{
            .{ .ty = i32_ty, .bits = @as(u32, @bitCast(x)) },
        });
        const expected = expectedAtomicAll(@as(u64, @as(u32, @bitCast(@as(i32, x)))), 32);
        try std.testing.expectEqual(expected, @as(u64, @as(u32, @truncate(interpreted.bits))));
        try std.testing.expectEqual(expected, @as(u64, @as(u32, @bitCast(j32(x)))));
    }

    const fn16 = module.findFunction("i16_all") orelse return error.MissingFunction;
    const j16: *const fn (i16) callconv(.c) i16 = @ptrCast(@alignCast(jit.lookup("i16_all").?));
    const i16_ty = try ctx.typeInt(16);
    for ([_]i16{ 5, -3 }) |x| {
        const interpreted = try interp.evalFunction(gpa, fn16, &.{
            .{ .ty = i16_ty, .bits = @as(u16, @bitCast(x)) },
        });
        const expected = expectedAtomicAll(@as(u64, @as(u16, @bitCast(@as(i16, x)))), 16);
        try std.testing.expectEqual(expected, @as(u64, @as(u16, @truncate(interpreted.bits))));
        try std.testing.expectEqual(expected, @as(u64, @as(u16, @bitCast(j16(x)))));
    }

    const fn8 = module.findFunction("i8_all") orelse return error.MissingFunction;
    const j8: *const fn (i8) callconv(.c) i8 = @ptrCast(@alignCast(jit.lookup("i8_all").?));
    const i8_ty = try ctx.typeInt(8);
    for ([_]i8{ 5, -3 }) |x| {
        const interpreted = try interp.evalFunction(gpa, fn8, &.{
            .{ .ty = i8_ty, .bits = @as(u8, @bitCast(x)) },
        });
        const expected = expectedAtomicAll(@as(u64, @as(u8, @bitCast(@as(i8, x)))), 8);
        try std.testing.expectEqual(expected, @as(u64, @as(u8, @truncate(interpreted.bits))));
        try std.testing.expectEqual(expected, @as(u64, @as(u8, @bitCast(j8(x)))));
    }

    var a: u64 = 0;
    var b: u64 = 0;
    var slot: usize = 0;
    const ptr_fn: *const fn (*usize, *anyopaque, *anyopaque) callconv(.c) i64 =
        @ptrCast(@alignCast(jit.lookup("ptr_ops").?));
    const result = ptr_fn(&slot, &a, &b);
    try std.testing.expectEqual(@as(i64, 2), result);
    try std.testing.expectEqual(@intFromPtr(&b), slot);
}
