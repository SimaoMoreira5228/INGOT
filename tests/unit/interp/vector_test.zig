const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const types = @import("../../../src/ir/types.zig");
const text = @import("../../../src/ir/text/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const interp = @import("../../../src/interp/mod.zig");

const Result = interp.Result;
const gpa = std.testing.allocator;

fn parseValid(ctx: *ir.Context, source: []const u8) !*ir.Module {
    const module = try text.parseModule(gpa, ctx, source);
    try verifier.verifyModule(gpa, module);
    return module;
}

fn intArg(ty: *const types.Type, value: i128) Result {
    return Result.fromInt(ty, value);
}

fn vecArg(ty: *const types.Type, lanes: []const Result) Result {
    return Result.fromVector(ty, lanes);
}

fn evalFunc(func: *ir.Function, args: []const Result) !Result {
    return interp.evalFunction(gpa, func, args);
}

fn expectVecInt(
    func: *ir.Function,
    args: []const Result,
    elem_ty: *const types.Type,
    expected: []const i128,
) !void {
    const result = try evalFunc(func, args);
    defer result.deinit(gpa);
    try std.testing.expect(!result.poison);
    try std.testing.expectEqual(expected.len, result.elements.len);
    for (expected, 0..) |value, i| {
        const lane = result.elements[i];
        try std.testing.expect(!lane.poison);
        try std.testing.expect(lane.ty.eql(elem_ty));
        const mask: u128 = if (elem_ty.bits >= 128)
            @bitCast(value)
        else
            @as(u128, @bitCast(value)) & ((@as(u128, 1) << @intCast(elem_ty.bits)) - 1);
        try std.testing.expectEqual(mask, lane.bits);
    }
}

fn expectScalarInt(func: *ir.Function, args: []const Result, ty: *const types.Type, expected: i128) !void {
    const result = try evalFunc(func, args);
    defer result.deinit(gpa);
    try std.testing.expect(!result.poison);
    try std.testing.expect(result.ty.eql(ty));
    const mask: u128 = if (ty.bits >= 128)
        @bitCast(expected)
    else
        @as(u128, @bitCast(expected)) & ((@as(u128, 1) << @intCast(ty.bits)) - 1);
    try std.testing.expectEqual(mask, result.bits);
}

const lane_source =
    \\func @splat(%x: i32) -> v4xi32 {
    \\  entry:
    \\    %v = splat.v4xi32 %x
    \\    ret %v
    \\}
    \\
    \\func @extract_lane(%v: v4xi32) -> i32 {
    \\  entry:
    \\    %x = extract.2 %v
    \\    ret %x
    \\}
    \\
    \\func @insert_lane(%v: v4xi32, %x: i32) -> v4xi32 {
    \\  entry:
    \\    %r = insert.1.v4xi32 %v, %x
    \\    ret %r
    \\}
    \\
    \\func @shuffle_lanes(%a: v4xi32, %b: v4xi32) -> v4xi32 {
    \\  entry:
    \\    %r = shuffle.v4xi32 %a, %b, [0, 4, 2, 7]
    \\    ret %r
    \\}
    \\
    \\func @shuffle_slice(%a: v4xi32, %b: v4xi32) -> v2xi32 {
    \\  entry:
    \\    %r = shuffle.v2xi32 %a, %b, [6, 1]
    \\    ret %r
    \\}
    \\
;

test "vector splat extract insert and shuffle" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const mod = try parseValid(&ctx, lane_source);
    const i32_ty = try ctx.typeInt(32);
    const v4i32 = try ctx.typeVector(4, i32_ty, false);
    const v2i32 = try ctx.typeVector(2, i32_ty, false);

    try expectVecInt(mod.findFunction("splat").?, &.{intArg(i32_ty, -7)}, i32_ty, &.{ -7, -7, -7, -7 });

    const a_lanes = [_]Result{
        intArg(i32_ty, 10),
        intArg(i32_ty, 20),
        intArg(i32_ty, 30),
        intArg(i32_ty, 40),
    };
    const b_lanes = [_]Result{
        intArg(i32_ty, 1),
        intArg(i32_ty, 2),
        intArg(i32_ty, 3),
        intArg(i32_ty, 4),
    };
    const a = vecArg(v4i32, &a_lanes);
    const b = vecArg(v4i32, &b_lanes);

    try expectScalarInt(mod.findFunction("extract_lane").?, &.{a}, i32_ty, 30);
    try expectVecInt(mod.findFunction("insert_lane").?, &.{ a, intArg(i32_ty, 99) }, i32_ty, &.{ 10, 99, 30, 40 });
    try expectVecInt(mod.findFunction("shuffle_lanes").?, &.{ a, b }, i32_ty, &.{ 10, 1, 30, 4 });
    try expectVecInt(mod.findFunction("shuffle_slice").?, &.{ a, b }, i32_ty, &.{ 3, 20 });
    try std.testing.expect(v2i32.lanes == 2);
}

