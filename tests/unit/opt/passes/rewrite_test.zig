const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const optimize = @import("../../../../src/opt/mod.zig");
const rewrite = @import("../../../../src/opt/passes/rewrite.zig");
const dce = @import("../../../../src/opt/passes/dce.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");

const alloc = std.testing.allocator;

fn parseModule(ctx: *ir.Context, source: []const u8) !*ir.Module {
    return text.parseModule(alloc, ctx, source);
}

fn optimizeChecked(module: *ir.Module) !void {
    try verifier.verifyModule(alloc, module);
    try optimize.optimizeModule(alloc, module, 2);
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

fn countCmp(func: *ir.Function, pred: ir.CmpPred) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |v| : (cur = v.next) {
            if (v.op == .icmp and v.extra == .cmp and v.extra.cmp == pred) count += 1;
        }
    }
    return count;
}

fn evalInt(
    ctx: *ir.Context,
    module: *ir.Module,
    name: []const u8,
    width: u16,
    args: []const i128,
) !interp.Result {
    const func = module.findFunction(name) orelse return error.MissingFunction;
    const arg_ty = try ctx.typeInt(width);
    var inputs: [8]interp.Result = undefined;
    if (args.len > inputs.len) return error.TooManyArguments;
    for (args, 0..) |arg, i| {
        inputs[i] = interp.Result.fromInt(arg_ty, arg);
    }
    return interp.evalFunction(alloc, func, inputs[0..args.len]);
}

fn evalFloat(
    ctx: *ir.Context,
    module: *ir.Module,
    name: []const u8,
    bits: []const u64,
) !interp.Result {
    const func = module.findFunction(name) orelse return error.MissingFunction;
    const arg_ty = try ctx.typeFloat(64);
    var inputs: [8]interp.Result = undefined;
    for (bits, 0..) |value, i| {
        inputs[i] = interp.Result.fromFloat(arg_ty, value);
    }
    return interp.evalFunction(alloc, func, inputs[0..bits.len]);
}

fn evalSelects(
    ctx: *ir.Context,
    module: *ir.Module,
    name: []const u8,
    args: [3]i128,
) !interp.Result {
    const func = module.findFunction(name) orelse return error.MissingFunction;
    const i1_ty = try ctx.typeInt(1);
    const i64_ty = try ctx.typeInt(64);
    const inputs = [_]interp.Result{
        interp.Result.fromInt(i1_ty, args[0]),
        interp.Result.fromInt(i64_ty, args[1]),
        interp.Result.fromInt(i64_ty, args[2]),
    };
    return interp.evalFunction(alloc, func, &inputs);
}

fn expectSameInt(
    orig_ctx: *ir.Context,
    orig: *ir.Module,
    opt_ctx: *ir.Context,
    opt: *ir.Module,
    name: []const u8,
    width: u16,
    arg_sets: []const []const i128,
) !void {
    for (arg_sets) |args| {
        const before = try evalInt(orig_ctx, orig, name, width, args);
        defer before.deinit(alloc);
        const after = try evalInt(opt_ctx, opt, name, width, args);
        defer after.deinit(alloc);
        try std.testing.expectEqual(before.poison, after.poison);
        try std.testing.expectEqual(before.bits, after.bits);
    }
}

const identities_source =
    \\func @identities(%x: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 0
    \\  %b = sub.i64 %a, 0
    \\  %c = mul.i64 %b, 1
    \\  %d = and.i64 %c, -1
    \\  %e = or.i64 %d, 0
    \\  %f = xor.i64 %e, 0
    \\  %g = shl.i64 %f, 0
    \\  %h = lshr.i64 %g, 0
    \\  %i = ashr.i64 %h, 0
    \\  ret %i
    \\}
    \\
    \\func @zero_fold(%x: i64) -> i64 {
    \\entry:
    \\  %a = sub.i64 %x, %x
    \\  %b = xor.i64 %x, %x
    \\  %c = mul.i64 %a, %x
    \\  %d = add.i64 %c, %b
    \\  ret %d
    \\}
    \\
    \\func @untouched(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 1
    \\  %b = add.i64 %a, %y
    \\  %c = mul.i64 %b, 2
    \\  %d = sub.i64 %c, %x
    \\  ret %d
    \\}
    \\
    \\func @nested(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %neg = sub.i64 0, %y
    \\  %sum = add.i64 %x, %neg
    \\  ret %sum
    \\}
    \\
    \\func @double_neg(%x: i64) -> i64 {
    \\entry:
    \\  %neg = sub.i64 0, %x
    \\  %back = sub.i64 0, %neg
    \\  ret %back
    \\}
