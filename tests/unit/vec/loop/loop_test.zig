const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");
const support = @import("loop_test_support.zig");
const vec_unit = @import("vec_unit");

const alloc = std.testing.allocator;
const parseValid = support.parseValid;
const optimizeChecked = support.optimizeChecked;
const optimizeCheckedWithUnit = support.optimizeCheckedWithUnit;
const replaceAll = support.replaceAll;
const countVectorOp = support.countVectorOp;
const countVectorValues = support.countVectorValues;
const countPointerIcmp = support.countPointerIcmp;
const evalArgs = support.evalArgs;
const expectSameResult = support.expectSameResult;

const ElemKind = enum {
    i32,
    f32,
    f64,
};

const ElemCase = struct {
    kind: ElemKind,
    ty: []const u8,
    shift: []const u8,
    align_text: []const u8,
    op_text: []const u8,
    sum_op: []const u8,
    zero_text: []const u8,
    op: ir.Op,
    lanes: u32,
};

const elem_cases = [_]ElemCase{
    .{ .kind = .i32, .ty = "i32", .shift = "2", .align_text = "4", .op_text = "add", .sum_op = "add", .zero_text = "0", .op = .add, .lanes = 4 },
    .{ .kind = .i32, .ty = "i32", .shift = "2", .align_text = "4", .op_text = "mul", .sum_op = "add", .zero_text = "0", .op = .mul, .lanes = 4 },
    .{ .kind = .f32, .ty = "f32", .shift = "2", .align_text = "4", .op_text = "fadd", .sum_op = "fadd", .zero_text = "0.0", .op = .fadd, .lanes = 4 },
    .{ .kind = .f32, .ty = "f32", .shift = "2", .align_text = "4", .op_text = "fmul", .sum_op = "fadd", .zero_text = "0.0", .op = .fmul, .lanes = 4 },
    .{ .kind = .f64, .ty = "f64", .shift = "3", .align_text = "8", .op_text = "fadd", .sum_op = "fadd", .zero_text = "0.0", .op = .fadd, .lanes = 2 },
    .{ .kind = .f64, .ty = "f64", .shift = "3", .align_text = "8", .op_text = "fmul", .sum_op = "fadd", .zero_text = "0.0", .op = .fmul, .lanes = 2 },
};

fn inputBytes(allocator: std.mem.Allocator, kind: ElemKind, len: usize) ![]u8 {
    const i32_values = [_]i32{ 3, -5, 7, 11, -13, 17, 19, 23 };
    const f32_values = [_]f32{ 1.5, -2.25, 3.0, 0.5, -4.0, 2.5, 0.25, 6.0 };
    const f64_values = [_]f64{ 1.5, -2.25, 3.0, 0.5, -4.0, 2.5, 0.25, 6.0 };
    return switch (kind) {
        .i32 => support.i32Bytes(allocator, i32_values[0..len]),
        .f32 => support.f32Bytes(allocator, f32_values[0..len]),
        .f64 => support.f64Bytes(allocator, f64_values[0..len]),
    };
}

fn buildElementSource(allocator: std.mem.Allocator, case: ElemCase, in_bytes: []const u8) ![]u8 {
    const body = try replaceAll(allocator, support.elementwise_template, &.{
        .{ .needle = "@TY@", .text = case.ty },
        .{ .needle = "@SHIFT@", .text = case.shift },
        .{ .needle = "@ALIGN@", .text = case.align_text },
        .{ .needle = "@OP@", .text = case.op_text },
        .{ .needle = "@SUMOP@", .text = case.sum_op },
        .{ .needle = "@ZERO@", .text = case.zero_text },
    });
    defer allocator.free(body);
    const out_bytes = try allocator.alloc(u8, in_bytes.len);
    defer allocator.free(out_bytes);
    @memset(out_bytes, 0);
    const ty_name = try std.fmt.allocPrint(allocator, "v8x{s}", .{case.ty});
    defer allocator.free(ty_name);
    return support.buildSource(allocator, ty_name, in_bytes, ty_name, out_bytes, body);
}

fn findVectorValue(func: *ir.Function, op: ir.Op) ?*ir.Value {
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op != op or !value.ty.isVector()) continue;
            return value;
        }
    }
    return null;
}