const arith_source =
    \\func @add_v(%a: v4xi8, %b: v4xi8) -> v4xi8 {
    \\  entry:
    \\    %r = add.v4xi8 %a, %b
    \\    ret %r
    \\}
    \\
    \\func @add_nsw(%a: v4xi8, %b: v4xi8) -> v4xi8 {
    \\  entry:
    \\    %r = add.v4xi8 %a, %b, nsw
    \\    ret %r
    \\}
    \\
    \\func @shl_v(%a: v4xi8, %b: v4xi8) -> v4xi8 {
    \\  entry:
    \\    %r = shl.v4xi8 %a, %b
    \\    ret %r
    \\}
    \\
    \\func @mul_v(%a: v4xi32, %b: v4xi32) -> v4xi32 {
    \\  entry:
    \\    %r = mul.v4xi32 %a, %b
    \\    ret %r
    \\}
    \\
    \\func @div_v(%a: v4xi32, %b: v4xi32) -> v4xi32 {
    \\  entry:
    \\    %r = sdiv.v4xi32 %a, %b
    \\    ret %r
    \\}
    \\
    \\func @fadd_v(%a: v4xf32, %b: v4xf32) -> v4xf32 {
    \\  entry:
    \\    %r = fadd.v4xf32 %a, %b
    \\    ret %r
    \\}
    \\
    \\func @fneg_v(%a: v4xf32) -> v4xf32 {
    \\  entry:
    \\    %r = fneg.v4xf32 %a
    \\    ret %r
    \\}
    \\
    \\func @icmp_v(%a: v4xi32, %b: v4xi32) -> v4xi1 {
    \\  entry:
    \\    %r = icmp.slt.v4xi32 %a, %b
    \\    ret %r
    \\}
    \\
    \\func @fcmp_v(%a: v4xf32, %b: v4xf32) -> v4xi1 {
    \\  entry:
    \\    %r = fcmp.olt.v4xf32 %a, %b
    \\    ret %r
    \\}
    \\
    \\func @select_scalar(%c: i1, %a: v4xi32, %b: v4xi32) -> v4xi32 {
    \\  entry:
    \\    %r = select %c, %a, %b
    \\    ret %r
    \\}
    \\
    \\func @select_vec(%c: v4xi1, %a: v4xi32, %b: v4xi32) -> v4xi32 {
    \\  entry:
    \\    %r = select %c, %a, %b
    \\    ret %r
    \\}
    \\
    \\func @freeze_v(%v: v4xi32) -> v4xi32 {
    \\  entry:
    \\    %r = freeze %v
    \\    ret %r
    \\}
    \\
;