;

test "rewrite identities fire and preserve integer semantics" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, identities_source);
    const opt = try parseModule(&opt_ctx, identities_source);
    try optimizeChecked(opt);

    const identities = opt.findFunction("identities").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(identities, .add));
    try std.testing.expectEqual(@as(usize, 0), countOp(identities, .sub));
    try std.testing.expectEqual(@as(usize, 0), countOp(identities, .mul));
    try std.testing.expectEqual(@as(usize, 0), countOp(identities, .and_));
    try std.testing.expectEqual(@as(usize, 0), countOp(identities, .or_));
    try std.testing.expectEqual(@as(usize, 0), countOp(identities, .xor));
    try std.testing.expectEqual(@as(usize, 0), countOp(identities, .shl));
    try std.testing.expectEqual(@as(usize, 0), countOp(identities, .lshr));
    try std.testing.expectEqual(@as(usize, 0), countOp(identities, .ashr));

    const zero_fold = opt.findFunction("zero_fold").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(zero_fold, .sub));
    try std.testing.expectEqual(@as(usize, 0), countOp(zero_fold, .xor));
    try std.testing.expectEqual(@as(usize, 0), countOp(zero_fold, .mul));

    const untouched = opt.findFunction("untouched").?;
    try std.testing.expectEqual(@as(usize, 2), countOp(untouched, .add));
    try std.testing.expectEqual(@as(usize, 0), countOp(untouched, .mul));
    try std.testing.expectEqual(@as(usize, 1), countOp(untouched, .shl));
    try std.testing.expectEqual(@as(usize, 1), countOp(untouched, .sub));

    const nested = opt.findFunction("nested").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(nested, .add));
    try std.testing.expectEqual(@as(usize, 1), countOp(nested, .sub));

    const double_neg = opt.findFunction("double_neg").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(double_neg, .sub));

    const arg_sets = [_][]const i128{
        &.{0},
        &.{1},
        &.{-1},
        &.{123456789},
        &.{-987654321},
    };
    try expectSameInt(&orig_ctx, orig, &opt_ctx, opt, "identities", 64, &arg_sets);
    try expectSameInt(&orig_ctx, orig, &opt_ctx, opt, "zero_fold", 64, &arg_sets);

    const two_arg_sets = [_][]const i128{
        &.{ 3, 7 },
        &.{ -5, 11 },
        &.{ 0, 0 },
        &.{ 100, -100 },
    };
    try expectSameInt(&orig_ctx, orig, &opt_ctx, opt, "untouched", 64, &two_arg_sets);
    try expectSameInt(&orig_ctx, orig, &opt_ctx, opt, "nested", 64, &two_arg_sets);
    try expectSameInt(&orig_ctx, orig, &opt_ctx, opt, "double_neg", 64, &arg_sets);
}

