const std = @import("std");
const builtin = @import("builtin");
const ir = @import("../../../src/ir/mod.zig");
const types = @import("../../../src/ir/types.zig");
const builder_mod = @import("../../../src/ir/builder.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const codegen = @import("../../../src/backend/x86_64/mod.zig");
const elf = @import("../../../src/emit/elf/mod.zig");
const jit_mod = @import("../../../src/jit/mod.zig");

const Jit = jit_mod.Jit;
const FunctionBuilder = builder_mod.FunctionBuilder;
const Type = types.Type;
const Value = ir.Value;

fn lookupFunction(comptime Fn: type, jit: *Jit, name: []const u8) !Fn {
    const raw = jit.lookup(name) orelse return error.TestUnexpectedResult;
    return @ptrCast(@alignCast(raw));
}

fn buildTailSum(mod: *ir.Module, i64_ty: *const Type) !void {
    const params = [_]*const Type{ i64_ty, i64_ty };
    const func = try mod.createFunction("sum_tail", .c, &params, i64_ty);
    var fb = try FunctionBuilder.init(func);
    const n = try fb.paramVar(0, "n");
    const acc = try fb.paramVar(1, "acc");
    const done = try fb.newBlock("done");
    const done_acc = try done.addParam(i64_ty, "result");
    const step = try fb.newBlock("step");

    const zero = try fb.constInt(i64_ty, 0);
    const cond = try fb.icmp(.sle, try fb.use(n), zero);
    _ = try fb.brifArgs(cond, done, &.{try fb.use(acc)}, step, &.{});

    fb.at(done);
    _ = try fb.ret(done_acc);

    fb.at(step);
    const one = try fb.constInt(i64_ty, 1);
    const n_next = try fb.binary(.sub, try fb.use(n), one, .{});
    const acc_next = try fb.binary(.add, try fb.use(acc), try fb.use(n), .{});
    const result = try fb.callWithTail(.{ .function = func }, &.{ n_next, acc_next }, i64_ty, .c, true);
    _ = try fb.ret(result);

    try fb.seal(done);
    try fb.seal(step);
}

fn buildMutualTail(mod: *ir.Module, i64_ty: *const Type) !void {
    const params = [_]*const Type{i64_ty};
    const is_even = try mod.createFunction("is_even", .c, &params, i64_ty);
    const is_odd = try mod.createFunction("is_odd", .c, &params, i64_ty);

    {
        var fb = try FunctionBuilder.init(is_even);
        const n = try fb.paramVar(0, "n");
        const base = try fb.newBlock("base");
        const rec = try fb.newBlock("rec");
        const zero = try fb.constInt(i64_ty, 0);
        const one = try fb.constInt(i64_ty, 1);
        const cond = try fb.icmp(.eq, try fb.use(n), zero);
        _ = try fb.brif(cond, base, rec);

        fb.at(base);
        _ = try fb.ret(one);

        fb.at(rec);
        const n_minus = try fb.binary(.sub, try fb.use(n), one, .{});
        const result = try fb.callWithTail(.{ .function = is_odd }, &.{n_minus}, i64_ty, .c, true);
        _ = try fb.ret(result);

        try fb.seal(base);
        try fb.seal(rec);
    }

    {
        var fb = try FunctionBuilder.init(is_odd);
        const n = try fb.paramVar(0, "n");
        const base = try fb.newBlock("base");
        const rec = try fb.newBlock("rec");
        const zero = try fb.constInt(i64_ty, 0);
        const one = try fb.constInt(i64_ty, 1);
        const cond = try fb.icmp(.eq, try fb.use(n), zero);
        _ = try fb.brif(cond, base, rec);

        fb.at(base);
        _ = try fb.ret(zero);

        fb.at(rec);
        const n_minus = try fb.binary(.sub, try fb.use(n), one, .{});
        const result = try fb.callWithTail(.{ .function = is_even }, &.{n_minus}, i64_ty, .c, true);
        _ = try fb.ret(result);

        try fb.seal(base);
        try fb.seal(rec);
    }
}

test "jit tail recursive integer loops use constant stack" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("tail_int");
    const i64_ty = try ctx.typeInt(64);

    try buildTailSum(mod, i64_ty);
    try buildMutualTail(mod, i64_ty);

    const inc = try mod.createFunction("inc", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(inc);
        const x = try fb.paramVar(0, "x");
        const one = try fb.constInt(i64_ty, 1);
        _ = try fb.ret(try fb.binary(.add, try fb.use(x), one, .{}));
    }

    const caller = try mod.createFunction("non_tail_caller", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(caller);
        const x = try fb.paramVar(0, "x");
        const result = try fb.call(.{ .function = inc }, &.{try fb.use(x)}, i64_ty, .c);
        _ = try fb.ret(result);
    }

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const sum_tail = try lookupFunction(*const fn (i64, i64) callconv(.c) i64, &jit, "sum_tail");
    try std.testing.expectEqual(@as(i64, 0), sum_tail(0, 0));
    try std.testing.expectEqual(@as(i64, 15), sum_tail(5, 0));
    try std.testing.expectEqual(@as(i64, 500000500000), sum_tail(1_000_000, 0));

    const Unary = *const fn (i64) callconv(.c) i64;
    const is_even = try lookupFunction(Unary, &jit, "is_even");
    const is_odd = try lookupFunction(Unary, &jit, "is_odd");
    try std.testing.expectEqual(@as(i64, 1), is_even(0));
    try std.testing.expectEqual(@as(i64, 0), is_even(1));
    try std.testing.expectEqual(@as(i64, 1), is_even(1_000_000));
    try std.testing.expectEqual(@as(i64, 1), is_odd(1_000_001));
    try std.testing.expectEqual(@as(i64, 0), is_odd(1_000_000));

    const non_tail_caller = try lookupFunction(Unary, &jit, "non_tail_caller");
    try std.testing.expectEqual(@as(i64, 42), non_tail_caller(41));
}

