const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const types = @import("../../../src/ir/types.zig");
const text = @import("../../../src/ir/text/mod.zig");
const builder_mod = @import("../../../src/ir/builder.zig");
const jit_mod = @import("../../../src/jit/mod.zig");

const Jit = jit_mod.Jit;
const FunctionBuilder = builder_mod.FunctionBuilder;
const Type = types.Type;
const Value = ir.Value;

fn IntType(comptime bits: comptime_int, comptime signed: bool) type {
    return switch (bits) {
        8 => if (signed) i8 else u8,
        16 => if (signed) i16 else u16,
        32 => if (signed) i32 else u32,
        64 => if (signed) i64 else u64,
        else => @compileError("unsupported test integer width"),
    };
}

fn lookupFunction(comptime Fn: type, jit: *Jit, name: []const u8) !Fn {
    const raw = jit.lookup(name) orelse return error.TestUnexpectedResult;
    return @ptrCast(@alignCast(raw));
}

fn createBinaryFunction(mod: *ir.Module, name: []const u8, ty: *const Type, op: ir.Op) !void {
    const params = [_]*const Type{ ty, ty };
    const func = try mod.createFunction(name, .c, &params, ty);
    var fb = try FunctionBuilder.init(func);
    const a = try fb.paramVar(0, "a");
    const b = try fb.paramVar(1, "b");
    const result = try fb.binary(op, try fb.use(a), try fb.use(b), .{});
    _ = try fb.ret(result);
}

fn createCompareFunction(mod: *ir.Module, name: []const u8, ty: *const Type, pred: ir.CmpPred) !void {
    const i64_ty = try mod.ctx.typeInt(64);
    const params = [_]*const Type{ ty, ty };
    const func = try mod.createFunction(name, .c, &params, i64_ty);
    var fb = try FunctionBuilder.init(func);
    const a = try fb.paramVar(0, "a");
    const b = try fb.paramVar(1, "b");
    const cond = try fb.icmp(pred, try fb.use(a), try fb.use(b));
    const result = try fb.convert(.zext, cond, i64_ty);
    _ = try fb.ret(result);
}