test "vector elementwise arithmetic comparisons and select" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const mod = try parseValid(&ctx, arith_source);
    const i8_ty = try ctx.typeInt(8);
    const i1_ty = try ctx.typeInt(1);
    const i32_ty = try ctx.typeInt(32);
    const f32_ty = try ctx.typeFloat(32);
    const v4i8 = try ctx.typeVector(4, i8_ty, false);
    const v4i1 = try ctx.typeVector(4, i1_ty, false);
    const v4i32 = try ctx.typeVector(4, i32_ty, false);
    const v4f32 = try ctx.typeVector(4, f32_ty, false);

    const a8_lanes = [_]Result{
        intArg(i8_ty, 127),
        intArg(i8_ty, 1),
        intArg(i8_ty, -1),
        intArg(i8_ty, 10),
    };
    const b8_lanes = [_]Result{
        intArg(i8_ty, 1),
        intArg(i8_ty, 2),
        intArg(i8_ty, 1),
        intArg(i8_ty, 5),
    };
    const a8 = vecArg(v4i8, &a8_lanes);
    const b8 = vecArg(v4i8, &b8_lanes);

    try expectVecInt(mod.findFunction("add_v").?, &.{ a8, b8 }, i8_ty, &.{ -128, 3, 0, 15 });

    const wrapped = try evalFunc(mod.findFunction("add_nsw").?, &.{ a8, b8 });
    defer wrapped.deinit(gpa);
    try std.testing.expect(wrapped.elements[0].poison);
    try std.testing.expect(!wrapped.elements[1].poison);
    try std.testing.expectEqual(@as(u128, 3), wrapped.elements[1].bits);
    try std.testing.expect(!wrapped.elements[2].poison);
    try std.testing.expectEqual(@as(u128, 0), wrapped.elements[2].bits);
    try std.testing.expect(!wrapped.elements[3].poison);
    try std.testing.expectEqual(@as(u128, 15), wrapped.elements[3].bits);

    const c8_lanes = [_]Result{
        intArg(i8_ty, 1),
        intArg(i8_ty, 2),
        intArg(i8_ty, 3),
        intArg(i8_ty, 9),
    };
    const c8 = vecArg(v4i8, &c8_lanes);
    const shifted = try evalFunc(mod.findFunction("shl_v").?, &.{ a8, c8 });
    defer shifted.deinit(gpa);
    try std.testing.expectEqual(@as(u128, 254), shifted.elements[0].bits);
    try std.testing.expect(!shifted.elements[1].poison);
    try std.testing.expectEqual(@as(u128, 4), shifted.elements[1].bits);
    try std.testing.expect(shifted.elements[3].poison);
    try std.testing.expectEqual(@as(u128, 248), shifted.elements[2].bits);

    const d8_lanes = [_]Result{
        intArg(i8_ty, 100),
        intArg(i8_ty, 100),
        intArg(i8_ty, 1),
        intArg(i8_ty, 1),
    };
    const d8 = vecArg(v4i8, &d8_lanes);
    const s2 = try evalFunc(mod.findFunction("add_nsw").?, &.{ d8, d8 });
    defer s2.deinit(gpa);
    try std.testing.expect(s2.elements[0].poison);
    try std.testing.expect(s2.elements[1].poison);
    try std.testing.expect(!s2.elements[2].poison);
    try std.testing.expectEqual(@as(u128, 2), s2.elements[2].bits);
    try std.testing.expect(!s2.elements[3].poison);
    try std.testing.expectEqual(@as(u128, 2), s2.elements[3].bits);

    const wa_lanes = [_]Result{
        intArg(i32_ty, 6),
        intArg(i32_ty, 7),
        intArg(i32_ty, -8),
        intArg(i32_ty, 9),
    };
    const wb_lanes = [_]Result{
        intArg(i32_ty, 3),
        intArg(i32_ty, 7),
        intArg(i32_ty, 2),
        intArg(i32_ty, -3),
    };
    const wa = vecArg(v4i32, &wa_lanes);
    const wb = vecArg(v4i32, &wb_lanes);
    try expectVecInt(mod.findFunction("mul_v").?, &.{ wa, wb }, i32_ty, &.{ 18, 49, -16, -27 });
    try expectVecInt(mod.findFunction("div_v").?, &.{ wa, wb }, i32_ty, &.{ 2, 1, -4, -3 });

    const fa_lanes = [_]Result{
        Result.fromFloat(f32_ty, @as(u32, @bitCast(@as(f32, 2.0)))),
        Result.fromFloat(f32_ty, @as(u32, @bitCast(@as(f32, -1.5)))),
        Result.fromFloat(f32_ty, @as(u32, @bitCast(@as(f32, 0.25)))),
        Result.fromFloat(f32_ty, @as(u32, @bitCast(@as(f32, 4.0)))),
    };
    const fb_lanes = [_]Result{
        Result.fromFloat(f32_ty, @as(u32, @bitCast(@as(f32, 3.0)))),
        Result.fromFloat(f32_ty, @as(u32, @bitCast(@as(f32, 2.5)))),
        Result.fromFloat(f32_ty, @as(u32, @bitCast(@as(f32, 1.25)))),
        Result.fromFloat(f32_ty, @as(u32, @bitCast(@as(f32, 2.0)))),
    };
    const fa = vecArg(v4f32, &fa_lanes);
    const fb = vecArg(v4f32, &fb_lanes);
    const fsum = try evalFunc(mod.findFunction("fadd_v").?, &.{ fa, fb });
    defer fsum.deinit(gpa);
    const expected_f = [_]f32{ 5.0, 1.0, 1.5, 6.0 };
    for (expected_f, 0..) |value, i| {
        const actual: f32 = @bitCast(@as(u32, @truncate(fsum.elements[i].bits)));
        try std.testing.expectEqual(value, actual);
    }
    const fneg = try evalFunc(mod.findFunction("fneg_v").?, &.{fa});
    defer fneg.deinit(gpa);
    for (fa_lanes, 0..) |lane, i| {
        const original: f32 = @bitCast(@as(u32, @truncate(lane.bits)));
        const actual: f32 = @bitCast(@as(u32, @truncate(fneg.elements[i].bits)));
        try std.testing.expectEqual(-original, actual);
    }

    const cmp = try evalFunc(mod.findFunction("icmp_v").?, &.{ wa, wb });
    defer cmp.deinit(gpa);
    try std.testing.expectEqual(@as(u128, 0), cmp.elements[0].bits);
    try std.testing.expectEqual(@as(u128, 0), cmp.elements[1].bits);
    try std.testing.expectEqual(@as(u128, 1), cmp.elements[2].bits);
    try std.testing.expectEqual(@as(u128, 0), cmp.elements[3].bits);
    try std.testing.expect(cmp.elements[0].ty.eql(i1_ty));

    const fcmp = try evalFunc(mod.findFunction("fcmp_v").?, &.{ fa, fb });
    defer fcmp.deinit(gpa);
    try std.testing.expectEqual(@as(u128, 1), fcmp.elements[0].bits);
    try std.testing.expectEqual(@as(u128, 1), fcmp.elements[1].bits);
    try std.testing.expectEqual(@as(u128, 1), fcmp.elements[2].bits);
    try std.testing.expectEqual(@as(u128, 0), fcmp.elements[3].bits);
    try std.testing.expect(fcmp.ty.eql(v4i1));

    const sel_true = try evalFunc(mod.findFunction("select_scalar").?, &.{ intArg(i1_ty, 1), wa, wb });
    defer sel_true.deinit(gpa);
    try std.testing.expectEqual(@as(u128, 6), sel_true.elements[0].bits);
    const sel_false = try evalFunc(mod.findFunction("select_scalar").?, &.{ intArg(i1_ty, 0), wa, wb });
    defer sel_false.deinit(gpa);
    try std.testing.expectEqual(@as(u128, 3), sel_false.elements[0].bits);

    var cond_lanes = [_]Result{
        intArg(i1_ty, 1),
        intArg(i1_ty, 0),
        intArg(i1_ty, 1),
        intArg(i1_ty, 0),
    };
    cond_lanes[1] = Result{ .ty = i1_ty, .poison = true };
    const cond = vecArg(v4i1, &cond_lanes);
    const sel_vec = try evalFunc(mod.findFunction("select_vec").?, &.{ cond, wa, wb });
    defer sel_vec.deinit(gpa);
    try std.testing.expectEqual(@as(u128, 6), sel_vec.elements[0].bits);
    try std.testing.expect(sel_vec.elements[1].poison);
    try std.testing.expectEqual(@as(u128, @as(u32, @bitCast(@as(i32, -8)))), sel_vec.elements[2].bits);
    try std.testing.expectEqual(@as(u128, @as(u32, @bitCast(@as(i32, -3)))), sel_vec.elements[3].bits);

    var frozen_lanes = [_]Result{
        intArg(i32_ty, 11),
        Result{ .ty = i32_ty, .poison = true },
        intArg(i32_ty, 33),
        intArg(i32_ty, 44),
    };
    const frozen_input = vecArg(v4i32, &frozen_lanes);
    const frozen = try evalFunc(mod.findFunction("freeze_v").?, &.{frozen_input});
    defer frozen.deinit(gpa);
    try std.testing.expect(!frozen.elements[1].poison);
    try std.testing.expectEqual(@as(u128, 0), frozen.elements[1].bits);
    try std.testing.expectEqual(@as(u128, 11), frozen.elements[0].bits);
    try std.testing.expectEqual(@as(u128, 33), frozen.elements[2].bits);
}