const compare_select_source =
    \\func @cmp_self(%x: i32) -> i32 {
    \\entry:
    \\  %a = icmp.eq.i32 %x, %x
    \\  %b = icmp.ne.i32 %x, %x
    \\  %c = icmp.slt.i32 %x, %x
    \\  %d = icmp.sle.i32 %x, %x
    \\  %e = icmp.sgt.i32 %x, %x
    \\  %f = icmp.sge.i32 %x, %x
    \\  %g = icmp.ult.i32 %x, %x
    \\  %h = icmp.ule.i32 %x, %x
    \\  %i = icmp.ugt.i32 %x, %x
    \\  %j = icmp.uge.i32 %x, %x
    \\  %za = zext.i32 %a
    \\  %zb = zext.i32 %b
    \\  %zc = zext.i32 %c
    \\  %zd = zext.i32 %d
    \\  %ze = zext.i32 %e
    \\  %zf = zext.i32 %f
    \\  %zg = zext.i32 %g
    \\  %zh = zext.i32 %h
    \\  %zi = zext.i32 %i
    \\  %zj = zext.i32 %j
    \\  %s0 = add.i32 %za, %zb
    \\  %s1 = add.i32 %zc, %zd
    \\  %s2 = add.i32 %ze, %zf
    \\  %s3 = add.i32 %zg, %zh
    \\  %s4 = add.i32 %zi, %zj
    \\  %t0 = add.i32 %s0, %s1
    \\  %t1 = add.i32 %s2, %s3
    \\  %u0 = add.i32 %t0, %t1
    \\  %u1 = add.i32 %u0, %s4
    \\  ret %u1
    \\}
    \\
    \\func @selects(%c: i1, %x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %same = select %c, %x, %x
    \\  %one = const.i1 1
    \\  %zero = const.i1 0
    \\  %t = select %one, %same, %y
    \\  %f = select %zero, %y, %t
    \\  ret %f
    \\}
    \\
    \\func @double_fneg(%x: f64) -> f64 {
    \\entry:
    \\  %neg = fneg.f64 %x
    \\  %pos = fneg.f64 %neg
    \\  ret %pos
    \\}
    \\
    \\func @floats(%x: f64, %y: f64) -> f64 {
    \\entry:
    \\  %neg = fneg.f64 %x
    \\  %pos = fneg.f64 %neg
    \\  %a = fabs.f64 %neg
    \\  %b = fabs.f64 %a
    \\  %sum = fadd.f64 %pos, %b
    \\  %addzero = fadd.f64 %sum, 0.0
    \\  ret %addzero
    \\}
;

test "rewrite comparisons selects and floats preserve semantics" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, compare_select_source);
    const opt = try parseModule(&opt_ctx, compare_select_source);
    try optimizeChecked(opt);

    const cmp = opt.findFunction("cmp_self").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(cmp, .icmp));

    const selects = opt.findFunction("selects").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(selects, .select));

    const double_fneg = opt.findFunction("double_fneg").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(double_fneg, .fneg));

    const floats = opt.findFunction("floats").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(floats, .fneg));
    try std.testing.expectEqual(@as(usize, 1), countOp(floats, .fabs));
    try std.testing.expectEqual(@as(usize, 2), countOp(floats, .fadd));

    const arg_sets = [_][]const i128{
        &.{0},
        &.{1},
        &.{-1},
        &.{2147483647},
        &.{-2147483648},
    };
    try expectSameInt(&orig_ctx, orig, &opt_ctx, opt, "cmp_self", 32, &arg_sets);
    const cmp_after = try evalInt(&opt_ctx, opt, "cmp_self", 32, &.{0});
    defer cmp_after.deinit(alloc);
    try std.testing.expectEqual(@as(u128, 5), cmp_after.bits);

    const select_sets = [_][3]i128{
        .{ 0, 4, 9 },
        .{ 1, 4, 9 },
        .{ 0, -3, -7 },
        .{ 1, -3, -7 },
    };
    for (select_sets) |args| {
        const before = try evalSelects(&orig_ctx, orig, "selects", args);
        defer before.deinit(alloc);
        const after = try evalSelects(&opt_ctx, opt, "selects", args);
        defer after.deinit(alloc);
        try std.testing.expectEqual(before.poison, after.poison);
        try std.testing.expectEqual(before.bits, after.bits);
    }

    const float_bits = [_]u64{
        @bitCast(@as(f64, 1.5)),
        @bitCast(@as(f64, -2.25)),
        @as(u64, 1) << 63,
        @as(u64, 0x7ff) << 52,
        @as(u64, 0x7ff0000000000001),
    };
    var idx: usize = 0;
    while (idx < float_bits.len) : (idx += 1) {
        const before = try evalFloat(&orig_ctx, orig, "floats", &.{ float_bits[idx], float_bits[(idx + 1) % float_bits.len] });
        defer before.deinit(alloc);
        const after = try evalFloat(&opt_ctx, opt, "floats", &.{ float_bits[idx], float_bits[(idx + 1) % float_bits.len] });
        defer after.deinit(alloc);
        try std.testing.expectEqual(before.poison, after.poison);
        try std.testing.expectEqual(before.bits, after.bits);
    }
}

