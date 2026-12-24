const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const types = @import("../../../src/ir/types.zig");
const builder_mod = @import("../../../src/ir/builder.zig");
const jit_mod = @import("../../../src/jit/mod.zig");

const Jit = jit_mod.Jit;
const FunctionBuilder = builder_mod.FunctionBuilder;
const Type = types.Type;
const Value = ir.Value;

fn lookupFunction(comptime Fn: type, jit: *Jit, name: []const u8) !Fn {
    const raw = jit.lookup(name) orelse return error.TestUnexpectedResult;
    return @ptrCast(@alignCast(raw));
}

test "jit block parameter swap and parallel edge copies" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("swap_mod");
    const i64_ty = try ctx.typeInt(64);
    const params = [_]*const Type{i64_ty};
    const func = try mod.createFunction("swap_loop", .c, &params, i64_ty);
    var fb = try FunctionBuilder.init(func);
    const iters = try fb.paramVar(0, "iters");
    const loop = try fb.newBlock("loop");
    const pa = try loop.addParam(i64_ty, "a");
    const pb = try loop.addParam(i64_ty, "b");
    const pn = try loop.addParam(i64_ty, "n");
    const exit = try fb.newBlock("exit");
    const pexit = try exit.addParam(i64_ty, "result");

    const one = try fb.constInt(i64_ty, 1);
    const two = try fb.constInt(i64_ty, 2);
    const n_entry = try fb.use(iters);
    _ = try fb.brArgs(loop, &.{ one, two, n_entry });

    fb.at(loop);
    const one_body = try fb.constInt(i64_ty, 1);
    const cond = try fb.icmp(.sgt, pn, one_body);
    const n_next = try fb.binary(.sub, pn, one_body, .{});
    _ = try fb.brifArgs(cond, loop, &.{ pb, pa, n_next }, exit, &.{pa});

    fb.at(exit);
    _ = try fb.ret(pexit);

    try fb.seal(loop);
    try fb.seal(exit);
    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const Fn = *const fn (i64) callconv(.c) i64;
    const swap_loop = try lookupFunction(Fn, &jit, "swap_loop");
    inline for (.{ 1, 2, 3, 4, 5, 10 }) |iterations| {
        const expected: i64 = if (iterations % 2 == 0) 2 else 1;
        try std.testing.expectEqual(expected, swap_loop(iterations));
    }
}

