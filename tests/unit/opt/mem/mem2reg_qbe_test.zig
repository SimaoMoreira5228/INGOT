const std = @import("std");
const ir = @import("../../../../src/ir/ir.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/interp.zig");
const optimize = @import("../../../../src/opt/optimize.zig");
const qbe = @import("../../../../src/frontend/qbe/qbe.zig");
const jit_mod = @import("../../../../src/jit/jit.zig");

const alloc = std.testing.allocator;

fn optimizeChecked(module: *ir.Module) !void {
    try verifier.verifyModule(alloc, module);
    try optimize.optimizeModule(alloc, module, 1);
    try verifier.verifyModule(alloc, module);
}

fn countOp(func: *ir.Function, op: ir.Op) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |v| : (cur = v.next) {
            if (v.op == op) count += 1;
        }
    }
    return count;
}

fn expectNoMemoryOps(func: *ir.Function) !void {
    try std.testing.expectEqual(@as(usize, 0), countOp(func, .alloca));
    try std.testing.expectEqual(@as(usize, 0), countOp(func, .load));
    try std.testing.expectEqual(@as(usize, 0), countOp(func, .store));
}

fn lookup(comptime Fn: type, jit: *jit_mod.Jit, name: []const u8) !Fn {
    const raw = jit.lookup(name) orelse return error.MissingFunction;
    return @ptrCast(@alignCast(raw));
}

const qbe_source =
    \\export function w $sum(w %n) {
    \\@start
    \\  %i =l alloc4 4
    \\  %acc =l alloc4 4
    \\  storew 0, %i
    \\  storew 0, %acc
    \\  jmp @loop
    \\@loop
    \\  %iv =w loadw %i
    \\  %av =w loadw %acc
    \\  %cond =w csltw %iv, %n
    \\  jnz %cond, @body, @done
    \\@body
    \\  %av2 =w add %av, %iv
    \\  %iv2 =w add %iv, 1
    \\  storew %av2, %acc
    \\  storew %iv2, %i
    \\  jmp @loop
    \\@done
    \\  %res =w loadw %acc
    \\  ret %res
    \\}
    \\export function l $fib(l %n) {
    \\@start
    \\  %a =l alloc8 8
    \\  %b =l alloc8 8
    \\  %i =l alloc8 8
    \\  storel 0, %a
    \\  storel 1, %b
    \\  storel 0, %i
    \\  jmp @loop
    \\@loop
    \\  %iv =l loadl %i
    \\  %cond =w csltl %iv, %n
    \\  jnz %cond, @body, @done
    \\@body
    \\  %av =l loadl %a
    \\  %bv =l loadl %b
    \\  %next =l add %av, %bv
    \\  storel %bv, %a
    \\  storel %next, %b
    \\  %iv2 =l add %iv, 1
    \\  storel %iv2, %i
    \\  jmp @loop
    \\@done
    \\  %res =l loadl %a
    \\  ret %res
    \\}
    \\export function d $fscale(d %x, d %y) {
    \\@start
    \\  %slot =l alloc8 8
    \\  stored %x, %slot
    \\  %v =d loadd %slot
    \\  %r =d mul %v, %y
    \\  stored %r, %slot
    \\  %out =d loadd %slot
    \\  ret %out
    \\}
;

test "mem2reg promotes qbe byte buffer locals with matching jit results" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try qbe.importModule(alloc, &orig_ctx, qbe_source);
    const opt = try qbe.importModule(alloc, &opt_ctx, qbe_source);
    try optimizeChecked(opt);

    const sum_func = opt.findFunction("sum").?;
    const fib_func = opt.findFunction("fib").?;
    const fscale_func = opt.findFunction("fscale").?;
    try expectNoMemoryOps(sum_func);
    try expectNoMemoryOps(fib_func);
    try expectNoMemoryOps(fscale_func);

    const orig_i32 = try orig_ctx.typeInt(32);
    const orig_i64 = try orig_ctx.typeInt(64);
    const orig_f64 = try orig_ctx.typeFloat(64);
    const opt_i32 = try opt_ctx.typeInt(32);
    const opt_i64 = try opt_ctx.typeInt(64);
    const opt_f64 = try opt_ctx.typeFloat(64);

    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(opt, .{ .opt_level = 1 });

    const SumFn = *const fn (i32) callconv(.c) i32;
    const FibFn = *const fn (i64) callconv(.c) i64;
    const FscaleFn = *const fn (f64, f64) callconv(.c) f64;
    const sum_fn = try lookup(SumFn, &jit, "sum");
    const fib_fn = try lookup(FibFn, &jit, "fib");
    const fscale_fn = try lookup(FscaleFn, &jit, "fscale");

    for ([_]i64{ 0, 1, 2, 5, 10 }) |n| {
        const orig_input = [_]interp.Result{interp.Result.fromInt(orig_i32, n)};
        const opt_input = [_]interp.Result{interp.Result.fromInt(opt_i32, n)};
        const before = try interp.evalFunction(alloc, orig.findFunction("sum").?, &orig_input);
        defer before.deinit(alloc);
        const after = try interp.evalFunction(alloc, opt.findFunction("sum").?, &opt_input);
        defer after.deinit(alloc);
        try std.testing.expectEqual(before.bits, after.bits);
        const expected_bits: u32 = @truncate(after.bits);
        const expected: i32 = @bitCast(expected_bits);
        try std.testing.expectEqual(expected, sum_fn(@intCast(n)));
    }

    for ([_]i64{ 0, 1, 2, 3, 10, 15 }) |n| {
        const orig_input = [_]interp.Result{interp.Result.fromInt(orig_i64, n)};
        const opt_input = [_]interp.Result{interp.Result.fromInt(opt_i64, n)};
        const before = try interp.evalFunction(alloc, orig.findFunction("fib").?, &orig_input);
        defer before.deinit(alloc);
        const after = try interp.evalFunction(alloc, opt.findFunction("fib").?, &opt_input);
        defer after.deinit(alloc);
        try std.testing.expectEqual(before.bits, after.bits);
        const expected: i64 = @bitCast(@as(u64, @truncate(after.bits)));
        try std.testing.expectEqual(expected, fib_fn(n));
    }

    const float_pairs = [_][2]f64{
        .{ 1.5, 2.25 },
        .{ -3.0, 0.5 },
        .{ 0.0, 4.0 },
    };
    for (float_pairs) |pair| {
        const orig_input = [_]interp.Result{
            interp.Result.fromFloat(orig_f64, @bitCast(pair[0])),
            interp.Result.fromFloat(orig_f64, @bitCast(pair[1])),
        };
        const opt_input = [_]interp.Result{
            interp.Result.fromFloat(opt_f64, @bitCast(pair[0])),
            interp.Result.fromFloat(opt_f64, @bitCast(pair[1])),
        };
        const before = try interp.evalFunction(alloc, orig.findFunction("fscale").?, &orig_input);
        defer before.deinit(alloc);
        const after = try interp.evalFunction(alloc, opt.findFunction("fscale").?, &opt_input);
        defer after.deinit(alloc);
        try std.testing.expectEqual(before.bits, after.bits);
        const expected_bits: u64 = @truncate(after.bits);
        const actual = fscale_fn(pair[0], pair[1]);
        try std.testing.expectEqual(expected_bits, @as(u64, @bitCast(actual)));
    }
}