const guards_source =
    \\func @mask8(%x: i8) -> i8 {
    \\entry:
    \\  %a = and.i8 %x, 255
    \\  ret %a
    \\}
    \\
    \\func @mask16(%x: i16) -> i16 {
    \\entry:
    \\  %a = and.i16 %x, 255
    \\  ret %a
    \\}
    \\
    \\func @cmp_ptr(%p: ptr) -> i1 {
    \\entry:
    \\  %c = icmp.eq.ptr %p, %p
    \\  ret %c
    \\}
;

test "rewrite guards honor width and type constraints" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, guards_source);
    const opt = try parseModule(&opt_ctx, guards_source);
    try optimizeChecked(opt);

    const mask8 = opt.findFunction("mask8").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(mask8, .and_));
    const mask16 = opt.findFunction("mask16").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(mask16, .and_));
    const cmp_ptr = opt.findFunction("cmp_ptr").?;
    try std.testing.expectEqual(@as(usize, 1), countCmp(cmp_ptr, .eq));

    const i8_sets = [_][]const i128{
        &.{0},
        &.{1},
        &.{127},
        &.{-128},
        &.{-1},
    };
    try expectSameInt(&orig_ctx, orig, &opt_ctx, opt, "mask8", 8, &i8_sets);

    const i16_sets = [_][]const i128{
        &.{0},
        &.{1},
        &.{511},
        &.{-1},
        &.{12345},
    };
    try expectSameInt(&orig_ctx, orig, &opt_ctx, opt, "mask16", 16, &i16_sets);
}

const poison_source =
    \\func @flagged(%x: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 0, nsw, nuw
    \\  %b = mul.i64 %a, 1, nsw
    \\  %c = sub.i64 %b, 0, nuw
    \\  ret %c
    \\}
    \\
    \\func @shift_flags(%x: i8) -> i8 {
    \\entry:
    \\  %a = shl.i8 %x, 0, nsw, nuw
    \\  %b = lshr.i8 %a, 0, exact
    \\  %c = ashr.i8 %b, 0, exact
    \\  ret %c
    \\}
    \\
    \\func @signed_identity(%x: i64) -> i64 {
    \\entry:
    \\  %a = sub.i64 %x, %x, nsw
    \\  %b = xor.i64 %x, %x
    \\  %c = add.i64 %a, %b
    \\  ret %c
    \\}
;

test "rewrite rules with poison flags refine safely" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, poison_source);
    const opt = try parseModule(&opt_ctx, poison_source);
    try optimizeChecked(opt);

    const flagged = opt.findFunction("flagged").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(flagged, .add));
    try std.testing.expectEqual(@as(usize, 0), countOp(flagged, .mul));
    try std.testing.expectEqual(@as(usize, 0), countOp(flagged, .sub));

    const shift_flags = opt.findFunction("shift_flags").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(shift_flags, .shl));
    try std.testing.expectEqual(@as(usize, 0), countOp(shift_flags, .lshr));
    try std.testing.expectEqual(@as(usize, 0), countOp(shift_flags, .ashr));

    const signed_identity = opt.findFunction("signed_identity").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(signed_identity, .sub));
    try std.testing.expectEqual(@as(usize, 0), countOp(signed_identity, .xor));

    const arg_sets = [_][]const i128{
        &.{0},
        &.{1},
        &.{-1},
        &.{42424242},
    };
    try expectSameInt(&orig_ctx, orig, &opt_ctx, opt, "flagged", 64, &arg_sets);
    try expectSameInt(&orig_ctx, orig, &opt_ctx, opt, "signed_identity", 64, &arg_sets);

    const i8_sets = [_][]const i128{
        &.{0},
        &.{1},
        &.{127},
        &.{-128},
    };
    try expectSameInt(&orig_ctx, orig, &opt_ctx, opt, "shift_flags", 8, &i8_sets);
}

const jit_source =
    \\func @rewrite_jit(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 0
    \\  %b = sub.i64 %a, 0
    \\  %c = mul.i64 %b, 1
    \\  %d = and.i64 %c, -1
    \\  %e = add.i64 %d, %y
    \\  %z = xor.i64 %e, %e
    \\  %f = sub.i64 %z, %z
    \\  %g = add.i64 %e, %f
    \\  ret %g
    \\}