test "vector poison extraction" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const mod = try parseValid(&ctx,
        \\func @pick(%v: v4xi32) -> i32 {
        \\  entry:
        \\    %x = extract.1 %v
        \\    ret %x
        \\}
    );
    const i32_ty = try ctx.typeInt(32);
    const v4i32 = try ctx.typeVector(4, i32_ty, false);
    const lanes = [_]Result{
        intArg(i32_ty, 1),
        Result{ .ty = i32_ty, .poison = true },
        intArg(i32_ty, 3),
        intArg(i32_ty, 4),
    };
    const arg = vecArg(v4i32, &lanes);
    const result = try evalFunc(mod.findFunction("pick").?, &.{arg});
    defer result.deinit(gpa);
    try std.testing.expect(result.poison);
}

const mem_source =
    \\func @mem_round(%base: v4xi32) -> v4xi32 {
    \\  entry:
    \\    %slot = alloca.v4xi32, align 4
    \\    store.v4xi32 %slot, %base, align 4
    \\    %loaded = load.v4xi32 %slot, align 4
    \\    ret %loaded
    \\}
    \\
    \\func @mem_round_i8(%base: v4xi8) -> v4xi8 {
    \\  entry:
    \\    %slot = alloca.v4xi8, align 1
    \\    store.v4xi8 %slot, %base, align 1
    \\    %loaded = load.v4xi8 %slot, align 1
    \\    ret %loaded
    \\}
    \\
