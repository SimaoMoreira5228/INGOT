const std = @import("std");
const ir = @import("../../src/ir/ir.zig");
const text = @import("../../src/ir/text.zig");
const interp = @import("../../src/interp/interp.zig");
const jit_mod = @import("../../src/jit/jit.zig");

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