;

test "jit compiles rewritten module with matching results" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var jit_ctx = try ir.Context.init(alloc);
    defer jit_ctx.deinit();

    const orig = try parseModule(&orig_ctx, jit_source);
    const module = try parseModule(&jit_ctx, jit_source);

    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = 1 });
    try verifier.verifyModule(alloc, module);

    const func = module.findFunction("rewrite_jit").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(func, .add));
    try std.testing.expectEqual(@as(usize, 0), countOp(func, .sub));
    try std.testing.expectEqual(@as(usize, 0), countOp(func, .mul));
    try std.testing.expectEqual(@as(usize, 0), countOp(func, .xor));

    const raw = jit.lookup("rewrite_jit") orelse return error.MissingFunction;
    const jit_fn: *const fn (i64, i64) callconv(.c) i64 = @ptrCast(@alignCast(raw));
    const pairs = [_][2]i64{
        .{ 1, 2 },
        .{ -5, 9 },
        .{ 0, 0 },
        .{ 1000000, -999999 },
    };
    for (pairs) |pair| {
        const before = try evalInt(&orig_ctx, orig, "rewrite_jit", 64, &.{ pair[0], pair[1] });
        defer before.deinit(alloc);
        const expected: i64 = @bitCast(@as(u64, @truncate(before.bits)));
        try std.testing.expectEqual(expected, jit_fn(pair[0], pair[1]));
    }
}

test "rewriteFunction is idempotent on canonical forms" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, identities_source);
    const func = module.findFunction("untouched").?;
    const first = try rewrite.rewriteFunction(alloc, func);
    try std.testing.expect(!first);
    const second = try rewrite.rewriteFunction(alloc, func);
    try std.testing.expect(!second);
}

