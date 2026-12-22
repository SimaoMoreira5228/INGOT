const std = @import("std");
const ir = @import("../../../../src/ir/ir.zig");
const types = @import("../../../../src/ir/types.zig");
const builder_mod = @import("../../../../src/ir/builder.zig");
const jit_mod = @import("../../../../src/jit/jit.zig");
const mir_codegen = @import("../../../../src/backend/x86_64/mir_codegen.zig");

const Jit = jit_mod.Jit;
const FunctionBuilder = builder_mod.FunctionBuilder;
const Type = types.Type;

fn lookupFunction(comptime Fn: type, jit: *Jit, name: []const u8) !Fn {
    const raw = jit.lookup(name) orelse return error.TestUnexpectedResult;
    return @ptrCast(@alignCast(raw));
}

test "mir supports scalar C functions and rejects fallback features" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("support_mod");
    const i64_ty = try ctx.typeInt(64);
    const ptr_ty = try ctx.typePtr(0);

    const ok = try mod.createFunction("ok", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(ok);
        const x = try fb.paramVar(0, "x");
        _ = try fb.ret(try fb.freeze(try fb.use(x)));
    }
    try std.testing.expect(mir_codegen.supports(ok));

    const custom = try mod.createFunction("custom", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(custom);
        const x = try fb.paramVar(0, "x");
        _ = try fb.ret(try fb.use(x));
    }
    custom.cc = .{ .custom = "vm" };
    try std.testing.expect(!mir_codegen.supports(custom));

    const tail = try mod.createFunction("tail", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(tail);
        const x = try fb.paramVar(0, "x");
        const res = try fb.callWithTail(.{ .function = tail }, &.{try fb.use(x)}, i64_ty, .c, true);
        _ = try fb.ret(res);
    }
    try std.testing.expect(!mir_codegen.supports(tail));

    const trap_fn = try mod.createFunction("trap_fn", .c, &.{}, i64_ty);
    {
        var fb = try FunctionBuilder.init(trap_fn);
        _ = try fb.trap(1);
    }
    try std.testing.expect(!mir_codegen.supports(trap_fn));

    const bounds = try mod.createFunction("bounds", .c, &.{ i64_ty, i64_ty }, i64_ty);
    {
        var fb = try FunctionBuilder.init(bounds);
        const i = try fb.paramVar(0, "i");
        const len = try fb.paramVar(1, "len");
        _ = try fb.checkBounds(try fb.use(i), try fb.use(len), 1);
        _ = try fb.ret(try fb.use(i));
    }
    try std.testing.expect(!mir_codegen.supports(bounds));

    const secret = try mod.createFunction("secret", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(secret);
        const x = try fb.paramVar(0, "x");
        const value = try fb.use(x);
        fb.markSecret(value);
        _ = try fb.ret(value);
    }
    try std.testing.expect(!mir_codegen.supports(secret));

    const dynamic = try mod.createFunction("dynamic", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(dynamic);
        const n = try fb.paramVar(0, "n");
        const buf = try fb.alloca(i64_ty, try fb.use(n), 8);
        const one = try fb.constInt(i64_ty, 1);
        _ = try fb.ret(one);
        _ = buf;
    }
    try std.testing.expect(!mir_codegen.supports(dynamic));

    const null_ptr = try mod.createFunction("null_ptr", .c, &.{ptr_ty}, ptr_ty);
    {
        var fb = try FunctionBuilder.init(null_ptr);
        _ = try fb.paramVar(0, "p");
        const null_value = try fb.constNull(ptr_ty);
        _ = try fb.ret(null_value);
    }
    try std.testing.expect(mir_codegen.supports(null_ptr));
}

