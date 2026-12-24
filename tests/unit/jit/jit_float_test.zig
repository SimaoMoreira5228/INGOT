const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const types = @import("../../../src/ir/types.zig");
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

fn FloatType(comptime bits: comptime_int) type {
    return switch (bits) {
        32 => f32,
        64 => f64,
        else => @compileError("unsupported test float width"),
    };
}

fn FloatBits(comptime bits: comptime_int) type {
    return switch (bits) {
        32 => u32,
        64 => u64,
        else => @compileError("unsupported test float width"),
    };
}

fn lookupFunction(comptime Fn: type, jit: *Jit, name: []const u8) !Fn {
    const raw = jit.lookup(name) orelse return error.TestUnexpectedResult;
    return @ptrCast(@alignCast(raw));
}

fn createBinaryFunction(
    mod: *ir.Module,
    name: []const u8,
    param_ty: *const Type,
    ret_ty: *const Type,
    op: ir.Op,
) !void {
    const params = [_]*const Type{ param_ty, param_ty };
    const func = try mod.createFunction(name, .c, &params, ret_ty);
    var fb = try FunctionBuilder.init(func);
    const a = try fb.paramVar(0, "a");
    const b = try fb.paramVar(1, "b");
    const result = try fb.binary(op, try fb.use(a), try fb.use(b), .{});
    _ = try fb.ret(result);
}

fn createUnaryFunction(
    mod: *ir.Module,
    name: []const u8,
    param_ty: *const Type,
    ret_ty: *const Type,
    op: ir.Op,
) !void {
    const params = [_]*const Type{param_ty};
    const func = try mod.createFunction(name, .c, &params, ret_ty);
    var fb = try FunctionBuilder.init(func);
    const x = try fb.paramVar(0, "x");
    const result = try fb.unary(op, try fb.use(x), .{});
    _ = try fb.ret(result);
}

fn createConvertFunction(
    mod: *ir.Module,
    name: []const u8,
    from_ty: *const Type,
    to_ty: *const Type,
    op: ir.Op,
) !void {
    const params = [_]*const Type{from_ty};
    const func = try mod.createFunction(name, .c, &params, to_ty);
    var fb = try FunctionBuilder.init(func);
    const x = try fb.paramVar(0, "x");
    const result = try fb.convert(op, try fb.use(x), to_ty);
    _ = try fb.ret(result);
}

fn createFloatCompareFunction(
    mod: *ir.Module,
    name: []const u8,
    param_ty: *const Type,
    pred: ir.CmpPred,
) !void {
    const i64_ty = try mod.ctx.typeInt(64);
    const params = [_]*const Type{ param_ty, param_ty };
    const func = try mod.createFunction(name, .c, &params, i64_ty);
    var fb = try FunctionBuilder.init(func);
    const a = try fb.paramVar(0, "a");
    const b = try fb.paramVar(1, "b");
    const cond = try fb.fcmp(pred, try fb.use(a), try fb.use(b));
    const result = try fb.convert(.zext, cond, i64_ty);
    _ = try fb.ret(result);
}