const selected_flags =
    \\func @f_eq_1_0_1(%x: i32, %a: i32, %b: i32) -> i32 {
    \\entry:
    \\  %limit = const.i32 7
    \\  %t = const.i8 1
    \\  %f = const.i8 0
    \\  %k = const.i8 1
    \\  %c = icmp.slt.i32 %x, %limit
    \\  %flag = select %c, %t, %f
    \\  %again = icmp.eq.i8 %flag, %k
    \\  %r = select %again, %a, %b
    \\  ret %r
    \\}
    \\
    \\func @f_eq_1_0_0(%x: i32, %a: i32, %b: i32) -> i32 {
    \\entry:
    \\  %limit = const.i32 7
    \\  %t = const.i8 1
    \\  %f = const.i8 0
    \\  %k = const.i8 0
    \\  %c = icmp.slt.i32 %x, %limit
    \\  %flag = select %c, %t, %f
    \\  %again = icmp.eq.i8 %flag, %k
    \\  %r = select %again, %a, %b
    \\  ret %r
    \\}
    \\
    \\func @f_eq_0_1_0(%x: i32, %a: i32, %b: i32) -> i32 {
    \\entry:
    \\  %limit = const.i32 7
    \\  %t = const.i8 0
    \\  %f = const.i8 1
    \\  %k = const.i8 0
    \\  %c = icmp.slt.i32 %x, %limit
    \\  %flag = select %c, %t, %f
    \\  %again = icmp.eq.i8 %flag, %k
    \\  %r = select %again, %a, %b
    \\  ret %r
    \\}
    \\
    \\func @f_eq_0_1_1(%x: i32, %a: i32, %b: i32) -> i32 {
    \\entry:
    \\  %limit = const.i32 7
    \\  %t = const.i8 0
    \\  %f = const.i8 1
    \\  %k = const.i8 1
    \\  %c = icmp.slt.i32 %x, %limit
    \\  %flag = select %c, %t, %f
    \\  %again = icmp.eq.i8 %flag, %k
    \\  %r = select %again, %a, %b
    \\  ret %r
    \\}
    \\
    \\func @f_eq_5_9_5(%x: i32, %a: i32, %b: i32) -> i32 {
    \\entry:
    \\  %limit = const.i32 7
    \\  %t = const.i8 5
    \\  %f = const.i8 9
    \\  %k = const.i8 5
    \\  %c = icmp.slt.i32 %x, %limit
    \\  %flag = select %c, %t, %f
    \\  %again = icmp.eq.i8 %flag, %k
    \\  %r = select %again, %a, %b
    \\  ret %r
    \\}
    \\
    \\func @f_eq_5_9_9(%x: i32, %a: i32, %b: i32) -> i32 {
    \\entry:
    \\  %limit = const.i32 7
    \\  %t = const.i8 5
    \\  %f = const.i8 9
    \\  %k = const.i8 9
    \\  %c = icmp.slt.i32 %x, %limit
    \\  %flag = select %c, %t, %f
    \\  %again = icmp.eq.i8 %flag, %k
    \\  %r = select %again, %a, %b
    \\  ret %r
    \\}
    \\
    \\func @f_ne_1_0_1(%x: i32, %a: i32, %b: i32) -> i32 {
    \\entry:
    \\  %limit = const.i32 7
    \\  %t = const.i8 1
    \\  %f = const.i8 0
    \\  %k = const.i8 1
    \\  %c = icmp.slt.i32 %x, %limit
    \\  %flag = select %c, %t, %f
    \\  %again = icmp.ne.i8 %flag, %k
    \\  %r = select %again, %a, %b
    \\  ret %r
    \\}
    \\
    \\func @f_ne_1_0_0(%x: i32, %a: i32, %b: i32) -> i32 {
    \\entry:
    \\  %limit = const.i32 7
    \\  %t = const.i8 1
    \\  %f = const.i8 0
    \\  %k = const.i8 0
    \\  %c = icmp.slt.i32 %x, %limit
    \\  %flag = select %c, %t, %f
    \\  %again = icmp.ne.i8 %flag, %k
    \\  %r = select %again, %a, %b
    \\  ret %r
    \\}
    \\
    \\func @f_ne_0_1_0(%x: i32, %a: i32, %b: i32) -> i32 {
    \\entry:
    \\  %limit = const.i32 7
    \\  %t = const.i8 0
    \\  %f = const.i8 1
    \\  %k = const.i8 0
    \\  %c = icmp.slt.i32 %x, %limit
    \\  %flag = select %c, %t, %f
    \\  %again = icmp.ne.i8 %flag, %k
    \\  %r = select %again, %a, %b
    \\  ret %r
    \\}
    \\
    \\func @f_ne_0_1_1(%x: i32, %a: i32, %b: i32) -> i32 {
    \\entry:
    \\  %limit = const.i32 7
    \\  %t = const.i8 0
    \\  %f = const.i8 1
    \\  %k = const.i8 1
    \\  %c = icmp.slt.i32 %x, %limit
    \\  %flag = select %c, %t, %f
    \\  %again = icmp.ne.i8 %flag, %k
    \\  %r = select %again, %a, %b
    \\  ret %r
    \\}
    \\
    \\func @f_ne_5_9_5(%x: i32, %a: i32, %b: i32) -> i32 {
    \\entry:
    \\  %limit = const.i32 7
    \\  %t = const.i8 5
    \\  %f = const.i8 9
    \\  %k = const.i8 5
    \\  %c = icmp.slt.i32 %x, %limit
    \\  %flag = select %c, %t, %f
    \\  %again = icmp.ne.i8 %flag, %k
    \\  %r = select %again, %a, %b
    \\  ret %r
    \\}
    \\
    \\func @f_ne_5_9_9(%x: i32, %a: i32, %b: i32) -> i32 {
    \\entry:
    \\  %limit = const.i32 7
    \\  %t = const.i8 5
    \\  %f = const.i8 9
    \\  %k = const.i8 9
    \\  %c = icmp.slt.i32 %x, %limit
    \\  %flag = select %c, %t, %f
    \\  %again = icmp.ne.i8 %flag, %k
    \\  %r = select %again, %a, %b
    \\  ret %r
    \\}
;