test "jit tail calls with float arguments and maximum register arguments" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("tail_float");
    const i64_ty = try ctx.typeInt(64);
    const f64_ty = try ctx.typeFloat(64);

    const float_params = [_]*const Type{ f64_ty, i64_ty, f64_ty };
    const float_tail = try mod.createFunction("float_tail", .c, &float_params, f64_ty);
    {
        var fb = try FunctionBuilder.init(float_tail);
        const x = try fb.paramVar(0, "x");
        const n = try fb.paramVar(1, "n");
        const acc = try fb.paramVar(2, "acc");
        const done = try fb.newBlock("done");
        const done_acc = try done.addParam(f64_ty, "result");
        const step = try fb.newBlock("step");

        const zero = try fb.constInt(i64_ty, 0);
        const cond = try fb.icmp(.sle, try fb.use(n), zero);
        _ = try fb.brifArgs(cond, done, &.{try fb.use(acc)}, step, &.{});

        fb.at(done);
        _ = try fb.ret(done_acc);

        fb.at(step);
        const one = try fb.constInt(i64_ty, 1);
        const one_float = try fb.constFloat(f64_ty, @bitCast(@as(f64, 1.0)));
        const n_next = try fb.binary(.sub, try fb.use(n), one, .{});
        const x_next = try fb.binary(.fadd, try fb.use(x), one_float, .{});
        const acc_next = try fb.binary(.fadd, try fb.use(acc), try fb.use(x), .{});
        const result = try fb.callWithTail(
            .{ .function = float_tail },
            &.{ x_next, n_next, acc_next },
            f64_ty,
            .c,
            true,
        );
        _ = try fb.ret(result);

        try fb.seal(done);
        try fb.seal(step);
    }

    const max_params = [_]*const Type{
        i64_ty, i64_ty, i64_ty, i64_ty, i64_ty, i64_ty,
        f64_ty, f64_ty, f64_ty, f64_ty, f64_ty, f64_ty,
        f64_ty, f64_ty,
    };
    const max_regs = try mod.createFunction("max_regs", .c, &max_params, f64_ty);
    {
        var fb = try FunctionBuilder.init(max_regs);
        var acc = try fb.constFloat(f64_ty, @bitCast(@as(f64, 0.0)));
        for (0..6) |i| {
            const param = try fb.paramVar(@intCast(i), null);
            const value = try fb.convert(.sitofp, try fb.use(param), f64_ty);
            acc = try fb.binary(.fadd, acc, value, .{});
        }
        for (6..14) |i| {
            const param = try fb.paramVar(@intCast(i), null);
            acc = try fb.binary(.fadd, acc, try fb.use(param), .{});
        }
        _ = try fb.ret(acc);
    }

    const tail_max = try mod.createFunction("tail_max_regs", .c, &max_params, f64_ty);
    {
        var fb = try FunctionBuilder.init(tail_max);
        const args = try std.testing.allocator.alloc(*Value, max_params.len);
        defer std.testing.allocator.free(args);
        for (0..max_params.len) |i| {
            const param = try fb.paramVar(@intCast(i), null);
            args[i] = try fb.use(param);
        }
        const result = try fb.callWithTail(.{ .function = max_regs }, args, f64_ty, .c, true);
        _ = try fb.ret(result);
    }

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const FloatTailFn = *const fn (f64, i64, f64) callconv(.c) f64;
    const float_tail_fn = try lookupFunction(FloatTailFn, &jit, "float_tail");
    try std.testing.expectEqual(@as(f64, 0.0), float_tail_fn(1.0, 0, 0.0));
    try std.testing.expectEqual(@as(f64, 5050.0), float_tail_fn(1.0, 100, 0.0));

    const MaxFn = *const fn (i64, i64, i64, i64, i64, i64, f64, f64, f64, f64, f64, f64, f64, f64) callconv(.c) f64;
    const tail_max_fn = try lookupFunction(MaxFn, &jit, "tail_max_regs");
    const result = tail_max_fn(1, 2, 3, 4, 5, 6, 1.5, 2.5, 3.5, 4.5, 5.5, 6.5, 7.5, 8.5);
    try std.testing.expectEqual(@as(f64, 61.0), result);
}