;

test "vector load and store interpret lane layout" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const mod = try parseValid(&ctx, mem_source);
    const i32_ty = try ctx.typeInt(32);
    const i8_ty = try ctx.typeInt(8);
    const v4i32 = try ctx.typeVector(4, i32_ty, false);
    const v4i8 = try ctx.typeVector(4, i8_ty, false);

    const lanes = [_]Result{
        intArg(i32_ty, 0x11223344),
        intArg(i32_ty, -2),
        intArg(i32_ty, 0x55667788),
        intArg(i32_ty, 0x01020304),
    };
    const arg = vecArg(v4i32, &lanes);
    try expectVecInt(
        mod.findFunction("mem_round").?,
        &.{arg},
        i32_ty,
        &.{ 0x11223344, -2, 0x55667788, 0x01020304 },
    );

    const byte_lanes = [_]Result{
        intArg(i8_ty, 1),
        intArg(i8_ty, -1),
        intArg(i8_ty, 127),
        intArg(i8_ty, -128),
    };
    const byte_arg = vecArg(v4i8, &byte_lanes);
    try expectVecInt(
        mod.findFunction("mem_round_i8").?,
        &.{byte_arg},
        i8_ty,
        &.{ 1, -1, 127, -128 },
    );
}

test "vector wide integer lanes use wide results" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const mod = try parseValid(&ctx,
        \\func @wide_add(%a: v2xi256, %b: v2xi256) -> v2xi256 {
        \\  entry:
        \\    %r = add.v2xi256 %a, %b
        \\    ret %r
        \\}
        \\func @wide_mem(%a: v2xi256) -> v2xi256 {
        \\  entry:
        \\    %slot = alloca.v2xi256, align 8
        \\    store.v2xi256 %slot, %a, align 8
        \\    %r = load.v2xi256 %slot, align 8
        \\    ret %r
        \\}
    );
    const i256_ty = try ctx.typeInt(256);
    const v2i256 = try ctx.typeVector(2, i256_ty, false);

    const a0 = try gpa.alloc(u64, 4);
    defer gpa.free(a0);
    @memset(a0, 0);
    a0[0] = std.math.maxInt(u64);
    a0[2] = 7;
    const b0 = try gpa.alloc(u64, 4);
    defer gpa.free(b0);
    @memset(b0, 0);
    b0[0] = 1;
    const a1 = try gpa.alloc(u64, 4);
    defer gpa.free(a1);
    @memset(a1, 0);
    a1[3] = 0x8000000000000000;
    const b1 = try gpa.alloc(u64, 4);
    defer gpa.free(b1);
    @memset(b1, 0);

    const a_lanes = [_]Result{
        .{ .ty = i256_ty, .wide = a0 },
        .{ .ty = i256_ty, .wide = a1 },
    };
    const b_lanes = [_]Result{
        .{ .ty = i256_ty, .wide = b0 },
        .{ .ty = i256_ty, .wide = b1 },
    };
    const a = vecArg(v2i256, &a_lanes);
    const b = vecArg(v2i256, &b_lanes);

    const sum = try evalFunc(mod.findFunction("wide_add").?, &.{ a, b });
    defer sum.deinit(gpa);
    try std.testing.expect(!sum.elements[0].poison);
    const sum0 = sum.elements[0].wide orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 0), sum0[0]);
    try std.testing.expectEqual(@as(u64, 1), sum0[1]);
    try std.testing.expectEqual(@as(u64, 7), sum0[2]);
    const sum1 = sum.elements[1].wide orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 0x8000000000000000), sum1[3]);

    const round = try evalFunc(mod.findFunction("wide_mem").?, &.{a});
    defer round.deinit(gpa);
    const round0 = round.elements[0].wide orelse return error.TestUnexpectedResult;
    const round1 = round.elements[1].wide orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(std.math.maxInt(u64), round0[0]);
    try std.testing.expectEqual(@as(u64, 7), round0[2]);
    try std.testing.expectEqual(@as(u64, 0x8000000000000000), round1[3]);
}