test "jit integer arithmetic for all supported widths" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("int_ops");

    const bin_ops = [_]struct { op: ir.Op, label: []const u8 }{
        .{ .op = .add, .label = "add" },
        .{ .op = .sub, .label = "sub" },
        .{ .op = .mul, .label = "mul" },
        .{ .op = .udiv, .label = "udiv" },
        .{ .op = .urem, .label = "urem" },
        .{ .op = .sdiv, .label = "sdiv" },
        .{ .op = .srem, .label = "srem" },
        .{ .op = .and_, .label = "and" },
        .{ .op = .or_, .label = "or" },
        .{ .op = .xor, .label = "xor" },
        .{ .op = .shl, .label = "shl" },
        .{ .op = .lshr, .label = "lshr" },
        .{ .op = .ashr, .label = "ashr" },
    };

    inline for (.{ 8, 16, 32, 64 }) |bits| {
        const ty = try ctx.typeInt(bits);
        for (bin_ops) |item| {
            var name_buf: [32]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buf, "{s}_{d}", .{ item.label, bits });
            try createBinaryFunction(mod, name, ty, item.op);
        }
    }

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const raw_pairs = [_][2]u64{
        .{ 0, 0 },
        .{ 1, 1 },
        .{ 0xFFFFFFFFFFFFFFFF, 1 },
        .{ 0x8000000000000000, 0x7FFFFFFFFFFFFFFF },
        .{ 0x0123456789ABCDEF, 0xFEDCBA9876543210 },
        .{ 42, 17 },
    };

    inline for (.{ 8, 16, 32, 64 }) |bits| {
        const S = IntType(bits, true);
        const U = IntType(bits, false);
        const Fn = *const fn (S, S) callconv(.c) S;

        for (bin_ops) |item| {
            var name_buf: [32]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buf, "{s}_{d}", .{ item.label, bits });
            const func = try lookupFunction(Fn, &jit, name);

            switch (item.op) {
                .add, .sub, .mul, .and_, .or_, .xor => {
                    for (raw_pairs) |pair| {
                        const a: U = @truncate(pair[0]);
                        const b: U = @truncate(pair[1]);
                        const expected: U = switch (item.op) {
                            .add => a +% b,
                            .sub => a -% b,
                            .mul => a *% b,
                            .and_ => a & b,
                            .or_ => a | b,
                            .xor => a ^ b,
                            else => unreachable,
                        };
                        const got_s = func(@bitCast(a), @bitCast(b));
                        const got: U = @bitCast(got_s);
                        try std.testing.expectEqual(expected, got);
                    }
                },
                .udiv, .urem => {
                    for (raw_pairs) |pair| {
                        const a: U = @truncate(pair[0]);
                        const b: U = @truncate(pair[1]);
                        if (b == 0) continue;
                        const expected: U = if (item.op == .udiv) a / b else a % b;
                        const got_s = func(@bitCast(a), @bitCast(b));
                        const got: U = @bitCast(got_s);
                        try std.testing.expectEqual(expected, got);
                    }
                },
                .sdiv, .srem => {
                    for (raw_pairs) |pair| {
                        const a: U = @truncate(pair[0]);
                        const b: U = @truncate(pair[1]);
                        const a_s: S = @bitCast(a);
                        const b_s: S = @bitCast(b);
                        if (b_s == 0) continue;
                        if (a_s == std.math.minInt(S) and b_s == -1) continue;
                        const a_wide: i128 = a_s;
                        const b_wide: i128 = b_s;
                        const expected_wide: i128 = if (item.op == .sdiv) @divTrunc(a_wide, b_wide) else @rem(a_wide, b_wide);
                        const expected_s: S = @intCast(expected_wide);
                        const expected: U = @bitCast(expected_s);
                        const got_s = func(a_s, b_s);
                        const got: U = @bitCast(got_s);
                        try std.testing.expectEqual(expected, got);
                    }
                },
                .shl, .lshr, .ashr => {
                    const shifts = [_]usize{ 0, 1, bits / 2, bits - 1 };
                    for (raw_pairs) |pair| {
                        const a: U = @truncate(pair[0]);
                        const a_s: S = @bitCast(a);
                        for (shifts) |shift| {
                            const shift_bits: U = @intCast(shift);
                            const shift_s: S = @bitCast(shift_bits);
                            const got_s = func(a_s, shift_s);
                            const got: U = @bitCast(got_s);
                            const expected: U = switch (item.op) {
                                .shl => @truncate(@as(u128, a) << @intCast(shift)),
                                .lshr => @truncate(@as(u128, a) >> @intCast(shift)),
                                .ashr => blk: {
                                    const shifted: i128 = @as(i128, a_s) >> @intCast(shift);
                                    const narrowed: S = @intCast(shifted);
                                    break :blk @bitCast(narrowed);
                                },
                                else => unreachable,
                            };
                            try std.testing.expectEqual(expected, got);
                        }
                    }
                },
                else => return error.TestUnexpectedResult,
            }
        }
    }
}