test "jit direct calls, recursion, mutual calls, and external symbols" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("call_mod");
    const i64_ty = try ctx.typeInt(64);
    const i32_ty = try ctx.typeInt(32);

    const callee = try mod.createFunction("callee", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(callee);
        const x = try fb.paramVar(0, "x");
        const one = try fb.constInt(i64_ty, 1);
        const doubled = try fb.binary(.mul, try fb.use(x), one, .{});
        _ = try fb.ret(doubled);
    }

    const caller = try mod.createFunction("caller", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(caller);
        const x = try fb.paramVar(0, "x");
        const y = try fb.call(.{ .function = callee }, &.{try fb.use(x)}, i64_ty, .c);
        _ = try fb.ret(y);
    }

    const factorial = try mod.createFunction("factorial", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(factorial);
        const n = try fb.paramVar(0, "n");
        const base = try fb.newBlock("base");
        const rec = try fb.newBlock("rec");
        const one = try fb.constInt(i64_ty, 1);
        const cond = try fb.icmp(.sle, try fb.use(n), one);
        _ = try fb.brif(cond, base, rec);

        fb.at(base);
        _ = try fb.ret(one);

        fb.at(rec);
        const n_rec = try fb.use(n);
        const n_minus = try fb.binary(.sub, n_rec, one, .{});
        const sub_result = try fb.call(.{ .function = factorial }, &.{n_minus}, i64_ty, .c);
        const product = try fb.binary(.mul, n_rec, sub_result, .{});
        _ = try fb.ret(product);

        try fb.seal(base);
        try fb.seal(rec);
    }

    const is_even = try mod.createFunction("is_even", .c, &.{i64_ty}, i64_ty);
    const is_odd = try mod.createFunction("is_odd", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(is_even);
        const n = try fb.paramVar(0, "n");
        const zero = try fb.constInt(i64_ty, 0);
        const one = try fb.constInt(i64_ty, 1);
        const base = try fb.newBlock("base");
        const rec = try fb.newBlock("rec");
        const cond = try fb.icmp(.eq, try fb.use(n), zero);
        _ = try fb.brif(cond, base, rec);
        fb.at(base);
        _ = try fb.ret(one);
        fb.at(rec);
        const n_minus = try fb.binary(.sub, try fb.use(n), one, .{});
        const res = try fb.call(.{ .function = is_odd }, &.{n_minus}, i64_ty, .c);
        _ = try fb.ret(res);
        try fb.seal(base);
        try fb.seal(rec);
    }
    {
        var fb = try FunctionBuilder.init(is_odd);
        const n = try fb.paramVar(0, "n");
        const zero = try fb.constInt(i64_ty, 0);
        const one = try fb.constInt(i64_ty, 1);
        const base = try fb.newBlock("base");
        const rec = try fb.newBlock("rec");
        const cond = try fb.icmp(.eq, try fb.use(n), zero);
        _ = try fb.brif(cond, base, rec);
        fb.at(base);
        _ = try fb.ret(zero);
        fb.at(rec);
        const n_minus = try fb.binary(.sub, try fb.use(n), one, .{});
        const res = try fb.call(.{ .function = is_even }, &.{n_minus}, i64_ty, .c);
        _ = try fb.ret(res);
        try fb.seal(base);
        try fb.seal(rec);
    }

    const ext_abs = try mod.createFunction("ext_abs", .c, &.{i32_ty}, i32_ty);
    {
        var fb = try FunctionBuilder.init(ext_abs);
        const x = try fb.paramVar(0, "x");
        const res = try fb.call(.{ .symbol = "abs" }, &.{try fb.use(x)}, i32_ty, .c);
        _ = try fb.ret(res);
    }

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const Unary = *const fn (i64) callconv(.c) i64;
    try std.testing.expectEqual(@as(i64, 21), (try lookupFunction(Unary, &jit, "caller"))(21));
    try std.testing.expectEqual(@as(i64, 42), (try lookupFunction(Unary, &jit, "callee"))(42));

    const factorial_fn = try lookupFunction(Unary, &jit, "factorial");
    try std.testing.expectEqual(@as(i64, 1), factorial_fn(0));
    try std.testing.expectEqual(@as(i64, 1), factorial_fn(1));
    try std.testing.expectEqual(@as(i64, 120), factorial_fn(5));
    try std.testing.expectEqual(@as(i64, 3628800), factorial_fn(10));

    const is_even_fn = try lookupFunction(Unary, &jit, "is_even");
    const is_odd_fn = try lookupFunction(Unary, &jit, "is_odd");
    try std.testing.expectEqual(@as(i64, 1), is_even_fn(10));
    try std.testing.expectEqual(@as(i64, 0), is_even_fn(11));
    try std.testing.expectEqual(@as(i64, 1), is_odd_fn(11));
    try std.testing.expectEqual(@as(i64, 0), is_odd_fn(10));

    const ExtAbsFn = *const fn (i32) callconv(.c) i32;
    const ext_abs_fn = try lookupFunction(ExtAbsFn, &jit, "ext_abs");
    try std.testing.expectEqual(@as(i32, 9), ext_abs_fn(-9));
    try std.testing.expectEqual(@as(i32, 4), ext_abs_fn(4));
}

test "jit indirect call and select" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("indirect_mod");
    const i64_ty = try ctx.typeInt(64);
    const ptr_ty = try ctx.typePtr(0);

    {
        const params = [_]*const Type{i64_ty};
        const twice = try mod.createFunction("twice", .c, &params, i64_ty);
        var fb = try FunctionBuilder.init(twice);
        const x = try fb.paramVar(0, "x");
        const two = try fb.constInt(i64_ty, 2);
        _ = try fb.ret(try fb.binary(.mul, try fb.use(x), two, .{}));
    }
    {
        const params = [_]*const Type{ ptr_ty, i64_ty };
        const apply = try mod.createFunction("apply", .c, &params, i64_ty);
        var fb = try FunctionBuilder.init(apply);
        const f = try fb.paramVar(0, "f");
        const x = try fb.paramVar(1, "x");
        const res = try fb.callIndirect(try fb.use(f), &.{try fb.use(x)}, i64_ty, .c);
        _ = try fb.ret(res);
    }
    {
        const params = [_]*const Type{ i64_ty, i64_ty, i64_ty };
        const choose = try mod.createFunction("choose", .c, &params, i64_ty);
        var fb = try FunctionBuilder.init(choose);
        const cond_i = try fb.paramVar(0, "c");
        const a = try fb.paramVar(1, "a");
        const b = try fb.paramVar(2, "b");
        const zero = try fb.constInt(i64_ty, 0);
        const cond = try fb.icmp(.ne, try fb.use(cond_i), zero);
        const selected = try fb.select(cond, try fb.use(a), try fb.use(b));
        _ = try fb.ret(selected);
    }

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const apply_ptr = try lookupFunction(*const fn (?*anyopaque, i64) callconv(.c) i64, &jit, "apply");
    const raw_twice = jit.lookup("twice") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i64, 42), apply_ptr(raw_twice, 21));

    const choose = try lookupFunction(*const fn (i64, i64, i64) callconv(.c) i64, &jit, "choose");
    try std.testing.expectEqual(@as(i64, 11), choose(1, 11, 22));
    try std.testing.expectEqual(@as(i64, 22), choose(0, 11, 22));
    try std.testing.expectEqual(@as(i64, 11), choose(-5, 11, 22));
}