const loops_source =
    \\global @arr: v16xi32 = {
    \\  1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0, 4, 0, 0, 0,
    \\  5, 0, 0, 0, 6, 0, 0, 0, 7, 0, 0, 0, 8, 0, 0, 0,
    \\  9, 0, 0, 0, 10, 0, 0, 0, 11, 0, 0, 0, 12, 0, 0, 0,
    \\  13, 0, 0, 0, 14, 0, 0, 0, 15, 0, 0, 0, 16, 0, 0, 0
    \\}
    \\
    \\func @scalar_sum(%n: i64) -> i32 {
    \\  entry:
    \\    %base = global.addr @arr
    \\    %zero = const.i64 0
    \\    %acc0 = const.i32 0
    \\    br loop(%zero, %acc0)
    \\  loop(%i: i64, %acc: i32):
    \\    %more = icmp.slt.i64 %i, %n
    \\    brif %more, body, exit(%acc)
    \\  body:
    \\    %off = shl.i64 %i, 2
    \\    %p = ptradd %base, %off
    \\    %v = load.i32 %p, align 4
    \\    %acc1 = add.i32 %acc, %v
    \\    %one = const.i64 1
    \\    %next = add.i64 %i, %one
    \\    br loop(%next, %acc1)
    \\  exit(%r: i32):
    \\    ret %r
    \\}
    \\
    \\func @vec_sum(%n: i64) -> i32 {
    \\  entry:
    \\    %base = global.addr @arr
    \\    %zero = const.i64 0
    \\    %lane0 = const.i32 0
    \\    %acc0 = splat.v4xi32 %lane0
    \\    br loop(%zero, %acc0)
    \\  loop(%i: i64, %acc: v4xi32):
    \\    %more = icmp.slt.i64 %i, %n
    \\    brif %more, body, exit(%acc)
    \\  body:
    \\    %off = shl.i64 %i, 2
    \\    %p = ptradd %base, %off
    \\    %v = load.v4xi32 %p, align 4
    \\    %acc1 = add.v4xi32 %acc, %v
    \\    %four = const.i64 4
    \\    %next = add.i64 %i, %four
    \\    br loop(%next, %acc1)
    \\  exit(%r: v4xi32):
    \\    %l0 = extract.0 %r
    \\    %l1 = extract.1 %r
    \\    %l2 = extract.2 %r
    \\    %l3 = extract.3 %r
    \\    %s0 = add.i32 %l0, %l1
    \\    %s1 = add.i32 %l2, %l3
    \\    %total = add.i32 %s0, %s1
    \\    ret %total
    \\}
    \\
    \\func @scalar_mul(%n: i64) -> i32 {
    \\  entry:
    \\    %base = global.addr @arr
    \\    %zero = const.i64 0
    \\    %acc0 = const.i32 1
    \\    br loop(%zero, %acc0)
    \\  loop(%i: i64, %acc: i32):
    \\    %more = icmp.slt.i64 %i, %n
    \\    brif %more, body, exit(%acc)
    \\  body:
    \\    %off = shl.i64 %i, 2
    \\    %p = ptradd %base, %off
    \\    %v = load.i32 %p, align 4
    \\    %acc1 = mul.i32 %acc, %v
    \\    %one = const.i64 1
    \\    %next = add.i64 %i, %one
    \\    br loop(%next, %acc1)
    \\  exit(%r: i32):
    \\    ret %r
    \\}
    \\
    \\func @vec_mul(%n: i64) -> i32 {
    \\  entry:
    \\    %base = global.addr @arr
    \\    %zero = const.i64 0
    \\    %lane1 = const.i32 1
    \\    %acc0 = splat.v4xi32 %lane1
    \\    br loop(%zero, %acc0)
    \\  loop(%i: i64, %acc: v4xi32):
    \\    %more = icmp.slt.i64 %i, %n
    \\    brif %more, body, exit(%acc)
    \\  body:
    \\    %off = shl.i64 %i, 2
    \\    %p = ptradd %base, %off
    \\    %v = load.v4xi32 %p, align 4
    \\    %acc1 = mul.v4xi32 %acc, %v
    \\    %four = const.i64 4
    \\    %next = add.i64 %i, %four
    \\    br loop(%next, %acc1)
    \\  exit(%r: v4xi32):
    \\    %l0 = extract.0 %r
    \\    %l1 = extract.1 %r
    \\    %l2 = extract.2 %r
    \\    %l3 = extract.3 %r
    \\    %p0 = mul.i32 %l0, %l1
    \\    %p1 = mul.i32 %l2, %l3
    \\    %total = mul.i32 %p0, %p1
    \\    ret %total
    \\}
    \\