test "jit indirect tail calls" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("tail_indirect");
    const i64_ty = try ctx.typeInt(64);
    const ptr_ty = try ctx.typePtr(0);

    const sum_params = [_]*const Type{ ptr_ty, i64_ty, i64_ty };
    const sum_indirect = try mod.createFunction("sum_indirect", .c, &sum_params, i64_ty);
    {
        var fb = try FunctionBuilder.init(sum_indirect);
        const self = try fb.paramVar(0, "self");
        const n = try fb.paramVar(1, "n");
        const acc = try fb.paramVar(2, "acc");
        const done = try fb.newBlock("done");
        const done_acc = try done.addParam(i64_ty, "result");
        const step = try fb.newBlock("step");

        const zero = try fb.constInt(i64_ty, 0);
        const cond = try fb.icmp(.sle, try fb.use(n), zero);
        _ = try fb.brifArgs(cond, done, &.{try fb.use(acc)}, step, &.{});

        fb.at(done);
        _ = try fb.ret(done_acc);

        fb.at(step);
        const one = try fb.constInt(i64_ty, 1);
        const n_next = try fb.binary(.sub, try fb.use(n), one, .{});
        const acc_next = try fb.binary(.add, try fb.use(acc), try fb.use(n), .{});
        const result = try fb.callIndirectWithTail(
            try fb.use(self),
            &.{ try fb.use(self), n_next, acc_next },
            i64_ty,
            .c,
            true,
        );
        _ = try fb.ret(result);

        try fb.seal(done);
        try fb.seal(step);
    }

    const twice = try mod.createFunction("twice", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(twice);
        const x = try fb.paramVar(0, "x");
        const two = try fb.constInt(i64_ty, 2);
        _ = try fb.ret(try fb.binary(.mul, try fb.use(x), two, .{}));
    }

    const apply_params = [_]*const Type{ ptr_ty, i64_ty };
    const apply_tail = try mod.createFunction("apply_tail", .c, &apply_params, i64_ty);
    {
        var fb = try FunctionBuilder.init(apply_tail);
        const f = try fb.paramVar(0, "f");
        const x = try fb.paramVar(1, "x");
        const result = try fb.callIndirectWithTail(try fb.use(f), &.{try fb.use(x)}, i64_ty, .c, true);
        _ = try fb.ret(result);
    }

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const raw_sum = jit.lookup("sum_indirect") orelse return error.TestUnexpectedResult;
    const SumIndirectFn = *const fn (?*anyopaque, i64, i64) callconv(.c) i64;
    const sum_indirect_fn = try lookupFunction(SumIndirectFn, &jit, "sum_indirect");
    try std.testing.expectEqual(@as(i64, 500000500000), sum_indirect_fn(raw_sum, 1_000_000, 0));

    const raw_twice = jit.lookup("twice") orelse return error.TestUnexpectedResult;
    const ApplyFn = *const fn (?*anyopaque, i64) callconv(.c) i64;
    const apply_tail_fn = try lookupFunction(ApplyFn, &jit, "apply_tail");
    try std.testing.expectEqual(@as(i64, 42), apply_tail_fn(raw_twice, 21));
}