test "jit float arithmetic and sign operations" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("float_ops");

    inline for (.{ 32, 64 }) |bits| {
        const F = FloatType(bits);
        const ty = try ctx.typeFloat(bits);
        const bin_ops = [_]struct { op: ir.Op, label: []const u8 }{
            .{ .op = .fadd, .label = "fadd" },
            .{ .op = .fsub, .label = "fsub" },
            .{ .op = .fmul, .label = "fmul" },
            .{ .op = .fdiv, .label = "fdiv" },
        };
        for (bin_ops) |item| {
            var name_buf: [32]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buf, "{s}_{d}", .{ item.label, bits });
            try createBinaryFunction(mod, name, ty, ty, item.op);
        }
        const unary_ops = [_]struct { op: ir.Op, label: []const u8 }{
            .{ .op = .fneg, .label = "fneg" },
            .{ .op = .fabs, .label = "fabs" },
        };
        for (unary_ops) |item| {
            var name_buf: [32]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buf, "{s}_{d}", .{ item.label, bits });
            try createUnaryFunction(mod, name, ty, ty, item.op);
        }
        _ = F;
    }

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    inline for (.{ 32, 64 }) |bits| {
        const F = FloatType(bits);
        const Bits = FloatBits(bits);
        const values = [_]F{
            @as(F, 0.0),
            @as(F, -0.0),
            @as(F, 1.0),
            @as(F, -2.5),
            @as(F, 7.25),
            @as(F, -0.125),
            std.math.inf(F),
            -std.math.inf(F),
        };

        const bin_ops = [_]struct { op: ir.Op, label: []const u8 }{
            .{ .op = .fadd, .label = "fadd" },
            .{ .op = .fsub, .label = "fsub" },
            .{ .op = .fmul, .label = "fmul" },
            .{ .op = .fdiv, .label = "fdiv" },
        };
        for (bin_ops) |item| {
            var name_buf: [32]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buf, "{s}_{d}", .{ item.label, bits });
            const Fn = *const fn (F, F) callconv(.c) F;
            const func = try lookupFunction(Fn, &jit, name);
            for (values) |a| {
                for (values) |b| {
                    if (item.op == .fdiv and b == 0.0 and a == 0.0) continue;
                    const expected: F = switch (item.op) {
                        .fadd => a + b,
                        .fsub => a - b,
                        .fmul => a * b,
                        .fdiv => a / b,
                        else => unreachable,
                    };
                    const got = func(a, b);
                    if (std.math.isNan(expected)) {
                        try std.testing.expect(std.math.isNan(got));
                    } else {
                        try std.testing.expectEqual(@as(Bits, @bitCast(expected)), @as(Bits, @bitCast(got)));
                    }
                }
            }
        }

        const sign_mask: Bits = @as(Bits, 1) << (bits - 1);
        const nan_bits: Bits = if (bits == 32) 0x7FC01234 else 0x7FF8000000001234;
        const unary_values = [_]F{
            @as(F, 0.0),
            -@as(F, 0.0),
            @as(F, 1.5),
            @as(F, -2.25),
            std.math.inf(F),
            -std.math.inf(F),
            @as(F, @bitCast(nan_bits)),
            @as(F, @bitCast(nan_bits | sign_mask)),
        };
        const unary_ops = [_]struct { op: ir.Op, label: []const u8 }{
            .{ .op = .fneg, .label = "fneg" },
            .{ .op = .fabs, .label = "fabs" },
        };
        for (unary_ops) |item| {
            var name_buf: [32]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buf, "{s}_{d}", .{ item.label, bits });
            const Fn = *const fn (F) callconv(.c) F;
            const func = try lookupFunction(Fn, &jit, name);
            for (unary_values) |value| {
                const input_bits: Bits = @bitCast(value);
                const expected_bits: Bits = if (item.op == .fneg) input_bits ^ sign_mask else input_bits & ~sign_mask;
                const got = func(value);
                try std.testing.expectEqual(expected_bits, @as(Bits, @bitCast(got)));
            }
        }
    }
}

test "jit float comparisons with NaN behavior" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("float_cmp");

    const preds = [_]ir.CmpPred{ .oeq, .one, .olt, .ole, .ogt, .oge, .ord, .uno, .eq, .ne };
    inline for (.{ 32, 64 }) |bits| {
        const ty = try ctx.typeFloat(bits);
        for (preds) |pred| {
            var name_buf: [48]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buf, "fcmp_{s}_{d}", .{ @tagName(pred), bits });
            try createFloatCompareFunction(mod, name, ty, pred);
        }
    }

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    inline for (.{ 32, 64 }) |bits| {
        const F = FloatType(bits);
        const values = [_]F{
            @as(F, 0.0),
            -@as(F, 0.0),
            @as(F, 1.0),
            @as(F, 2.0),
            @as(F, -1.0),
            std.math.inf(F),
            -std.math.inf(F),
            std.math.nan(F),
            -std.math.nan(F),
        };
        for (preds) |pred| {
            var name_buf: [48]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buf, "fcmp_{s}_{d}", .{ @tagName(pred), bits });
            const Fn = *const fn (F, F) callconv(.c) i64;
            const func = try lookupFunction(Fn, &jit, name);
            for (values) |a| {
                for (values) |b| {
                    const ordered = !std.math.isNan(a) and !std.math.isNan(b);
                    const expected = switch (pred) {
                        .oeq, .eq => a == b,
                        .one => ordered and a != b,
                        .ne => a != b,
                        .olt => ordered and a < b,
                        .ole => ordered and a <= b,
                        .ogt => ordered and a > b,
                        .oge => ordered and a >= b,
                        .ord => ordered,
                        .uno => !ordered,
                        else => unreachable,
                    };
                    const got = func(a, b);
                    try std.testing.expectEqual(@as(i64, @intFromBool(expected)), got);
                }
            }
        }
    }
}