fn elemArg(ctx: *ir.Context, kind: ElemKind, i32_value: i32, f32_value: f32, f64_value: f64) !interp.Result {
    const ty = switch (kind) {
        .i32 => try ctx.typeInt(32),
        .f32 => try ctx.typeFloat(32),
        .f64 => try ctx.typeFloat(64),
    };
    return switch (kind) {
        .i32 => support.intArg(ty, i32_value),
        .f32 => support.float32Arg(ty, f32_value),
        .f64 => support.float64Arg(ty, f64_value),
    };
}

fn expectElementPair(
    orig_ctx: *ir.Context,
    orig: *ir.Module,
    opt_ctx: *ir.Context,
    opt: *ir.Module,
    kind: ElemKind,
    n: i64,
    k32: i32,
    kf32: f32,
    kf64: f64,
) !void {
    const orig_args = [_]interp.Result{
        support.intArg(try orig_ctx.typeInt(64), n),
        try elemArg(orig_ctx, kind, k32, kf32, kf64),
    };
    const opt_args = [_]interp.Result{
        support.intArg(try opt_ctx.typeInt(64), n),
        try elemArg(opt_ctx, kind, k32, kf32, kf64),
    };
    const before = try evalArgs(orig, "wrapper", &orig_args);
    defer before.deinit(alloc);
    const after = try evalArgs(opt, "wrapper", &opt_args);
    defer after.deinit(alloc);
    try expectSameResult(before, after);
}

fn expectIntReductionPair(
    orig_ctx: *ir.Context,
    orig: *ir.Module,
    opt_ctx: *ir.Context,
    opt: *ir.Module,
    bits: u16,
    n: i64,
    init: i128,
) !void {
    const orig_args = [_]interp.Result{
        support.intArg(try orig_ctx.typeInt(64), n),
        support.intArg(try orig_ctx.typeInt(bits), init),
    };
    const opt_args = [_]interp.Result{
        support.intArg(try opt_ctx.typeInt(64), n),
        support.intArg(try opt_ctx.typeInt(bits), init),
    };
    const before = try evalArgs(orig, "kernel", &orig_args);
    defer before.deinit(alloc);
    const after = try evalArgs(opt, "kernel", &opt_args);
    defer after.deinit(alloc);
    try expectSameResult(before, after);
}

fn expectFloatReductionPair(
    orig_ctx: *ir.Context,
    orig: *ir.Module,
    opt_ctx: *ir.Context,
    opt: *ir.Module,
    kind: ElemKind,
    n: i64,
    init: f64,
) !void {
    const orig_args = [_]interp.Result{
        support.intArg(try orig_ctx.typeInt(64), n),
        try elemArg(orig_ctx, kind, 0, @floatCast(init), init),
    };
    const opt_args = [_]interp.Result{
        support.intArg(try opt_ctx.typeInt(64), n),
        try elemArg(opt_ctx, kind, 0, @floatCast(init), init),
    };
    const before = try evalArgs(orig, "kernel", &orig_args);
    defer before.deinit(alloc);
    const after = try evalArgs(opt, "kernel", &opt_args);
    defer after.deinit(alloc);
    try expectSameResult(before, after);
}

fn expectAliasPair(
    orig_ctx: *ir.Context,
    orig: *ir.Module,
    opt_ctx: *ir.Context,
    opt: *ir.Module,
    n: i64,
    mode: i32,
) !void {
    const orig_args = [_]interp.Result{
        support.intArg(try orig_ctx.typeInt(64), n),
        support.intArg(try orig_ctx.typeInt(32), mode),
    };
    const opt_args = [_]interp.Result{
        support.intArg(try opt_ctx.typeInt(64), n),
        support.intArg(try opt_ctx.typeInt(32), mode),
    };
    const before = try evalArgs(orig, "wrapper", &orig_args);
    defer before.deinit(alloc);
    const after = try evalArgs(opt, "wrapper", &opt_args);
    defer after.deinit(alloc);
    try expectSameResult(before, after);
}