test "mir jit spills under integer register pressure and keeps callee-saved registers" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("pressure_mod");
    const i64_ty = try ctx.typeInt(64);

    const params = [_]*const Type{ i64_ty, i64_ty, i64_ty, i64_ty, i64_ty };
    const pressure = try mod.createFunction("pressure", .c, &params, i64_ty);
    {
        var fb = try FunctionBuilder.init(pressure);
        const a = try fb.paramVar(0, "a");
        const b = try fb.paramVar(1, "b");
        const c = try fb.paramVar(2, "c");
        const d = try fb.paramVar(3, "d");
        const e = try fb.paramVar(4, "e");
        const v0 = try fb.binary(.add, try fb.use(a), try fb.use(b), .{});
        const v1 = try fb.binary(.add, try fb.use(c), try fb.use(d), .{});
        const v2 = try fb.binary(.xor, try fb.use(a), try fb.use(c), .{});
        const v3 = try fb.binary(.sub, try fb.use(b), try fb.use(e), .{});
        const v4 = try fb.binary(.mul, try fb.use(c), try fb.use(e), .{});
        const v5 = try fb.binary(.xor, try fb.use(d), try fb.use(e), .{});
        const v6 = try fb.binary(.add, try fb.use(a), try fb.use(d), .{});
        const v7 = try fb.binary(.sub, try fb.use(c), try fb.use(b), .{});
        const r0 = try fb.binary(.add, v0, v1, .{});
        const r1 = try fb.binary(.add, v2, v3, .{});
        const r2 = try fb.binary(.add, v4, v5, .{});
        const r3 = try fb.binary(.add, v6, v7, .{});
        const r4 = try fb.binary(.add, r0, r1, .{});
        const r5 = try fb.binary(.add, r2, r3, .{});
        const result = try fb.binary(.add, r4, r5, .{});
        _ = try fb.ret(result);
    }

    const fib_params = [_]*const Type{i64_ty};
    const fib = try mod.createFunction("fib", .c, &fib_params, i64_ty);
    {
        var fb = try FunctionBuilder.init(fib);
        const n = try fb.paramVar(0, "n");
        const two = try fb.constInt(i64_ty, 2);
        const base = try fb.newBlock("base");
        const rec = try fb.newBlock("rec");
        const cond = try fb.icmp(.ult, try fb.use(n), two);
        _ = try fb.brif(cond, base, rec);
        fb.at(base);
        _ = try fb.ret(try fb.use(n));
        fb.at(rec);
        const n_value = try fb.use(n);
        const one = try fb.constInt(i64_ty, 1);
        const n1 = try fb.binary(.sub, n_value, one, .{});
        const n2 = try fb.binary(.sub, n_value, two, .{});
        const a = try fb.call(.{ .function = fib }, &.{n1}, i64_ty, .c);
        const b = try fb.call(.{ .function = fib }, &.{n2}, i64_ty, .c);
        _ = try fb.ret(try fb.binary(.add, a, b, .{}));
        try fb.seal(base);
        try fb.seal(rec);
    }

    const swap_params = [_]*const Type{i64_ty};
    const swap_loop = try mod.createFunction("swap_loop", .c, &swap_params, i64_ty);
    {
        var fb = try FunctionBuilder.init(swap_loop);
        const iters = try fb.paramVar(0, "iters");
        const loop = try fb.newBlock("loop");
        const pa = try loop.addParam(i64_ty, "a");
        const pb = try loop.addParam(i64_ty, "b");
        const pn = try loop.addParam(i64_ty, "n");
        const exit = try fb.newBlock("exit");
        const result = try exit.addParam(i64_ty, "result");
        const one = try fb.constInt(i64_ty, 1);
        const two = try fb.constInt(i64_ty, 2);
        _ = try fb.brArgs(loop, &.{ one, two, try fb.use(iters) });
        fb.at(loop);
        const one_body = try fb.constInt(i64_ty, 1);
        const cond = try fb.icmp(.sgt, pn, one_body);
        const next_n = try fb.binary(.sub, pn, one_body, .{});
        _ = try fb.brifArgs(cond, loop, &.{ pb, pa, next_n }, exit, &.{pa});
        fb.at(exit);
        _ = try fb.ret(result);
        try fb.seal(loop);
        try fb.seal(exit);
    }

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const PressureFn = *const fn (u64, u64, u64, u64, u64) callconv(.c) u64;
    const pressure_fn = try lookupFunction(PressureFn, &jit, "pressure");
    const inputs = [_][5]u64{
        .{ 1, 2, 3, 4, 5 },
        .{ 0xFFFFFFFFFFFFFFFF, 7, 9, 11, 13 },
        .{ 42, 17, 99, 3, 1000 },
    };
    for (inputs) |in| {
        const v0 = in[0] +% in[1];
        const v1 = in[2] +% in[3];
        const v2 = in[0] ^ in[2];
        const v3 = in[1] -% in[4];
        const v4 = in[2] *% in[4];
        const v5 = in[3] ^ in[4];
        const v6 = in[0] +% in[3];
        const v7 = in[2] -% in[1];
        const r0 = v0 +% v1;
        const r1 = v2 +% v3;
        const r2 = v4 +% v5;
        const r3 = v6 +% v7;
        const expected = (r0 +% r1) +% (r2 +% r3);
        try std.testing.expectEqual(expected, pressure_fn(in[0], in[1], in[2], in[3], in[4]));
    }

    const UnaryFn = *const fn (u64) callconv(.c) u64;
    const fib_fn = try lookupFunction(UnaryFn, &jit, "fib");
    try std.testing.expectEqual(@as(u64, 3524578), fib_fn(33));
    const swap_fn = try lookupFunction(UnaryFn, &jit, "swap_loop");
    try std.testing.expectEqual(@as(u64, 1), swap_fn(5));
    try std.testing.expectEqual(@as(u64, 2), swap_fn(6));
}