test "jit float width conversions and bitcasts" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("float_conv");

    {
        const f32_ty = try ctx.typeFloat(32);
        const f64_ty = try ctx.typeFloat(64);
        try createConvertFunction(mod, "fpext_f64", f32_ty, f64_ty, .fpext);
        try createConvertFunction(mod, "fptrunc_f32", f64_ty, f32_ty, .fptrunc);

        const i32_ty = try ctx.typeInt(32);
        const i64_ty = try ctx.typeInt(64);
        try createConvertFunction(mod, "f32_to_i32_bits", f32_ty, i32_ty, .bitcast);
        try createConvertFunction(mod, "i32_to_f32_bits", i32_ty, f32_ty, .bitcast);
        try createConvertFunction(mod, "f64_to_i64_bits", f64_ty, i64_ty, .bitcast);
        try createConvertFunction(mod, "i64_to_f64_bits", i64_ty, f64_ty, .bitcast);
    }

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    {
        const fpext = try lookupFunction(*const fn (f32) callconv(.c) f64, &jit, "fpext_f64");
        const f32_values = [_]f32{ 0.0, -0.0, 1.5, -2.25, 3.1415927, std.math.inf(f32), -std.math.inf(f32), std.math.nan(f32) };
        for (f32_values) |v| {
            const got = fpext(v);
            const expected: f64 = v;
            if (std.math.isNan(expected)) {
                try std.testing.expect(std.math.isNan(got));
            } else {
                try std.testing.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @bitCast(got)));
            }
        }

        const fptrunc = try lookupFunction(*const fn (f64) callconv(.c) f32, &jit, "fptrunc_f32");
        const f64_values = [_]f64{ 0.0, -0.0, 1.5, -2.25, 3.141592653589793, 1e40, -1e40, std.math.inf(f64), -std.math.inf(f64), std.math.nan(f64) };
        for (f64_values) |v| {
            const got = fptrunc(v);
            const expected: f32 = @floatCast(v);
            if (std.math.isNan(expected)) {
                try std.testing.expect(std.math.isNan(got));
            } else {
                try std.testing.expectEqual(@as(u32, @bitCast(expected)), @as(u32, @bitCast(got)));
            }
        }
    }

    {
        const to_i32 = try lookupFunction(*const fn (f32) callconv(.c) i32, &jit, "f32_to_i32_bits");
        const from_i32 = try lookupFunction(*const fn (i32) callconv(.c) f32, &jit, "i32_to_f32_bits");
        const f32_bits = [_]u32{ 0x00000000, 0x80000000, 0x3FC00000, 0x7F800000, 0x7FC01234, 0xFFFFFFFF };
        for (f32_bits) |bits| {
            const as_float: f32 = @bitCast(bits);
            const got_i32 = to_i32(as_float);
            try std.testing.expectEqual(bits, @as(u32, @bitCast(got_i32)));
            const got_float = from_i32(@bitCast(bits));
            try std.testing.expectEqual(bits, @as(u32, @bitCast(got_float)));
        }

        const to_i64 = try lookupFunction(*const fn (f64) callconv(.c) i64, &jit, "f64_to_i64_bits");
        const from_i64 = try lookupFunction(*const fn (i64) callconv(.c) f64, &jit, "i64_to_f64_bits");
        const f64_bits = [_]u64{ 0x0000000000000000, 0x8000000000000000, 0x3FF8000000000000, 0x7FF0000000000000, 0x7FF8000000001234, 0xFFFFFFFFFFFFFFFF };
        for (f64_bits) |bits| {
            const as_float: f64 = @bitCast(bits);
            const got_i64 = to_i64(as_float);
            try std.testing.expectEqual(bits, @as(u64, @bitCast(got_i64)));
            const got_float = from_i64(@bitCast(bits));
            try std.testing.expectEqual(bits, @as(u64, @bitCast(got_float)));
        }
    }
}