test "loop vectorizes elementwise i32 and float arrays with remainder" {
    for (elem_cases) |case| {
        const in_bytes = try inputBytes(alloc, case.kind, 8);
        defer alloc.free(in_bytes);
        const source = try buildElementSource(alloc, case, in_bytes);
        defer alloc.free(source);

        var orig_ctx = try ir.Context.init(alloc);
        defer orig_ctx.deinit();
        var opt_ctx = try ir.Context.init(alloc);
        defer opt_ctx.deinit();

        const orig = try parseValid(&orig_ctx, source);
        const opt = try parseValid(&opt_ctx, source);
        try optimizeChecked(opt, 3);

        const kernel = opt.findFunction("kernel").?;
        try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .load));
        try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .store));
        try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, case.op));
        const vec_load = findVectorValue(kernel, .load) orelse return error.MissingVectorLoad;
        try std.testing.expectEqual(@as(u32, 128), vec_load.ty.totalBits());
        try std.testing.expectEqual(case.lanes, vec_load.ty.lanes);

        const ns = [_]i64{ 0, 1, 2, 3, 4, 5, 7, 8 };
        for (ns) |n| {
            try expectElementPair(&orig_ctx, orig, &opt_ctx, opt, case.kind, n, 3, 1.25, -1.5);
        }
    }
}

const IntRedCase = struct {
    ty: []const u8,
    shift: []const u8,
    align_text: []const u8,
    op_text: []const u8,
    op: ir.Op,
    bits: u16,
};

const int_red_cases = [_]IntRedCase{
    .{ .ty = "i32", .shift = "2", .align_text = "4", .op_text = "add", .op = .add, .bits = 32 },
    .{ .ty = "i32", .shift = "2", .align_text = "4", .op_text = "mul", .op = .mul, .bits = 32 },
    .{ .ty = "i32", .shift = "2", .align_text = "4", .op_text = "and", .op = .and_, .bits = 32 },
    .{ .ty = "i32", .shift = "2", .align_text = "4", .op_text = "or", .op = .or_, .bits = 32 },
    .{ .ty = "i32", .shift = "2", .align_text = "4", .op_text = "xor", .op = .xor, .bits = 32 },
    .{ .ty = "i64", .shift = "3", .align_text = "8", .op_text = "add", .op = .add, .bits = 64 },
    .{ .ty = "i64", .shift = "3", .align_text = "8", .op_text = "mul", .op = .mul, .bits = 64 },
};

test "loop vectorizes integer reductions with init and remainder" {
    for (int_red_cases) |case| {
        const bytes = if (case.bits == 32)
            try support.i32Bytes(alloc, &.{ 3, -5, 7, 11, -13, 17, 19, 23 })
        else
            try support.i64Bytes(alloc, &.{ 3, -5, 7, 11, -13, 17, 19, 23 });
        defer alloc.free(bytes);
        const zeroes = try alloc.alloc(u8, bytes.len);
        defer alloc.free(zeroes);
        @memset(zeroes, 0);

        const body = try replaceAll(alloc, support.int_reduction_template, &.{
            .{ .needle = "@TY@", .text = case.ty },
            .{ .needle = "@SHIFT@", .text = case.shift },
            .{ .needle = "@ALIGN@", .text = case.align_text },
            .{ .needle = "@OP@", .text = case.op_text },
        });
        defer alloc.free(body);
        const ty_name = try std.fmt.allocPrint(alloc, "v8x{s}", .{case.ty});
        defer alloc.free(ty_name);
        const source = try support.buildSource(alloc, ty_name, bytes, ty_name, zeroes, body);
        defer alloc.free(source);

        var orig_ctx = try ir.Context.init(alloc);
        defer orig_ctx.deinit();
        var opt_ctx = try ir.Context.init(alloc);
        defer opt_ctx.deinit();

        const orig = try parseValid(&orig_ctx, source);
        const opt = try parseValid(&opt_ctx, source);
        try optimizeChecked(opt, 3);

        const kernel = opt.findFunction("kernel").?;
        try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .load));
        try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, case.op));
        try std.testing.expect(countVectorValues(kernel) > 0);

        const init_values = [_]i128{ 0, 5, -7 };
        const ns = [_]i64{ 0, 1, 2, 3, 4, 5, 7, 8 };
        for (ns) |n| {
            for (init_values) |init| {
                try expectIntReductionPair(&orig_ctx, orig, &opt_ctx, opt, case.bits, n, init);
            }
        }
    }
}