test "jit integer comparisons for all predicates" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("int_cmp");

    const preds = [_]ir.CmpPred{
        .eq,
        .ne,
        .ult,
        .ule,
        .ugt,
        .uge,
        .slt,
        .sle,
        .sgt,
        .sge,
    };

    inline for (.{ 8, 64 }) |bits| {
        const ty = try ctx.typeInt(bits);
        for (preds) |pred| {
            var name_buf: [48]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buf, "cmp_{s}_{d}", .{ @tagName(pred), bits });
            try createCompareFunction(mod, name, ty, pred);
        }
    }

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const raw_pairs = [_][2]u64{
        .{ 0, 0 },
        .{ 0, 1 },
        .{ 1, 0 },
        .{ 0xFFFFFFFFFFFFFFFF, 0 },
        .{ 0, 0xFFFFFFFFFFFFFFFF },
        .{ 0x8000000000000000, 0x7FFFFFFFFFFFFFFF },
        .{ 0x7FFFFFFFFFFFFFFF, 0x8000000000000000 },
        .{ 0x80, 0x7F },
        .{ 0x7F, 0x80 },
        .{ 5, 5 },
        .{ 5, 6 },
    };

    inline for (.{ 8, 64 }) |bits| {
        const S = IntType(bits, true);
        const U = IntType(bits, false);
        const Fn = *const fn (S, S) callconv(.c) i64;

        for (preds) |pred| {
            var name_buf: [48]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buf, "cmp_{s}_{d}", .{ @tagName(pred), bits });
            const func = try lookupFunction(Fn, &jit, name);
            for (raw_pairs) |pair| {
                const a_u: U = @truncate(pair[0]);
                const b_u: U = @truncate(pair[1]);
                const a_s: S = @bitCast(a_u);
                const b_s: S = @bitCast(b_u);
                const expected_bool = switch (pred) {
                    .eq => a_u == b_u,
                    .ne => a_u != b_u,
                    .ult => a_u < b_u,
                    .ule => a_u <= b_u,
                    .ugt => a_u > b_u,
                    .uge => a_u >= b_u,
                    .slt => a_s < b_s,
                    .sle => a_s <= b_s,
                    .sgt => a_s > b_s,
                    .sge => a_s >= b_s,
                    else => unreachable,
                };
                const got = func(a_s, b_s);
                try std.testing.expectEqual(@as(i64, @intFromBool(expected_bool)), got);
            }
        }
    }
}

test "jit loop with memory loads and pointer arithmetic" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("sum_loop_mod");
    const i64_ty = try ctx.typeInt(64);
    const ptr_ty = try ctx.typePtr(0);

    const params = [_]*const Type{ ptr_ty, i64_ty };
    const func = try mod.createFunction("sum_loop", .c, &params, i64_ty);
    var fb = try FunctionBuilder.init(func);
    const a = try fb.paramVar(0, "a");
    const n = try fb.paramVar(1, "n");
    const acc = try fb.newVar(i64_ty, "acc");
    const i = try fb.newVar(i64_ty, "i");
    try fb.def(acc, try fb.constInt(i64_ty, 0));
    try fb.def(i, try fb.constInt(i64_ty, 0));

    const head = try fb.newBlock("head");
    const body = try fb.newBlock("body");
    const done = try fb.newBlock("done");
    _ = try fb.br(head);

    fb.at(head);
    const n_head = try fb.use(n);
    const i_head = try fb.use(i);
    const cond = try fb.icmp(.slt, i_head, n_head);
    _ = try fb.brif(cond, body, done);

    fb.at(body);
    const a_body = try fb.use(a);
    const i_body = try fb.use(i);
    const three = try fb.constInt(i64_ty, 3);
    const offset = try fb.binary(.shl, i_body, three, .{});
    const elem_ptr = try fb.ptradd(a_body, offset, true);
    const loaded = try fb.load(i64_ty, elem_ptr, .{ .alignment = 8 });
    const acc_body = try fb.use(acc);
    const next_acc = try fb.binary(.add, acc_body, loaded, .{});
    try fb.def(acc, next_acc);
    const one = try fb.constInt(i64_ty, 1);
    const next_i = try fb.binary(.add, i_body, one, .{});
    try fb.def(i, next_i);
    _ = try fb.br(head);

    fb.at(done);
    const result = try fb.use(acc);
    _ = try fb.ret(result);

    try fb.seal(head);
    try fb.seal(body);
    try fb.seal(done);

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const SumFn = *const fn ([*]const i64, i64) callconv(.c) i64;
    const sum_loop = try lookupFunction(SumFn, &jit, "sum_loop");
    const values = [_]i64{ 1, 2, 3, 4, 5, -10, 100 };
    try std.testing.expectEqual(@as(i64, 105), sum_loop(&values, values.len));
    try std.testing.expectEqual(@as(i64, 0), sum_loop(&values, 0));
    try std.testing.expectEqual(@as(i64, 3), sum_loop(&values, 2));
}