;

test "scalar loop and vectorized loop agree" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const mod = try parseValid(&ctx, loops_source);
    const i64_ty = try ctx.typeInt(64);
    const i32_ty = try ctx.typeInt(32);

    try expectScalarInt(mod.findFunction("scalar_sum").?, &.{intArg(i64_ty, 16)}, i32_ty, 136);
    try expectScalarInt(mod.findFunction("vec_sum").?, &.{intArg(i64_ty, 16)}, i32_ty, 136);
    try expectScalarInt(mod.findFunction("scalar_mul").?, &.{intArg(i64_ty, 8)}, i32_ty, 40320);
    try expectScalarInt(mod.findFunction("vec_mul").?, &.{intArg(i64_ty, 8)}, i32_ty, 40320);
}

test "tuple extraction still works alongside vectors" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const mod = try parseValid(&ctx,
        \\func @tuple_pick(%a: i32, %b: i32) -> i32 {
        \\  entry:
        \\    %t = add.ovf.s.i32 %a, %b
        \\    %v = extract.0 %t
        \\    ret %v
        \\}
    );
    const i32_ty = try ctx.typeInt(32);
    try expectScalarInt(mod.findFunction("tuple_pick").?, &.{ intArg(i32_ty, 40), intArg(i32_ty, 2) }, i32_ty, 42);
}