const FloatRedCase = struct {
    kind: ElemKind,
    ty: []const u8,
    shift: []const u8,
    align_text: []const u8,
    op_text: []const u8,
    flags: []const u8,
    op: ir.Op,
    expect_vector: bool,
};

const float_red_cases = [_]FloatRedCase{
    .{ .kind = .f64, .ty = "f64", .shift = "3", .align_text = "8", .op_text = "fadd", .flags = ", reassoc", .op = .fadd, .expect_vector = true },
    .{ .kind = .f64, .ty = "f64", .shift = "3", .align_text = "8", .op_text = "fadd", .flags = "", .op = .fadd, .expect_vector = false },
    .{ .kind = .f32, .ty = "f32", .shift = "2", .align_text = "4", .op_text = "fmul", .flags = ", reassoc", .op = .fmul, .expect_vector = true },
};

test "loop vectorizes float reductions only with reassoc" {
    for (float_red_cases) |case| {
        const bytes = if (case.kind == .f64)
            try support.f64Bytes(alloc, &.{ 1.5, -2.25, 3.0, 0.5, -4.0, 2.5, 0.25, 6.0 })
        else
            try support.f32Bytes(alloc, &.{ 2.0, 0.5, 1.5, 4.0, 1.0, 0.25, 2.0, 0.5 });
        defer alloc.free(bytes);
        const zeroes = try alloc.alloc(u8, bytes.len);
        defer alloc.free(zeroes);
        @memset(zeroes, 0);

        const body = try replaceAll(alloc, support.float_reduction_template, &.{
            .{ .needle = "@TY@", .text = case.ty },
            .{ .needle = "@SHIFT@", .text = case.shift },
            .{ .needle = "@ALIGN@", .text = case.align_text },
            .{ .needle = "@OP@", .text = case.op_text },
            .{ .needle = "@FLAGS@", .text = case.flags },
        });
        defer alloc.free(body);
        const ty_name = try std.fmt.allocPrint(alloc, "v8x{s}", .{case.ty});
        defer alloc.free(ty_name);
        const source = try support.buildSource(alloc, ty_name, bytes, ty_name, zeroes, body);
        defer alloc.free(source);

        var orig_ctx = try ir.Context.init(alloc);
        defer orig_ctx.deinit();
        var opt_ctx = try ir.Context.init(alloc);
        defer opt_ctx.deinit();

        const orig = try parseValid(&orig_ctx, source);
        const opt = try parseValid(&opt_ctx, source);
        try optimizeChecked(opt, 3);

        const kernel = opt.findFunction("kernel").?;
        if (case.expect_vector) {
            try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .load));
            try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, case.op));
        } else {
            try std.testing.expectEqual(@as(usize, 0), countVectorValues(kernel));
        }

        const inits = if (case.kind == .f64)
            [_]f64{ 0.25, -1.5 }
        else
            [_]f64{ 1.0, 0.5 };
        const ns = [_]i64{ 0, 1, 2, 3, 4, 5, 7, 8 };
        for (ns) |n| {
            for (inits) |init_value| {
                try expectFloatReductionPair(&orig_ctx, orig, &opt_ctx, opt, case.kind, n, init_value);
            }
        }
    }
}