test "jit alloca load and store widths" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("mem_mod");
    const ptr_ty = try ctx.typePtr(0);

    inline for (.{ 8, 16, 32, 64 }) |bits| {
        const int_ty = try ctx.typeInt(bits);
        const i64_ty = try ctx.typeInt(64);
        const params = [_]*const Type{i64_ty};
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "roundtrip_i{d}", .{bits});
        const func = try mod.createFunction(name, .c, &params, i64_ty);
        var fb = try FunctionBuilder.init(func);
        const x = try fb.paramVar(0, "x");
        const alloca = try fb.alloca(int_ty, null, @max(1, bits / 8));
        const x_val = try fb.use(x);
        const narrowed = if (bits == 64) x_val else try fb.convert(.trunc, x_val, int_ty);
        _ = try fb.store(alloca, narrowed, .{ .alignment = @max(1, bits / 8) });
        const loaded = try fb.load(int_ty, alloca, .{ .alignment = @max(1, bits / 8) });
        const widened = if (bits == 64) loaded else try fb.convert(.zext, loaded, i64_ty);
        _ = try fb.ret(widened);
        _ = ptr_ty;
    }

    const float_specs = .{
        .{ .bits = 32, .name = "roundtrip_f32" },
        .{ .bits = 64, .name = "roundtrip_f64" },
    };
    inline for (float_specs) |spec| {
        const float_ty = try ctx.typeFloat(spec.bits);
        const params = [_]*const Type{float_ty};
        const func = try mod.createFunction(spec.name, .c, &params, float_ty);
        var fb = try FunctionBuilder.init(func);
        const x = try fb.paramVar(0, "x");
        const alloca = try fb.alloca(float_ty, null, spec.bits / 8);
        _ = try fb.store(alloca, try fb.use(x), .{ .alignment = spec.bits / 8 });
        const loaded = try fb.load(float_ty, alloca, .{ .alignment = spec.bits / 8 });
        _ = try fb.ret(loaded);
    }

    {
        const i1_ty = try ctx.typeInt(1);
        const i64_ty = try ctx.typeInt(64);
        const params = [_]*const Type{i64_ty};
        const func = try mod.createFunction("roundtrip_i1", .c, &params, i64_ty);
        var fb = try FunctionBuilder.init(func);
        const x = try fb.paramVar(0, "x");
        const alloca = try fb.alloca(i1_ty, null, 1);
        const zero = try fb.constInt(i64_ty, 0);
        const cond = try fb.icmp(.ne, try fb.use(x), zero);
        _ = try fb.store(alloca, cond, .{ .alignment = 1 });
        const loaded = try fb.load(i1_ty, alloca, .{ .alignment = 1 });
        const widened = try fb.convert(.zext, loaded, i64_ty);
        _ = try fb.ret(widened);
    }

    {
        const i64_ty = try ctx.typeInt(64);
        const func = try mod.createFunction("alloca_array_sum", .c, &.{}, i64_ty);
        var fb = try FunctionBuilder.init(func);
        const count = try fb.constInt(i64_ty, 4);
        const arr = try fb.alloca(i64_ty, count, 8);
        for (0..4) |index| {
            const offset_value: i128 = @intCast(index * 8);
            const offset = try fb.constInt(i64_ty, offset_value);
            const elem_ptr = try fb.ptradd(arr, offset, true);
            const val = try fb.constInt(i64_ty, @intCast(index + 1));
            _ = try fb.store(elem_ptr, val, .{ .alignment = 8 });
        }
        var sum: *Value = try fb.constInt(i64_ty, 0);
        for (0..4) |index| {
            const offset_value: i128 = @intCast(index * 8);
            const offset = try fb.constInt(i64_ty, offset_value);
            const elem_ptr = try fb.ptradd(arr, offset, true);
            const loaded = try fb.load(i64_ty, elem_ptr, .{ .alignment = 8 });
            sum = try fb.binary(.add, sum, loaded, .{});
        }
        _ = try fb.ret(sum);
    }

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    inline for (.{ 8, 16, 32, 64 }) |bits| {
        const Fn = *const fn (i64) callconv(.c) i64;
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "roundtrip_i{d}", .{bits});
        const func = try lookupFunction(Fn, &jit, name);
        const mask: u64 = if (bits == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(bits)) - 1;
        for ([_]i64{ 0, 1, -1, 0x123456789ABCDEF, -0x123456789ABCDEF }) |input| {
            const expected: i64 = @bitCast(@as(u64, @bitCast(input)) & mask);
            try std.testing.expectEqual(expected, func(input));
        }
    }

    {
        const Fn32 = *const fn (f32) callconv(.c) f32;
        const func32 = try lookupFunction(Fn32, &jit, "roundtrip_f32");
        const values = [_]f32{ 0.0, 1.5, -2.25, std.math.inf(f32), std.math.nan(f32) };
        for (values) |v| {
            const got = func32(v);
            if (std.math.isNan(v)) {
                try std.testing.expect(std.math.isNan(got));
            } else {
                try std.testing.expectEqual(@as(u32, @bitCast(v)), @as(u32, @bitCast(got)));
            }
        }

        const Fn64 = *const fn (f64) callconv(.c) f64;
        const func64 = try lookupFunction(Fn64, &jit, "roundtrip_f64");
        const values64 = [_]f64{ 0.0, -1.5, 3.141592653589793, std.math.inf(f64), -std.math.inf(f64), std.math.nan(f64) };
        for (values64) |v| {
            const got = func64(v);
            if (std.math.isNan(v)) {
                try std.testing.expect(std.math.isNan(got));
            } else {
                try std.testing.expectEqual(@as(u64, @bitCast(v)), @as(u64, @bitCast(got)));
            }
        }
    }

    {
        const Fn = *const fn (i64) callconv(.c) i64;
        const func = try lookupFunction(Fn, &jit, "roundtrip_i1");
        try std.testing.expectEqual(@as(i64, 0), func(0));
        try std.testing.expectEqual(@as(i64, 1), func(2));

        const arr_func = try lookupFunction(*const fn () callconv(.c) i64, &jit, "alloca_array_sum");
        try std.testing.expectEqual(@as(i64, 10), arr_func());
    }
}