test "jit void and f32 tail calls" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("tail_void_f32");
    const i64_ty = try ctx.typeInt(64);
    const f32_ty = try ctx.typeFloat(32);
    const ptr_ty = try ctx.typePtr(0);
    const void_ty = try ctx.typeVoid();

    const set_one = try mod.createFunction("set_one", .c, &.{ptr_ty}, void_ty);
    {
        var fb = try FunctionBuilder.init(set_one);
        const p = try fb.paramVar(0, "p");
        const one = try fb.constInt(i64_ty, 1);
        _ = try fb.store(try fb.use(p), one, .{ .alignment = 8 });
        _ = try fb.ret(null);
    }

    const tail_void = try mod.createFunction("tail_void", .c, &.{ptr_ty}, void_ty);
    {
        var fb = try FunctionBuilder.init(tail_void);
        const p = try fb.paramVar(0, "p");
        _ = try fb.callWithTail(.{ .function = set_one }, &.{try fb.use(p)}, void_ty, .c, true);
        _ = try fb.ret(null);
    }

    const f32_id = try mod.createFunction("f32_id", .c, &.{f32_ty}, f32_ty);
    {
        var fb = try FunctionBuilder.init(f32_id);
        const x = try fb.paramVar(0, "x");
        _ = try fb.ret(try fb.use(x));
    }

    const f32_tail = try mod.createFunction("f32_tail", .c, &.{f32_ty}, f32_ty);
    {
        var fb = try FunctionBuilder.init(f32_tail);
        const x = try fb.paramVar(0, "x");
        const result = try fb.callWithTail(.{ .function = f32_id }, &.{try fb.use(x)}, f32_ty, .c, true);
        _ = try fb.ret(result);
    }

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const tail_void_fn = try lookupFunction(*const fn (*i64) callconv(.c) void, &jit, "tail_void");
    var value: i64 = 0;
    tail_void_fn(&value);
    try std.testing.expectEqual(@as(i64, 1), value);

    const f32_tail_fn = try lookupFunction(*const fn (f32) callconv(.c) f32, &jit, "f32_tail");
    try std.testing.expectEqual(@as(f32, 1.5), f32_tail_fn(1.5));
}

test "jit rejects tail calls in alloca functions and preserve_none tail calls" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const i64_ty = try ctx.typeInt(64);

    {
        const mod = try ctx.createModule("tail_alloca");
        const func = try mod.createFunction("alloca_tail", .c, &.{i64_ty}, i64_ty);
        var fb = try FunctionBuilder.init(func);
        const x = try fb.paramVar(0, "x");
        _ = try fb.alloca(i64_ty, null, 8);
        const result = try fb.callWithTail(.{ .function = func }, &.{try fb.use(x)}, i64_ty, .c, true);
        _ = try fb.ret(result);

        try verifier.verifyModule(std.testing.allocator, mod);
        try std.testing.expectError(error.Unsupported, codegen.compileModule(std.testing.allocator, mod, .{}));

        var jit = Jit.init(std.testing.allocator);
        defer jit.deinit();
        try std.testing.expectError(error.Unsupported, jit.addModule(mod, .{}));
    }

    {
        const mod = try ctx.createModule("tail_preserve_none");
        const func = try mod.createFunction("preserve_none_tail", .c, &.{i64_ty}, i64_ty);
        var fb = try FunctionBuilder.init(func);
        const x = try fb.paramVar(0, "x");
        const result = try fb.callWithTail(.{ .function = func }, &.{try fb.use(x)}, i64_ty, .preserve_none, true);
        _ = try fb.ret(result);

        try verifier.verifyModule(std.testing.allocator, mod);
        try std.testing.expectError(error.Unsupported, codegen.compileModule(std.testing.allocator, mod, .{}));
    }
}