const alias_body =
    \\func @alias_kernel(%out: ptr, %in: ptr, %n: i64, %k: i32) -> void {
    \\entry:
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%zero)
    \\loop(%i: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, exit
    \\body:
    \\  %off = shl.i64 %i, 2
    \\  %pin = ptradd %in, %off
    \\  %v = load.i32 %pin, align 4
    \\  %res = add.i32 %v, %k
    \\  %pout = ptradd %out, %off
    \\  store.i32 %pout, %res, align 4
    \\  br latch
    \\latch:
    \\  %next = add.i64 %i, %one
    \\  br loop(%next)
    \\exit:
    \\  ret
    \\}
    \\func @wrapper(%n: i64, %mode: i32) -> i32 {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %k = const.i32 3
    \\  %zero_mode = const.i32 0
    \\  %is_zero = icmp.eq.i32 %mode, %zero_mode
    \\  brif %is_zero, disjoint, check_same
    \\disjoint:
    \\  call @alias_kernel(%out, %in, %n, %k)
    \\  br checksum
    \\check_same:
    \\  %one_mode = const.i32 1
    \\  %is_one = icmp.eq.i32 %mode, %one_mode
    \\  brif %is_one, same, shifted
    \\same:
    \\  call @alias_kernel(%out, %out, %n, %k)
    \\  br checksum
    \\shifted:
    \\  %off4 = const.i64 4
    \\  %shifted_in = ptradd %out, %off4
    \\  call @alias_kernel(%out, %shifted_in, %n, %k)
    \\  br checksum
    \\checksum:
    \\  %p0 = ptradd %out, 0
    \\  %p1 = ptradd %out, 4
    \\  %p2 = ptradd %out, 8
    \\  %p3 = ptradd %out, 12
    \\  %p4 = ptradd %out, 16
    \\  %p5 = ptradd %out, 20
    \\  %p6 = ptradd %out, 24
    \\  %p7 = ptradd %out, 28
    \\  %r0 = load.i32 %p0, align 4
    \\  %r1 = load.i32 %p1, align 4
    \\  %r2 = load.i32 %p2, align 4
    \\  %r3 = load.i32 %p3, align 4
    \\  %r4 = load.i32 %p4, align 4
    \\  %r5 = load.i32 %p5, align 4
    \\  %r6 = load.i32 %p6, align 4
    \\  %r7 = load.i32 %p7, align 4
    \\  %s1 = add.i32 %r0, %r1
    \\  %s2 = add.i32 %s1, %r2
    \\  %s3 = add.i32 %s2, %r3
    \\  %s4 = add.i32 %s3, %r4
    \\  %s5 = add.i32 %s4, %r5
    \\  %s6 = add.i32 %s5, %r6
    \\  %s7 = add.i32 %s6, %r7
    \\  ret %s7
    \\}
    \\
;

test "loop runtime alias guard selects scalar path on overlap" {
    const in_bytes = try support.i32Bytes(alloc, &.{ 1, 2, 3, 4, 5, 6, 7, 8 });
    defer alloc.free(in_bytes);
    const out_bytes = try alloc.alloc(u8, 32);
    defer alloc.free(out_bytes);
    @memset(out_bytes, 0);
    const source = try support.buildSource(alloc, "v8xi32", in_bytes, "v8xi32", out_bytes, alias_body);
    defer alloc.free(source);

    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseValid(&orig_ctx, source);
    const opt = try parseValid(&opt_ctx, source);
    try optimizeChecked(opt, 3);

    const kernel = opt.findFunction("alias_kernel").?;
    try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .load));
    try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .store));
    try std.testing.expect(countPointerIcmp(kernel) > 0);

    const ns = [_]i64{ 0, 1, 2, 3, 4, 5, 6, 7 };
    for ([_]i32{ 0, 1, 2 }) |mode| {
        for (ns) |n| {
            try expectAliasPair(&orig_ctx, orig, &opt_ctx, opt, n, mode);
        }
    }
    try expectAliasPair(&orig_ctx, orig, &opt_ctx, opt, 8, 0);
}

const jit_source =
    \\func @jit_add(%out: ptr, %in: ptr, %n: i64, %k: i32) -> void {
    \\entry:
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%zero)
    \\loop(%i: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, exit
    \\body:
    \\  %off = shl.i64 %i, 2
    \\  %pin = ptradd %in, %off
    \\  %v = load.i32 %pin, align 4
    \\  %res = add.i32 %v, %k
    \\  %pout = ptradd %out, %off
    \\  store.i32 %pout, %res, align 4
    \\  br latch
    \\latch:
    \\  %next = add.i64 %i, %one
    \\  br loop(%next)
    \\exit:
    \\  ret
    \\}
    \\func @jit_sum(%in: ptr, %n: i64, %init: i32) -> i32 {
    \\entry:
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%zero, %init)
    \\loop(%i: i64, %acc: i32):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, exit(%acc)
    \\body:
    \\  %off = shl.i64 %i, 2
    \\  %p = ptradd %in, %off
    \\  %v = load.i32 %p, align 4
    \\  %next_acc = add.i32 %acc, %v
    \\  br latch
    \\latch:
    \\  %next_i = add.i64 %i, %one
    \\  br loop(%next_i, %next_acc)
    \\exit(%r: i32):
    \\  ret %r
    \\}
    \\
;