fn createI1BinaryFunction(mod: *ir.Module, name: []const u8, op: ir.Op) !void {
    const i64_ty = try mod.ctx.typeInt(64);
    const i1_ty = try mod.ctx.typeInt(1);
    const params = [_]*const Type{ i64_ty, i64_ty };
    const func = try mod.createFunction(name, .c, &params, i64_ty);
    var fb = try FunctionBuilder.init(func);
    const a = try fb.paramVar(0, "a");
    const b = try fb.paramVar(1, "b");
    const av = try fb.convert(.trunc, try fb.use(a), i1_ty);
    const bv = try fb.convert(.trunc, try fb.use(b), i1_ty);
    const result = try fb.binary(op, av, bv, .{});
    const widened = try fb.convert(.zext, result, i64_ty);
    _ = try fb.ret(widened);
}

test "jit i1 arithmetic, shifts, division, and signed comparison" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("i1_ops");
    const i64_ty = try ctx.typeInt(64);
    const i1_ty = try ctx.typeInt(1);

    const ops = [_]struct { op: ir.Op, label: []const u8 }{
        .{ .op = .add, .label = "add" },
        .{ .op = .sub, .label = "sub" },
        .{ .op = .mul, .label = "mul" },
        .{ .op = .and_, .label = "and" },
        .{ .op = .or_, .label = "or" },
        .{ .op = .xor, .label = "xor" },
        .{ .op = .shl, .label = "shl" },
        .{ .op = .lshr, .label = "lshr" },
        .{ .op = .ashr, .label = "ashr" },
        .{ .op = .udiv, .label = "udiv" },
        .{ .op = .urem, .label = "urem" },
        .{ .op = .sdiv, .label = "sdiv" },
        .{ .op = .srem, .label = "srem" },
    };
    for (ops) |item| {
        var name_buf: [24]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "i1_{s}", .{item.label});
        try createI1BinaryFunction(mod, name, item.op);
    }
    {
        const params = [_]*const Type{ i64_ty, i64_ty };
        const func = try mod.createFunction("i1_slt", .c, &params, i64_ty);
        var fb = try FunctionBuilder.init(func);
        const a = try fb.paramVar(0, "a");
        const b = try fb.paramVar(1, "b");
        const av = try fb.convert(.trunc, try fb.use(a), i1_ty);
        const bv = try fb.convert(.trunc, try fb.use(b), i1_ty);
        const cond = try fb.icmp(.slt, av, bv);
        const widened = try fb.convert(.zext, cond, i64_ty);
        _ = try fb.ret(widened);
    }
    {
        const func = try mod.createFunction("i1_const", .c, &.{}, i64_ty);
        var fb = try FunctionBuilder.init(func);
        const one = try fb.constInt(i1_ty, 1);
        const widened = try fb.convert(.zext, one, i64_ty);
        _ = try fb.ret(widened);
    }

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const BinFn = *const fn (i64, i64) callconv(.c) i64;
    for (ops) |item| {
        var name_buf: [24]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "i1_{s}", .{item.label});
        const func = try lookupFunction(BinFn, &jit, name);
        for ([_][2]u64{ .{ 0, 0 }, .{ 0, 1 }, .{ 1, 0 }, .{ 1, 1 } }) |pair| {
            const a = pair[0];
            const b = pair[1];
            switch (item.op) {
                .add, .sub, .mul, .and_, .or_, .xor => {
                    const expected: u64 = switch (item.op) {
                        .add => (a +% b) & 1,
                        .sub => (a -% b) & 1,
                        .mul => (a * b) & 1,
                        .and_ => a & b,
                        .or_ => a | b,
                        .xor => a ^ b,
                        else => unreachable,
                    };
                    try std.testing.expectEqual(@as(i64, @intCast(expected)), func(@intCast(a), @intCast(b)));
                },
                .shl, .lshr, .ashr => {
                    const expected: u64 = switch (item.op) {
                        .shl => if (b == 0) a else 0,
                        .lshr => if (b == 0) a else 0,
                        .ashr => a,
                        else => unreachable,
                    };
                    try std.testing.expectEqual(@as(i64, @intCast(expected)), func(@intCast(a), @intCast(b)));
                },
                .udiv, .urem => {
                    if (b == 0) continue;
                    const expected = if (item.op == .udiv) a / b else a % b;
                    try std.testing.expectEqual(@as(i64, @intCast(expected)), func(@intCast(a), @intCast(b)));
                },
                .sdiv, .srem => {
                    if (b == 0) continue;
                    const sa: i64 = if (a == 1) -1 else 0;
                    const sb: i64 = if (b == 1) -1 else 0;
                    if (sa == -1 and sb == -1) continue;
                    const expected = if (item.op == .sdiv) @divTrunc(sa, sb) else @rem(sa, sb);
                    const expected_bits: u64 = @bitCast(expected);
                    try std.testing.expectEqual(@as(i64, @intCast(expected_bits & 1)), func(@intCast(a), @intCast(b)));
                },
                else => unreachable,
            }
        }
    }

    const slt = try lookupFunction(BinFn, &jit, "i1_slt");
    try std.testing.expectEqual(@as(i64, 0), slt(0, 0));
    try std.testing.expectEqual(@as(i64, 0), slt(0, 1));
    try std.testing.expectEqual(@as(i64, 1), slt(1, 0));
    try std.testing.expectEqual(@as(i64, 0), slt(1, 1));

    const const_fn = try lookupFunction(*const fn () callconv(.c) i64, &jit, "i1_const");
    try std.testing.expectEqual(@as(i64, 1), const_fn());
}