test "comparing a flag selected from two constants reads the condition itself" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, selected_flags);
    const opt = try parseModule(&opt_ctx, selected_flags);
    for ([_][]const u8{
        "f_eq_1_0_1",
        "f_eq_1_0_0",
        "f_eq_0_1_0",
        "f_eq_0_1_1",
        "f_eq_5_9_5",
        "f_eq_5_9_9",
        "f_ne_1_0_1",
        "f_ne_1_0_0",
        "f_ne_0_1_0",
        "f_ne_0_1_1",
        "f_ne_5_9_5",
        "f_ne_5_9_9",
    }) |name| {
        var arena: std.heap.ArenaAllocator = .init(alloc);
        defer arena.deinit();
        const func = opt.findFunction(name).?;
        _ = try rewrite.rewriteFunction(arena.allocator(), func);
        // NOTE: a negated flag becomes the opposite compare, which leaves the first one unused.
        _ = try dce.deadCodeElimination(arena.allocator(), func);
        try verifier.verifyModule(alloc, opt);
        try std.testing.expectEqual(@as(usize, 1), countCmp(func, .slt) + countCmp(func, .sge));
        try std.testing.expectEqual(@as(usize, 0), countCmp(func, .eq) + countCmp(func, .ne));
        for ([_]i128{ 3, 7, -2 }) |x| {
            const before = try evalInt(&orig_ctx, orig, name, 32, &.{ x, 100, 200 });
            defer before.deinit(alloc);
            const after = try evalInt(&opt_ctx, opt, name, 32, &.{ x, 100, 200 });
            defer after.deinit(alloc);
            try std.testing.expectEqual(before.bits, after.bits);
        }
    }
}

const shifted_halves =
    \\func @from_unsigned(%x: i32) -> i32 {
    \\entry:
    \\  %one = const.i32 1
    \\  %low = trunc.i16 %x
    \\  %wide = zext.i32 %low
    \\  %half = ashr.i32 %wide, %one
    \\  %cut = trunc.i16 %half
    \\  %r = zext.i32 %cut
    \\  ret %r
    \\}
    \\func @from_signed(%x: i32) -> i32 {
    \\entry:
    \\  %one = const.i32 1
    \\  %low = trunc.i16 %x
    \\  %wide = sext.i32 %low
    \\  %half = ashr.i32 %wide, %one
    \\  %cut = trunc.i16 %half
    \\  %r = zext.i32 %cut
    \\  ret %r
    \\}
;

test "an arithmetic shift keeps the upper bits clear only of a value with a clear sign" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, shifted_halves);
    const opt = try parseModule(&opt_ctx, shifted_halves);
    try optimizeChecked(opt);
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("from_unsigned").?, .zext));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("from_signed").?, .zext));
    for ([_][]const u8{ "from_unsigned", "from_signed" }) |name| {
        for ([_]i128{ 0, 1, 0x7fff, 0x8000, 0xffff, -1, 0x12345 }) |x| {
            const before = try evalInt(&orig_ctx, orig, name, 32, &.{x});
            defer before.deinit(alloc);
            const after = try evalInt(&opt_ctx, opt, name, 32, &.{x});
            defer after.deinit(alloc);
            try std.testing.expectEqual(before.bits, after.bits);
        }
    }
}

const boolean_compares =
    \\func @of_a_bit(%x: i32) -> i32 {
    \\entry:
    \\  %one = const.i32 1
    \\  %bit = and.i32 %x, %one
    \\  %set = icmp.eq.i32 %bit, %one
    \\  %r = zext.i32 %set
    \\  ret %r
    \\}
    \\func @of_a_word(%x: i32) -> i32 {
    \\entry:
    \\  %one = const.i32 1
    \\  %set = icmp.eq.i32 %x, %one
    \\  %r = zext.i32 %set
    \\  ret %r
    \\}
;

test "only a value that is 0 or 1 is compared with zero instead of one" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, boolean_compares);
    const opt = try parseModule(&opt_ctx, boolean_compares);
    try optimizeChecked(opt);
    for ([_][]const u8{ "of_a_bit", "of_a_word" }) |name| {
        for ([_]i128{ 0, 1, 2, 3, -1 }) |x| {
            const before = try evalInt(&orig_ctx, orig, name, 32, &.{x});
            defer before.deinit(alloc);
            const after = try evalInt(&opt_ctx, opt, name, 32, &.{x});
            defer after.deinit(alloc);
            try std.testing.expectEqual(before.bits, after.bits);
        }
    }
}