test "x86 loop vectorization jit matches scalar results" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseValid(&ctx, jit_source);

    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = 3 });
    try verifier.verifyModule(alloc, module);

    const add_func = module.findFunction("jit_add").?;
    const sum_func = module.findFunction("jit_sum").?;
    try std.testing.expectEqual(@as(usize, 1), countVectorOp(add_func, .load));
    try std.testing.expectEqual(@as(usize, 1), countVectorOp(add_func, .store));
    try std.testing.expectEqual(@as(usize, 1), countVectorOp(add_func, .add));
    try std.testing.expectEqual(@as(usize, 1), countVectorOp(sum_func, .load));
    try std.testing.expectEqual(@as(usize, 1), countVectorOp(sum_func, .add));

    const AddFn = *const fn ([*]i32, [*]i32, i64, i32) callconv(.c) void;
    const SumFn = *const fn ([*]i32, i64, i32) callconv(.c) i32;
    const add_fn = @as(AddFn, @ptrCast(@alignCast(jit.lookup("jit_add") orelse return error.MissingFunction)));
    const sum_fn = @as(SumFn, @ptrCast(@alignCast(jit.lookup("jit_sum") orelse return error.MissingFunction)));

    const inputs = [_]i32{ 10, -4, 7, 13, 2, -8, 0, 21, 5, 6 };
    for ([_]i64{ 0, 1, 2, 3, 4, 5, 9 }) |n| {
        var input = inputs;
        var output: [10]i32 = @splat(-99);
        add_fn(&output, &input, n, 5);
        for (0..input.len) |index| {
            const expected = if (index < @as(usize, @intCast(n))) input[index] + 5 else -99;
            try std.testing.expectEqual(expected, output[index]);
        }
    }

    var overlap_input = [_]i32{ 1, 2, 3, 4, 5, 6, 7, 8 };
    var expected_overlap = overlap_input;
    add_fn(@ptrCast(&overlap_input[1]), &overlap_input, 7, 5);
    for (0..7) |i| {
        expected_overlap[i + 1] = expected_overlap[i] + 5;
    }
    try std.testing.expectEqualSlices(i32, &expected_overlap, &overlap_input);

    for ([_]i64{ 0, 1, 2, 3, 4, 5, 9 }) |n| {
        var input = inputs;
        var expected: i32 = 11;
        for (0..@as(usize, @intCast(n))) |index| {
            expected = expected +% input[index];
        }
        const got = sum_fn(&input, n, 11);
        try std.testing.expectEqual(expected, got);
    }
}

const multi_reduction_body =
    \\func @kernel(%n: i64, %ia: i32, %ib: i32) -> i32 {
    \\entry:
    \\  %base = global.addr @in
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%zero, %ia, %ib)
    \\loop(%i: i64, %a: i32, %b: i32):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, exit(%a, %b)
    \\body:
    \\  %off = shl.i64 %i, 2
    \\  %p = ptradd %base, %off
    \\  %v = load.i32 %p, align 4
    \\  %na = add.i32 %a, %v
    \\  %nb = xor.i32 %b, %v
    \\  br latch
    \\latch:
    \\  %ni = add.i64 %i, %one
    \\  br loop(%ni, %na, %nb)
    \\exit(%ra: i32, %rb: i32):
    \\  %res = add.i32 %ra, %rb
    \\  ret %res
    \\}
    \\
;

test "loop vectorizes multiple reductions" {
    const in_bytes = try support.i32Bytes(alloc, &.{ 3, -5, 7, 11, -13, 17, 19, 23 });
    defer alloc.free(in_bytes);
    const out_bytes = try alloc.alloc(u8, in_bytes.len);
    defer alloc.free(out_bytes);
    @memset(out_bytes, 0);
    const source = try support.buildSource(alloc, "v8xi32", in_bytes, "v8xi32", out_bytes, multi_reduction_body);
    defer alloc.free(source);

    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseValid(&orig_ctx, source);
    const opt = try parseValid(&opt_ctx, source);
    try optimizeChecked(opt, 3);

    const kernel = opt.findFunction("kernel").?;
    try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .load));
    try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .add));
    try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .xor));

    const ns = [_]i64{ 0, 1, 2, 3, 4, 5, 7, 8 };
    for (ns) |n| {
        const orig_args = [_]interp.Result{
            support.intArg(try orig_ctx.typeInt(64), n),
            support.intArg(try orig_ctx.typeInt(32), 1),
            support.intArg(try orig_ctx.typeInt(32), 0x55),
        };
        const opt_args = [_]interp.Result{
            support.intArg(try opt_ctx.typeInt(64), n),
            support.intArg(try opt_ctx.typeInt(32), 1),
            support.intArg(try opt_ctx.typeInt(32), 0x55),
        };
        const before = try evalArgs(orig, "kernel", &orig_args);
        defer before.deinit(alloc);
        const after = try evalArgs(opt, "kernel", &opt_args);
        defer after.deinit(alloc);
        try expectSameResult(before, after);
    }
}