test "i128 shifts by a constant and products of extended halves are right" {
    const amounts = [_]u7{ 0, 1, 63, 64, 65, 127 };
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    for (amounts) |amount| {
        for ([_][]const u8{ "shl", "lshr", "ashr" }) |op| {
            try source.print(std.testing.allocator,
                \\func @{s}{d}(%lo: i64, %hi: i64, %half: i64) -> i64 {{
                \\entry:
                \\  %a = zext.i128 %lo
                \\  %b = zext.i128 %hi
                \\  %up = const.i128 64
                \\  %c = shl.i128 %b, %up
                \\  %v = or.i128 %a, %c
                \\  %by = const.i128 {d}
                \\  %r = {s}.i128 %v, %by
                \\  %down = lshr.i128 %r, %up
                \\  %low = trunc.i64 %r
                \\  %high = trunc.i64 %down
                \\  %take = trunc.i1 %half
                \\  %out = select %take, %high, %low
                \\  ret %out
                \\}}
                \\
            , .{ op, amount, amount, op });
        }
    }
    try source.appendSlice(std.testing.allocator,
        \\func @product(%x: i64, %y: i64, %half: i64) -> i64 {
        \\entry:
        \\  %a = zext.i128 %x
        \\  %b = zext.i128 %y
        \\  %p = mul.i128 %a, %b
        \\  %up = const.i128 64
        \\  %down = lshr.i128 %p, %up
        \\  %low = trunc.i64 %p
        \\  %high = trunc.i64 %down
        \\  %take = trunc.i1 %half
        \\  %out = select %take, %high, %low
        \\  ret %out
        \\}
        \\
    );

    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const module = try text.parseModule(std.testing.allocator, &ctx, source.items);
    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(module, .{});
    const Fn = *const fn (u64, u64, u64) callconv(.c) u64;

    const lo: u64 = 0x8123456789abcdef;
    const hi: u64 = 0xfedcba9876543210;
    const value = @as(u128, hi) << 64 | lo;
    inline for (amounts) |amount| {
        const expected = [_]struct { []const u8, u128 }{
            .{ "shl", value << amount },
            .{ "lshr", value >> amount },
            .{ "ashr", @bitCast(@as(i128, @bitCast(value)) >> amount) },
        };
        for (expected) |case| {
            var name: [16]u8 = undefined;
            const symbol = try std.fmt.bufPrint(&name, "{s}{d}", .{ case[0], amount });
            const run: Fn = @ptrCast(@alignCast(jit.lookup(symbol) orelse return error.TestUnexpectedResult));
            try std.testing.expectEqual(@as(u64, @truncate(case[1])), run(lo, hi, 0));
            try std.testing.expectEqual(@as(u64, @truncate(case[1] >> 64)), run(lo, hi, 1));
        }
    }

    const product: Fn = @ptrCast(@alignCast(jit.lookup("product") orelse return error.TestUnexpectedResult));
    const full = @as(u128, lo) * hi;
    try std.testing.expectEqual(@as(u64, @truncate(full)), product(lo, hi, 0));
    try std.testing.expectEqual(@as(u64, @truncate(full >> 64)), product(lo, hi, 1));
}

test "a frame address lies just above the locals of its own frame" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const module = try text.parseModule(std.testing.allocator, &ctx,
        \\func @gap() -> i64 {
        \\entry:
        \\  %one = const.i64 1
        \\  %local = alloca.i64 %one, align 8
        \\  %zero = const.i64 0
        \\  store.i64 %local, %zero
        \\  %frame = frame_address.ptr
        \\  %high = bitcast.i64 %frame
        \\  %low = bitcast.i64 %local
        \\  %gap = sub.i64 %high, %low
        \\  ret %gap
        \\}
        \\
    );
    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(module, .{});
    const Fn = *const fn () callconv(.c) i64;
    const gap: Fn = @ptrCast(@alignCast(jit.lookup("gap") orelse return error.TestUnexpectedResult));
    const distance = gap();
    try std.testing.expect(distance > 0 and distance <= 64);
}