test "jit int to float conversions" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("int_to_float");

    inline for (.{ 8, 16, 32, 64 }) |int_bits| {
        const int_ty = try ctx.typeInt(int_bits);
        inline for (.{ 32, 64 }) |float_bits| {
            const float_ty = try ctx.typeFloat(float_bits);
            var name_buf: [48]u8 = undefined;
            var name = try std.fmt.bufPrint(&name_buf, "sitofp_s{d}_f{d}", .{ int_bits, float_bits });
            try createConvertFunction(mod, name, int_ty, float_ty, .sitofp);
            name = try std.fmt.bufPrint(&name_buf, "uitofp_u{d}_f{d}", .{ int_bits, float_bits });
            try createConvertFunction(mod, name, int_ty, float_ty, .uitofp);
        }
    }

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const raw_values = [_]u64{
        0,
        1,
        2,
        0x7F,
        0x80,
        0xFF,
        0xFFFF,
        0x7FFFFFFF,
        0x80000000,
        0xFFFFFFFF,
        0x0123456789ABCDEF,
        0x7FFFFFFFFFFFFFFF,
        0x8000000000000000,
        0x8000000000000001,
        0xFFFFFFFFFFFFF800,
        0xFFFFFFFFFFFFFC00,
        0xFFFFFFFFFFFFFFFF,
    };

    inline for (.{ 8, 16, 32, 64 }) |int_bits| {
        const S = IntType(int_bits, true);
        const U = IntType(int_bits, false);
        inline for (.{ 32, 64 }) |float_bits| {
            const F = FloatType(float_bits);
            const Bits = FloatBits(float_bits);
            const Fn = *const fn (S) callconv(.c) F;

            var name_buf: [48]u8 = undefined;
            var name = try std.fmt.bufPrint(&name_buf, "sitofp_s{d}_f{d}", .{ int_bits, float_bits });
            const sitofp = try lookupFunction(Fn, &jit, name);
            for (raw_values) |raw| {
                const u_bits: U = @truncate(raw);
                const s_val: S = @bitCast(u_bits);
                const got = sitofp(s_val);
                const expected: F = @floatFromInt(s_val);
                try std.testing.expectEqual(@as(Bits, @bitCast(expected)), @as(Bits, @bitCast(got)));
            }

            name = try std.fmt.bufPrint(&name_buf, "uitofp_u{d}_f{d}", .{ int_bits, float_bits });
            const uitofp = try lookupFunction(Fn, &jit, name);
            for (raw_values) |raw| {
                const u_bits: U = @truncate(raw);
                const s_arg: S = @bitCast(u_bits);
                const got = uitofp(s_arg);
                const expected: F = @floatFromInt(u_bits);
                try std.testing.expectEqual(@as(Bits, @bitCast(expected)), @as(Bits, @bitCast(got)));
            }
        }
    }
}