test "loop vectorization preserves source locations and is idempotent" {
    const in_bytes = try inputBytes(alloc, .i32, 8);
    defer alloc.free(in_bytes);
    const source = try buildElementSource(alloc, elem_cases[0], in_bytes);
    defer alloc.free(source);

    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try support.parseValidWithSource(&orig_ctx, source, "loop_source.ig");
    const opt = try support.parseValidWithSource(&opt_ctx, source, "loop_source.ig");
    const orig_kernel = orig.findFunction("kernel").?;
    const orig_body = orig_kernel.findBlock("body").?;
    var orig_load_loc: ?ir.SourceLoc = null;
    var orig_add_loc: ?ir.SourceLoc = null;
    var orig_store_loc: ?ir.SourceLoc = null;
    var cur = orig_body.first;
    while (cur) |value| : (cur = value.next) {
        switch (value.op) {
            .load => orig_load_loc = value.source_loc,
            .add => orig_add_loc = value.source_loc,
            .store => orig_store_loc = value.source_loc,
            else => {},
        }
    }
    try std.testing.expect(orig_load_loc != null);
    try std.testing.expect(orig_add_loc != null);
    try std.testing.expect(orig_store_loc != null);

    try optimizeChecked(opt, 3);
    const kernel = opt.findFunction("kernel").?;
    var vector_load_loc: ?ir.SourceLoc = null;
    var vector_add_loc: ?ir.SourceLoc = null;
    var vector_store_loc: ?ir.SourceLoc = null;
    for (kernel.blocks.items) |block| {
        var inst = block.first;
        while (inst) |value| : (inst = value.next) {
            const is_vector = if (value.op == .store and value.operands.len == 2)
                value.operands[1].ty.isVector()
            else
                value.ty.isVector();
            if (!is_vector) continue;
            switch (value.op) {
                .load => vector_load_loc = value.source_loc,
                .add => vector_add_loc = value.source_loc,
                .store => vector_store_loc = value.source_loc,
                else => {},
            }
        }
    }
    const load_loc = vector_load_loc orelse return error.MissingVectorLoad;
    const add_loc = vector_add_loc orelse return error.MissingVectorAdd;
    const store_loc = vector_store_loc orelse return error.MissingVectorStore;
    try std.testing.expectEqual(orig_load_loc.?, load_loc);
    try std.testing.expectEqual(orig_store_loc.?, store_loc);
    try std.testing.expectEqual(orig_add_loc.?.line, add_loc.line);

    const first_print = try text.printModule(alloc, opt);
    defer alloc.free(first_print);
    try optimizeChecked(opt, 3);
    const second_print = try text.printModule(alloc, opt);
    defer alloc.free(second_print);
    try std.testing.expectEqualStrings(first_print, second_print);
    try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .load));
    try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .store));
}

test "loop vectorization is gated by opt level and VecUnit metadata" {
    const in_bytes = try inputBytes(alloc, .i32, 8);
    defer alloc.free(in_bytes);
    const source = try buildElementSource(alloc, elem_cases[0], in_bytes);
    defer alloc.free(source);

    const configs = [_]struct { level: u8, unit: ?*const vec_unit.VecUnit }{
        .{ .level = 1, .unit = &support.test_unit },
        .{ .level = 2, .unit = &support.test_unit },
        .{ .level = 3, .unit = null },
    };
    for (configs) |config| {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const module = try parseValid(&ctx, source);
        try optimizeCheckedWithUnit(module, config.level, config.unit);
        const kernel = module.findFunction("kernel").?;
        try std.testing.expectEqual(@as(usize, 0), countVectorValues(kernel));
    }
}