test "jit multi-module symbols, failures, freeze, and negative ptradd" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const i64_ty = try ctx.typeInt(64);
    const ptr_ty = try ctx.typePtr(0);

    const mod_a = try ctx.createModule("module_a");
    {
        const func = try mod_a.createFunction("base", .c, &.{i64_ty}, i64_ty);
        var fb = try FunctionBuilder.init(func);
        const x = try fb.paramVar(0, "x");
        const one = try fb.constInt(i64_ty, 1);
        _ = try fb.ret(try fb.binary(.add, try fb.use(x), one, .{}));
    }
    {
        const func = try mod_a.createFunction("frozen", .c, &.{i64_ty}, i64_ty);
        var fb = try FunctionBuilder.init(func);
        const x = try fb.paramVar(0, "x");
        _ = try fb.ret(try fb.freeze(try fb.use(x)));
    }
    {
        const func = try mod_a.createFunction("read_before", .c, &.{ptr_ty}, i64_ty);
        var fb = try FunctionBuilder.init(func);
        const p = try fb.paramVar(0, "p");
        const offset = try fb.constInt(i64_ty, -8);
        const target = try fb.ptradd(try fb.use(p), offset, true);
        const value = try fb.load(i64_ty, target, .{ .alignment = 8 });
        _ = try fb.ret(value);
    }

    const mod_b = try ctx.createModule("module_b");
    {
        const func = try mod_b.createFunction("use_base", .c, &.{i64_ty}, i64_ty);
        var fb = try FunctionBuilder.init(func);
        const x = try fb.paramVar(0, "x");
        const result = try fb.call(.{ .symbol = "base" }, &.{try fb.use(x)}, i64_ty, .c);
        _ = try fb.ret(result);
    }

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod_a, .{});
    try jit.addModule(mod_b, .{});

    const Unary = *const fn (i64) callconv(.c) i64;
    try std.testing.expectEqual(@as(i64, 42), (try lookupFunction(Unary, &jit, "base"))(41));
    try std.testing.expectEqual(@as(i64, 42), (try lookupFunction(Unary, &jit, "use_base"))(41));
    try std.testing.expectEqual(@as(i64, -77), (try lookupFunction(Unary, &jit, "frozen"))(-77));
    try std.testing.expect(jit.lookup("missing") == null);

    const values = [_]i64{ 10, 20, 30 };
    const read_before = try lookupFunction(*const fn (*const i64) callconv(.c) i64, &jit, "read_before");
    try std.testing.expectEqual(@as(i64, 10), read_before(&values[1]));

    const mod_bad = try ctx.createModule("module_bad");
    {
        const func = try mod_bad.createFunction("bad", .c, &.{i64_ty}, i64_ty);
        var fb = try FunctionBuilder.init(func);
        const x = try fb.paramVar(0, "x");
        const result = try fb.call(.{ .symbol = "__ingot_missing_symbol__" }, &.{try fb.use(x)}, i64_ty, .c);
        _ = try fb.ret(result);
    }
    try std.testing.expectError(error.SymbolNotFound, jit.addModule(mod_bad, .{}));
    try std.testing.expect(jit.lookup("bad") == null);
    try std.testing.expectEqual(@as(i64, 100), (try lookupFunction(Unary, &jit, "use_base"))(99));
}

test "jit void functions and void calls" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("void_mod");
    const i64_ty = try ctx.typeInt(64);
    const void_ty = try ctx.typeVoid();
    const ptr_ty = try ctx.typePtr(0);

    const store_one = try mod.createFunction("store_one", .c, &.{ptr_ty}, void_ty);
    {
        var fb = try FunctionBuilder.init(store_one);
        const p = try fb.paramVar(0, "p");
        const value = try fb.constInt(i64_ty, 42);
        _ = try fb.store(try fb.use(p), value, .{ .alignment = 8 });
        _ = try fb.ret(null);
    }
    const run = try mod.createFunction("run", .c, &.{ptr_ty}, void_ty);
    {
        var fb = try FunctionBuilder.init(run);
        const p = try fb.paramVar(0, "p");
        _ = try fb.call(.{ .function = store_one }, &.{try fb.use(p)}, void_ty, .c);
        _ = try fb.ret(null);
    }

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const RunFn = *const fn (*i64) callconv(.c) void;
    const run_fn = try lookupFunction(RunFn, &jit, "run");
    var value: i64 = 0;
    run_fn(&value);
    try std.testing.expectEqual(@as(i64, 42), value);
}

test "jit accepts an empty module" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("empty_mod");

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});
    try std.testing.expect(jit.lookup("nothing") == null);
}