test "jit float to int conversions" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("float_to_int");

    inline for (.{ 32, 64 }) |float_bits| {
        const float_ty = try ctx.typeFloat(float_bits);
        inline for (.{ 8, 16, 32, 64 }) |int_bits| {
            const int_ty = try ctx.typeInt(int_bits);
            var name_buf: [48]u8 = undefined;
            var name = try std.fmt.bufPrint(&name_buf, "fptosi_{d}_to_{d}", .{ float_bits, int_bits });
            try createConvertFunction(mod, name, float_ty, int_ty, .fptosi);
            name = try std.fmt.bufPrint(&name_buf, "fptoui_{d}_to_{d}", .{ float_bits, int_bits });
            try createConvertFunction(mod, name, float_ty, int_ty, .fptoui);
        }
    }

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const signed_small = [_]f64{ 0.0, 1.0, -1.0, 12.9, -12.9, 42.0, -100.0, 100.0, 127.0, -128.0 };
    const unsigned_small = [_]f64{ 0.0, 1.0, 12.9, 42.0, 100.0, 127.0 };

    inline for (.{ 32, 64 }) |float_bits| {
        const F = FloatType(float_bits);
        inline for (.{ 8, 16, 32, 64 }) |int_bits| {
            const S = IntType(int_bits, true);
            const U = IntType(int_bits, false);
            const Fn = *const fn (F) callconv(.c) S;

            var name_buf: [48]u8 = undefined;
            var name = try std.fmt.bufPrint(&name_buf, "fptosi_{d}_to_{d}", .{ float_bits, int_bits });
            const fptosi = try lookupFunction(Fn, &jit, name);
            for (signed_small) |base_value| {
                const x: F = @floatCast(base_value);
                const got = fptosi(x);
                const expected_s: S = @intFromFloat(x);
                try std.testing.expectEqual(@as(U, @bitCast(expected_s)), @as(U, @bitCast(got)));
            }
            if (int_bits == 64) {
                const extra_signed = [_]F{
                    @as(F, 1e15),
                    @as(F, -1e15),
                    @as(F, 1e18),
                    @as(F, -1e18),
                    @as(F, -9223372036854775808.0),
                };
                for (extra_signed) |x| {
                    const got = fptosi(x);
                    const expected_s: S = @intFromFloat(x);
                    try std.testing.expectEqual(@as(U, @bitCast(expected_s)), @as(U, @bitCast(got)));
                }
            }

            name = try std.fmt.bufPrint(&name_buf, "fptoui_{d}_to_{d}", .{ float_bits, int_bits });
            const fptoui = try lookupFunction(Fn, &jit, name);
            for (unsigned_small) |base_value| {
                const x: F = @floatCast(base_value);
                const got = fptoui(x);
                const expected_u: U = @intFromFloat(x);
                try std.testing.expectEqual(expected_u, @as(U, @bitCast(got)));
            }
            if (int_bits == 64) {
                const extra_unsigned = [_]F{
                    @as(F, 9223372036854775808.0),
                    @as(F, 1e18),
                    @as(F, 1.5e19),
                    @as(F, 18446742974197923840.0),
                };
                for (extra_unsigned) |x| {
                    const got = fptoui(x);
                    const expected_u: U = @intFromFloat(x);
                    try std.testing.expectEqual(expected_u, @as(U, @bitCast(got)));
                }
            }
        }
    }
}

test "jit mixed parameter registers" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("abi_mod");
    const i64_ty = try ctx.typeInt(64);
    const f64_ty = try ctx.typeFloat(64);

    {
        const params = [_]*const Type{ i64_ty, i64_ty, i64_ty, i64_ty, i64_ty, i64_ty };
        const func = try mod.createFunction("sum6", .c, &params, i64_ty);
        var fb = try FunctionBuilder.init(func);
        var acc: *Value = try fb.constInt(i64_ty, 0);
        for (0..6) |i| {
            const param = try fb.paramVar(@intCast(i), null);
            acc = try fb.binary(.add, acc, try fb.use(param), .{});
        }
        _ = try fb.ret(acc);
    }
    {
        const params = [_]*const Type{
            i64_ty, i64_ty, f64_ty, f64_ty, i64_ty, f64_ty, f64_ty, i64_ty, f64_ty, f64_ty, i64_ty, f64_ty, i64_ty, f64_ty,
        };
        const func = try mod.createFunction("mixed", .c, &params, f64_ty);
        var fb = try FunctionBuilder.init(func);
        const zero_f = try fb.constFloat(f64_ty, @bitCast(@as(f64, 0.0)));
        var acc: *Value = zero_f;
        inline for (0..params.len) |i| {
            const param = try fb.paramVar(@intCast(i), null);
            const value = try fb.use(param);
            const as_float = if (params[i] == i64_ty) try fb.convert(.sitofp, value, f64_ty) else value;
            acc = try fb.binary(.fadd, acc, as_float, .{});
        }
        _ = try fb.ret(acc);
    }

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const Sum6 = *const fn (i64, i64, i64, i64, i64, i64) callconv(.c) i64;
    const sum6 = try lookupFunction(Sum6, &jit, "sum6");
    try std.testing.expectEqual(@as(i64, 21), sum6(1, 2, 3, 4, 5, 6));

    const Mixed = *const fn (i64, i64, f64, f64, i64, f64, f64, i64, f64, f64, i64, f64, i64, f64) callconv(.c) f64;
    const mixed = try lookupFunction(Mixed, &jit, "mixed");
    const result = mixed(1, 2, 0.5, 0.5, 3, 1.0, 1.0, 4, 2.0, 2.0, 5, 3.0, 6, 4.0);
    try std.testing.expectEqual(@as(f64, 35.0), result);
}