test "mir jit handles float spills, select, memory, global, and indirect calls" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("mir_float_memory_mod");
    const i64_ty = try ctx.typeInt(64);
    const f64_ty = try ctx.typeFloat(64);
    const ptr_ty = try ctx.typePtr(0);

    const sum_params = [_]*const Type{ f64_ty, f64_ty, f64_ty, f64_ty, f64_ty, f64_ty, f64_ty, f64_ty };
    const sum8 = try mod.createFunction("sum8", .c, &sum_params, f64_ty);
    {
        var fb = try FunctionBuilder.init(sum8);
        var vars: [8]*builder_mod.Var = undefined;
        for (0..8) |i| {
            vars[i] = try fb.paramVar(@intCast(i), null);
        }
        var acc = try fb.use(vars[0]);
        for (1..8) |i| {
            acc = try fb.binary(.fadd, acc, try fb.use(vars[i]), .{});
        }
        _ = try fb.ret(acc);
    }

    const select_params = [_]*const Type{ i64_ty, f64_ty, f64_ty };
    const choose = try mod.createFunction("choose", .c, &select_params, f64_ty);
    {
        var fb = try FunctionBuilder.init(choose);
        const c = try fb.paramVar(0, "c");
        const a = try fb.paramVar(1, "a");
        const b = try fb.paramVar(2, "b");
        const zero = try fb.constInt(i64_ty, 0);
        const cond = try fb.icmp(.ne, try fb.use(c), zero);
        const selected = try fb.select(cond, try fb.use(a), try fb.use(b));
        _ = try fb.ret(try fb.freeze(selected));
    }

    const global = try mod.createGlobal("counter", i64_ty, false);
    const init_bytes = [_]u8{ 5, 0, 0, 0, 0, 0, 0, 0 };
    global.init = init_bytes[0..];

    const mem = try mod.createFunction("memory", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(mem);
        const n = try fb.paramVar(0, "n");
        const four = try fb.constInt(i64_ty, 4);
        const zero = try fb.constInt(i64_ty, 0);
        const eight = try fb.constInt(i64_ty, 8);
        const ten = try fb.constInt(i64_ty, 10);
        const twenty = try fb.constInt(i64_ty, 20);
        const buf = try fb.alloca(i64_ty, four, 8);
        const p0 = try fb.ptradd(buf, zero, false);
        const p1 = try fb.ptradd(buf, eight, false);
        _ = try fb.store(p0, ten, .{ .alignment = 8 });
        _ = try fb.store(p1, twenty, .{ .alignment = 8 });
        const v0 = try fb.load(i64_ty, p0, .{ .alignment = 8 });
        const v1 = try fb.load(i64_ty, p1, .{ .alignment = 8 });
        const addr = try fb.globalAddr(global);
        const old = try fb.load(i64_ty, addr, .{ .alignment = 8 });
        const sum_ab = try fb.binary(.add, v0, v1, .{});
        const total = try fb.binary(.add, sum_ab, old, .{});
        const scaled = try fb.binary(.add, total, try fb.use(n), .{});
        _ = try fb.store(addr, scaled, .{ .alignment = 8 });
        _ = try fb.ret(scaled);
    }

    const twice = try mod.createFunction("twice", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(twice);
        const x = try fb.paramVar(0, "x");
        const two = try fb.constInt(i64_ty, 2);
        _ = try fb.ret(try fb.binary(.mul, try fb.use(x), two, .{}));
    }

    const apply = try mod.createFunction("apply", .c, &.{ ptr_ty, i64_ty }, i64_ty);
    {
        var fb = try FunctionBuilder.init(apply);
        const f = try fb.paramVar(0, "f");
        const x = try fb.paramVar(1, "x");
        const res = try fb.callIndirect(try fb.use(f), &.{try fb.use(x)}, i64_ty, .c);
        _ = try fb.ret(res);
    }

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const SumFn = *const fn (f64, f64, f64, f64, f64, f64, f64, f64) callconv(.c) f64;
    const sum_fn = try lookupFunction(SumFn, &jit, "sum8");
    try std.testing.expectEqual(@as(f64, 36.0), sum_fn(1, 2, 3, 4, 5, 6, 7, 8));

    const ChooseFn = *const fn (i64, f64, f64) callconv(.c) f64;
    const choose_fn = try lookupFunction(ChooseFn, &jit, "choose");
    try std.testing.expectEqual(@as(f64, 2.5), choose_fn(1, 2.5, 7.5));
    try std.testing.expectEqual(@as(f64, 7.5), choose_fn(0, 2.5, 7.5));

    const MemFn = *const fn (i64) callconv(.c) i64;
    const mem_fn = try lookupFunction(MemFn, &jit, "memory");
    try std.testing.expectEqual(@as(i64, 35), mem_fn(0));
    try std.testing.expectEqual(@as(i64, 66), mem_fn(1));

    const ApplyFn = *const fn (?*anyopaque, i64) callconv(.c) i64;
    const apply_fn = try lookupFunction(ApplyFn, &jit, "apply");
    const raw_twice = jit.lookup("twice") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i64, 42), apply_fn(raw_twice, 21));
}