test "ELF tail calls link and run with a C harness" {
    if (builtin.os.tag != .linux or builtin.cpu.arch != .x86_64) return error.SkipZigTest;

    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("tail_elf");
    const i64_ty = try ctx.typeInt(64);
    const i32_ty = try ctx.typeInt(32);

    const helper = try mod.createFunction("helper", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(helper);
        const x = try fb.paramVar(0, "x");
        const one = try fb.constInt(i64_ty, 1);
        _ = try fb.ret(try fb.binary(.add, try fb.use(x), one, .{}));
    }

    const tail_defined = try mod.createFunction("tail_defined", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(tail_defined);
        const x = try fb.paramVar(0, "x");
        const result = try fb.callWithTail(.{ .function = helper }, &.{try fb.use(x)}, i64_ty, .c, true);
        _ = try fb.ret(result);
    }

    const tail_external = try mod.createFunction("tail_external", .c, &.{i32_ty}, i32_ty);
    {
        var fb = try FunctionBuilder.init(tail_external);
        const x = try fb.paramVar(0, "x");
        const result = try fb.callWithTail(.{ .symbol = "abs" }, &.{try fb.use(x)}, i32_ty, .c, true);
        _ = try fb.ret(result);
    }

    const compiled = try codegen.compileModule(std.testing.allocator, mod, .{});
    defer {
        std.testing.allocator.free(compiled.text);
        std.testing.allocator.free(compiled.functions);
        std.testing.allocator.free(compiled.relocs);
        std.testing.allocator.free(compiled.data);
        std.testing.allocator.free(compiled.globals);
        std.testing.allocator.free(compiled.traps);
    }

    try std.testing.expectEqual(@as(usize, 2), compiled.relocs.len);
    const expected_symbols = [_][]const u8{ "helper", "abs" };
    for (compiled.relocs, expected_symbols) |reloc, symbol| {
        try std.testing.expectEqual(codegen.RelocKind.jump32, reloc.kind);
        try std.testing.expectEqual(@as(i64, -4), reloc.addend);
        try std.testing.expectEqualStrings(symbol, reloc.symbol);
        const field: usize = reloc.offset;
        try std.testing.expect(field >= 1);
        try std.testing.expect(field + 4 <= compiled.text.len);
        try std.testing.expectEqual(@as(u8, 0xE9), compiled.text[field - 1]);
        try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, compiled.text[field..][0..4]);
    }

    const object_bytes = try elf.emitElf64(
        std.testing.allocator,
        compiled.text,
        compiled.functions,
        compiled.relocs,
        compiled.data,
        compiled.globals,
        compiled.traps,
    );
    defer std.testing.allocator.free(object_bytes);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    try tmp.dir.writeFile(io, .{ .sub_path = "tail.o", .data = object_bytes });
    const object_path = try tmp.dir.realPathFileAlloc(io, "tail.o", std.testing.allocator);
    defer std.testing.allocator.free(object_path);

    const harness =
        \\#include <stdlib.h>
        \\long tail_defined(long);
        \\int tail_external(int);
        \\int main(void) {
        \\    if (tail_defined(41) != 42) return 1;
        \\    if (tail_external(-9) != 9) return 2;
        \\    return 0;
        \\}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "harness.c", .data = harness });
    const harness_path = try tmp.dir.realPathFileAlloc(io, "harness.c", std.testing.allocator);
    defer std.testing.allocator.free(harness_path);
    const exe_path = try std.fmt.allocPrint(std.testing.allocator, "{s}.exe", .{object_path});
    defer std.testing.allocator.free(exe_path);

    const link = try std.process.run(std.testing.allocator, io, .{
        .argv = &.{ "gcc", "-no-pie", "-Wl,-z,noexecstack", object_path, harness_path, "-o", exe_path },
    });
    defer std.testing.allocator.free(link.stdout);
    defer std.testing.allocator.free(link.stderr);
    if (!link.term.success()) {
        std.debug.print("gcc failed: {s}\n", .{link.stderr});
        return error.TestUnexpectedResult;
    }

    const run = try std.process.run(std.testing.allocator, io, .{
        .argv = &.{exe_path},
    });
    defer std.testing.allocator.free(run.stdout);
    defer std.testing.allocator.free(run.stderr);
    if (!run.term.success()) {
        std.debug.print("harness failed: {s}\n", .{run.stderr});
        return error.TestUnexpectedResult;
    }
}