test "jit internal calls with float arguments and returns" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("float_calls");
    const i64_ty = try ctx.typeInt(64);
    const f32_ty = try ctx.typeFloat(32);
    const f64_ty = try ctx.typeFloat(64);

    const add64 = try mod.createFunction("add64", .c, &.{ f64_ty, f64_ty }, f64_ty);
    {
        var fb = try FunctionBuilder.init(add64);
        const a = try fb.paramVar(0, "a");
        const b = try fb.paramVar(1, "b");
        _ = try fb.ret(try fb.binary(.fadd, try fb.use(a), try fb.use(b), .{}));
    }
    const add32 = try mod.createFunction("add32", .c, &.{ f32_ty, f32_ty }, f32_ty);
    {
        var fb = try FunctionBuilder.init(add32);
        const a = try fb.paramVar(0, "a");
        const b = try fb.paramVar(1, "b");
        _ = try fb.ret(try fb.binary(.fadd, try fb.use(a), try fb.use(b), .{}));
    }
    {
        const params = [_]*const Type{ i64_ty, f64_ty };
        const func = try mod.createFunction("int_plus_float", .c, &params, f64_ty);
        var fb = try FunctionBuilder.init(func);
        const i = try fb.paramVar(0, "i");
        const f = try fb.paramVar(1, "f");
        const as_float = try fb.convert(.sitofp, try fb.use(i), f64_ty);
        const sum = try fb.call(.{ .function = add64 }, &.{ as_float, try fb.use(f) }, f64_ty, .c);
        _ = try fb.ret(sum);
    }
    {
        const func = try mod.createFunction("sum32", .c, &.{ f32_ty, f32_ty }, f32_ty);
        var fb = try FunctionBuilder.init(func);
        const a = try fb.paramVar(0, "a");
        const b = try fb.paramVar(1, "b");
        const sum = try fb.call(.{ .function = add32 }, &.{ try fb.use(a), try fb.use(b) }, f32_ty, .c);
        _ = try fb.ret(sum);
    }
    {
        const params = [_]*const Type{ i64_ty, f64_ty, f64_ty };
        const func = try mod.createFunction("choose_f64", .c, &params, f64_ty);
        var fb = try FunctionBuilder.init(func);
        const cond_i = try fb.paramVar(0, "cond");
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

    const MixedFn = *const fn (i64, f64) callconv(.c) f64;
    const int_plus_float = try lookupFunction(MixedFn, &jit, "int_plus_float");
    try std.testing.expectEqual(@as(f64, 9.5), int_plus_float(7, 2.5));

    const Sum32Fn = *const fn (f32, f32) callconv(.c) f32;
    const sum32 = try lookupFunction(Sum32Fn, &jit, "sum32");
    try std.testing.expectEqual(@as(f32, 3.75), sum32(1.25, 2.5));

    const ChooseFn = *const fn (i64, f64, f64) callconv(.c) f64;
    const choose_f64 = try lookupFunction(ChooseFn, &jit, "choose_f64");
    try std.testing.expectEqual(@as(f64, 1.5), choose_f64(1, 1.5, 2.5));
    try std.testing.expectEqual(@as(f64, 2.5), choose_f64(0, 1.5, 2.5));
}
