const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const types = @import("../../../src/ir/types.zig");
const text = @import("../../../src/ir/text/mod.zig");
const interp = @import("../../../src/interp/mod.zig");
const wide = @import("../../../src/interp/wide.zig");

const gpa = std.testing.allocator;
const Result = interp.Result;
const Type = types.Type;

fn expectScalarBits(result: Result, expected: u128) !void {
    try std.testing.expect(!result.poison);
    try std.testing.expectEqual(expected, result.bits);
}

fn expectTupleResult(
    func: *ir.Function,
    args: []const Result,
    expected_first_bits: u128,
    expected_flag: u1,
) !void {
    var result = try interp.evalFunction(gpa, func, args);
    defer result.deinit(gpa);
    try std.testing.expect(!result.poison);
    try std.testing.expect(result.ty.isTuple());
    try std.testing.expectEqual(@as(usize, 2), result.elements.len);
    try std.testing.expect(!result.elements[0].poison);
    try std.testing.expectEqual(expected_first_bits, result.elements[0].bits);
    try std.testing.expectEqual(@as(u128, expected_flag), result.elements[1].bits);
}

fn expectDecimal(func: *ir.Function, args: []const Result, expected: []const u8) !void {
    var result = try interp.evalFunction(gpa, func, args);
    defer result.deinit(gpa);
    try std.testing.expect(!result.poison);
    const limbs = result.wide orelse return error.MissingWideResult;
    const decimal = try wide.formatDecimal(gpa, result.ty, limbs);
    defer gpa.free(decimal);
    try std.testing.expectEqualStrings(expected, decimal);
}

test "tuple returns calls and extract interpret" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const source =
        \\func @divmod(%a: i64, %b: i64) -> (i64, i64) {
        \\  entry:
        \\    %q = sdiv.safe.i64 %a, %b
        \\    %r = srem.safe.i64 %a, %b
        \\    ret %q, %r
        \\}
        \\func @sum(%a: i64, %b: i64) -> i64 {
        \\  entry:
        \\    %q, %r = call @divmod(%a, %b)
        \\    %s = add.i64 %q, %r
        \\    ret %s
        \\}
    ;
    const module = try text.parseModule(gpa, &ctx, source);
    const i64_ty = try ctx.typeInt(64);
    const divmod = module.findFunction("divmod").?;
    const sum = module.findFunction("sum").?;

    const args = [_]Result{
        Result.fromInt(i64_ty, 17),
        Result.fromInt(i64_ty, 5),
    };
    var tuple = try interp.evalFunction(gpa, divmod, &args);
    defer tuple.deinit(gpa);
    try std.testing.expect(tuple.ty.isTuple());
    try std.testing.expectEqual(@as(usize, 2), tuple.elements.len);
    try std.testing.expectEqual(@as(u128, 3), tuple.elements[0].bits);
    try std.testing.expectEqual(@as(u128, 2), tuple.elements[1].bits);

    const sum_result = try interp.evalFunction(gpa, sum, &args);
    try expectScalarBits(sum_result, 5);

    const zero_args = [_]Result{
        Result.fromInt(i64_ty, 17),
        Result.fromInt(i64_ty, 0),
    };
    var zero_tuple = try interp.evalFunction(gpa, divmod, &zero_args);
    defer zero_tuple.deinit(gpa);
    try std.testing.expectEqual(@as(u128, 0), zero_tuple.elements[0].bits);
    try std.testing.expectEqual(@as(u128, 0), zero_tuple.elements[1].bits);
    const zero_sum = try interp.evalFunction(gpa, sum, &zero_args);
    try expectScalarBits(zero_sum, 0);
}

test "checked overflow and trap arithmetic interpret" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const source =
        \\func @add_ovf_s(%a: i8, %b: i8) -> (i8, i1) {
        \\  entry:
        \\    %r, %o = add.ovf.s.i8 %a, %b
        \\    ret %r, %o
        \\}
        \\func @add_ovf_u(%a: i8, %b: i8) -> (i8, i1) {
        \\  entry:
        \\    %r, %o = add.ovf.u.i8 %a, %b
        \\    ret %r, %o
        \\}
        \\func @sub_ovf_s(%a: i8, %b: i8) -> (i8, i1) {
        \\  entry:
        \\    %r, %o = sub.ovf.s.i8 %a, %b
        \\    ret %r, %o
        \\}
        \\func @sub_ovf_u(%a: i8, %b: i8) -> (i8, i1) {
        \\  entry:
        \\    %r, %o = sub.ovf.u.i8 %a, %b
        \\    ret %r, %o
        \\}
        \\func @mul_ovf_s(%a: i8, %b: i8) -> (i8, i1) {
        \\  entry:
        \\    %r, %o = mul.ovf.s.i8 %a, %b
        \\    ret %r, %o
        \\}
        \\func @mul_ovf_u(%a: i8, %b: i8) -> (i8, i1) {
        \\  entry:
        \\    %r, %o = mul.ovf.u.i8 %a, %b
        \\    ret %r, %o
        \\}
        \\func @add_trap_s(%a: i8, %b: i8) -> i8 {
        \\  entry:
        \\    %r = add.trap.s.i8 %a, %b, trap 42
        \\    ret %r
        \\}
        \\func @add_trap_u(%a: i8, %b: i8) -> i8 {
        \\  entry:
        \\    %r = add.trap.u.i8 %a, %b, trap 42
        \\    ret %r
        \\}
        \\func @sub_trap_u(%a: i8, %b: i8) -> i8 {
        \\  entry:
        \\    %r = sub.trap.u.i8 %a, %b, trap 42
        \\    ret %r
        \\}
        \\func @mul_trap_s(%a: i8, %b: i8) -> i8 {
        \\  entry:
        \\    %r = mul.trap.s.i8 %a, %b, trap 42
        \\    ret %r
        \\}
        \\func @mul_trap_u(%a: i8, %b: i8) -> i8 {
        \\  entry:
        \\    %r = mul.trap.u.i8 %a, %b, trap 42
        \\    ret %r
        \\}
        \\func @poison_trap(%a: i8, %b: i8) -> i8 {
        \\  entry:
        \\    %p = add.i8 %a, %b, nsw
        \\    %r = add.trap.s.i8 %p, %a, trap 42
        \\    ret %r
        \\}
    ;
    const module = try text.parseModule(gpa, &ctx, source);
    const i8_ty = try ctx.typeInt(8);
    const max = Result.fromInt(i8_ty, 127);
    const min = Result.fromInt(i8_ty, -128);
    const one = Result.fromInt(i8_ty, 1);
    const two = Result.fromInt(i8_ty, 2);
    const sixteen = Result.fromInt(i8_ty, 16);
    const neg_one = Result.fromInt(i8_ty, -1);
    const all_ones = Result.fromInt(i8_ty, -1);

    try expectTupleResult(module.findFunction("add_ovf_s").?, &.{ max, one }, 0x80, 1);
    try expectTupleResult(module.findFunction("add_ovf_s").?, &.{ one, two }, 3, 0);
    try expectTupleResult(module.findFunction("add_ovf_u").?, &.{ all_ones, one }, 0, 1);
    try expectTupleResult(module.findFunction("add_ovf_u").?, &.{ Result.fromInt(i8_ty, 200), Result.fromInt(i8_ty, 55) }, 255, 0);
    try expectTupleResult(module.findFunction("sub_ovf_s").?, &.{ min, one }, 0x7f, 1);
    try expectTupleResult(module.findFunction("sub_ovf_u").?, &.{ Result.fromInt(i8_ty, 0), one }, 0xff, 1);
    try expectTupleResult(module.findFunction("mul_ovf_s").?, &.{ sixteen, Result.fromInt(i8_ty, 8) }, 0x80, 1);
    try expectTupleResult(module.findFunction("mul_ovf_s").?, &.{ min, neg_one }, 0x80, 1);
    try expectTupleResult(module.findFunction("mul_ovf_s").?, &.{ Result.fromInt(i8_ty, 15), Result.fromInt(i8_ty, 8) }, 120, 0);
    try expectTupleResult(module.findFunction("mul_ovf_u").?, &.{ sixteen, sixteen }, 0, 1);
    try expectTupleResult(module.findFunction("mul_ovf_u").?, &.{ Result.fromInt(i8_ty, 15), sixteen }, 240, 0);

    const add_trap = module.findFunction("add_trap_s").?;
    try std.testing.expectError(error.Trapped, interp.evalFunction(gpa, add_trap, &.{ max, one }));
    const ok_trap = try interp.evalFunction(gpa, add_trap, &.{ one, two });
    try expectScalarBits(ok_trap, 3);
    try std.testing.expectError(
        error.Trapped,
        interp.evalFunction(gpa, module.findFunction("add_trap_u").?, &.{ all_ones, one }),
    );
    try std.testing.expectError(
        error.Trapped,
        interp.evalFunction(gpa, module.findFunction("sub_trap_u").?, &.{ Result.fromInt(i8_ty, 0), one }),
    );
    try std.testing.expectError(
        error.Trapped,
        interp.evalFunction(gpa, module.findFunction("mul_trap_s").?, &.{ min, neg_one }),
    );
    try std.testing.expectError(
        error.Trapped,
        interp.evalFunction(gpa, module.findFunction("mul_trap_u").?, &.{ sixteen, sixteen }),
    );
    const ok_mul = try interp.evalFunction(gpa, module.findFunction("mul_trap_u").?, &.{ Result.fromInt(i8_ty, 15), sixteen });
    try expectScalarBits(ok_mul, 240);
    try std.testing.expectError(
        error.UndefinedBehavior,
        interp.evalFunction(gpa, module.findFunction("poison_trap").?, &.{ max, one }),
    );
}

test "check bounds check null and trap interpret" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const source =
        \\func @bounds(%i: i64, %len: i64) -> i64 {
        \\  entry:
        \\    check.bounds %i, %len, trap 9
        \\    ret %i
        \\}
        \\func @poison_bounds(%a: i8, %b: i8, %len: i64) -> void {
        \\  entry:
        \\    %p = add.i8 %a, %b, nsw
        \\    %w = zext.i64 %p
        \\    check.bounds %w, %len, trap 9
        \\    ret
        \\}
        \\func @nonnull(%p: ptr) -> i64 {
        \\  entry:
        \\    check.null %p, trap 5
        \\    %z = const.i64 7
        \\    ret %z
        \\}
        \\func @nonnull_ref(%p: ref) -> i64 {
        \\  entry:
        \\    check.null %p, trap 6
        \\    %z = const.i64 8
        \\    ret %z
        \\}
        \\func @poison_null() -> void {
        \\  entry:
        \\    %buf = alloca.i32, align 4
        \\    %off = const.i64 100
        \\    %p = ptradd %buf, %off, inbounds
        \\    check.null %p, trap 5
        \\    ret
        \\}
        \\func @trapped() -> void {
        \\  entry:
        \\    trap 77
        \\}
    ;
    const module = try text.parseModule(gpa, &ctx, source);
    const i64_ty = try ctx.typeInt(64);
    const i8_ty = try ctx.typeInt(8);
    const ptr_ty = try ctx.typePtr(0);
    const ref_ty = try ctx.typeRef();

    const bounds = module.findFunction("bounds").?;
    const ok = try interp.evalFunction(gpa, bounds, &.{ Result.fromInt(i64_ty, 2), Result.fromInt(i64_ty, 5) });
    try expectScalarBits(ok, 2);
    try std.testing.expectError(
        error.Trapped,
        interp.evalFunction(gpa, bounds, &.{ Result.fromInt(i64_ty, 5), Result.fromInt(i64_ty, 5) }),
    );
    try std.testing.expectError(
        error.Trapped,
        interp.evalFunction(gpa, bounds, &.{ Result.fromInt(i64_ty, 0), Result.fromInt(i64_ty, 0) }),
    );
    try std.testing.expectError(
        error.Trapped,
        interp.evalFunction(gpa, bounds, &.{ Result.fromInt(i64_ty, -1), Result.fromInt(i64_ty, 5) }),
    );
    try std.testing.expectError(
        error.UndefinedBehavior,
        interp.evalFunction(gpa, module.findFunction("poison_bounds").?, &.{
            Result.fromInt(i8_ty, 127),
            Result.fromInt(i8_ty, 1),
            Result.fromInt(i64_ty, 5),
        }),
    );

    const nonnull = module.findFunction("nonnull").?;
    const ptr_ok = try interp.evalFunction(gpa, nonnull, &.{Result.fromPtr(ptr_ty, 16)});
    try expectScalarBits(ptr_ok, 7);
    try std.testing.expectError(
        error.Trapped,
        interp.evalFunction(gpa, nonnull, &.{Result.fromPtr(ptr_ty, 0)}),
    );
    const nonnull_ref = module.findFunction("nonnull_ref").?;
    const ref_ok = try interp.evalFunction(gpa, nonnull_ref, &.{Result.fromPtr(ref_ty, 32)});
    try expectScalarBits(ref_ok, 8);
    try std.testing.expectError(
        error.Trapped,
        interp.evalFunction(gpa, nonnull_ref, &.{Result.fromPtr(ref_ty, 0)}),
    );
    try std.testing.expectError(
        error.UndefinedBehavior,
        interp.evalFunction(gpa, module.findFunction("poison_null").?, &.{}),
    );
    try std.testing.expectError(
        error.Trapped,
        interp.evalFunction(gpa, module.findFunction("trapped").?, &.{}),
    );
}

test "safe division interpreter" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const source =
        \\func @udiv_safe(%a: i8, %b: i8) -> i8 {
        \\  entry:
        \\    %r = udiv.safe.i8 %a, %b
        \\    ret %r
        \\}
        \\func @sdiv_safe(%a: i8, %b: i8) -> i8 {
        \\  entry:
        \\    %r = sdiv.safe.i8 %a, %b
        \\    ret %r
        \\}
        \\func @urem_safe(%a: i8, %b: i8) -> i8 {
        \\  entry:
        \\    %r = urem.safe.i8 %a, %b
        \\    ret %r
        \\}
        \\func @srem_safe(%a: i8, %b: i8) -> i8 {
        \\  entry:
        \\    %r = srem.safe.i8 %a, %b
        \\    ret %r
        \\}
        \\func @sdiv_safe_exact(%a: i8, %b: i8) -> i8 {
        \\  entry:
        \\    %r = sdiv.safe.i8 %a, %b, exact
        \\    ret %r
        \\}
        \\func @udiv_safe_exact(%a: i8, %b: i8) -> i8 {
        \\  entry:
        \\    %r = udiv.safe.i8 %a, %b, exact
        \\    ret %r
        \\}
        \\func @wide_sdiv_safe(%a: i256, %b: i256) -> i256 {
        \\  entry:
        \\    %r = sdiv.safe.i256 %a, %b
        \\    ret %r
        \\}
        \\func @wide_sdiv_safe_exact(%a: i256, %b: i256) -> i256 {
        \\  entry:
        \\    %r = sdiv.safe.i256 %a, %b, exact
        \\    ret %r
        \\}
        \\func @wide_udiv_safe(%a: i256, %b: i256) -> i256 {
        \\  entry:
        \\    %r = udiv.safe.i256 %a, %b
        \\    ret %r
        \\}
    ;
    const module = try text.parseModule(gpa, &ctx, source);
    const i8_ty = try ctx.typeInt(8);
    const i256_ty = try ctx.typeInt(256);
    const zero = Result.fromInt(i8_ty, 0);
    const two = Result.fromInt(i8_ty, 2);
    const seven = Result.fromInt(i8_ty, 7);
    const eight = Result.fromInt(i8_ty, 8);
    const neg_seven = Result.fromInt(i8_ty, -7);
    const neg_one = Result.fromInt(i8_ty, -1);
    const min = Result.fromInt(i8_ty, -128);

    for ([_][]const u8{ "udiv_safe", "sdiv_safe", "urem_safe", "srem_safe" }) |name| {
        const func = module.findFunction(name).?;
        const result = try interp.evalFunction(gpa, func, &.{ seven, zero });
        try expectScalarBits(result, 0);
    }
    const udiv = module.findFunction("udiv_safe").?;
    const sdiv = module.findFunction("sdiv_safe").?;
    const urem = module.findFunction("urem_safe").?;
    const srem = module.findFunction("srem_safe").?;

    const uq = try interp.evalFunction(gpa, udiv, &.{ Result.fromInt(i8_ty, -56), Result.fromInt(i8_ty, 3) });
    try expectScalarBits(uq, 66);
    const sq = try interp.evalFunction(gpa, sdiv, &.{ neg_seven, two });
    try expectScalarBits(sq, 0xfd);
    const ur = try interp.evalFunction(gpa, urem, &.{ Result.fromInt(i8_ty, -56), Result.fromInt(i8_ty, 3) });
    try expectScalarBits(ur, 2);
    const sr = try interp.evalFunction(gpa, srem, &.{ neg_seven, two });
    try expectScalarBits(sr, 0xff);
    const min_div = try interp.evalFunction(gpa, sdiv, &.{ min, neg_one });
    try expectScalarBits(min_div, 0);
    const min_rem = try interp.evalFunction(gpa, srem, &.{ min, neg_one });
    try expectScalarBits(min_rem, 0);

    const sdiv_exact = module.findFunction("sdiv_safe_exact").?;
    const poison_exact = try interp.evalFunction(gpa, sdiv_exact, &.{ seven, two });
    try std.testing.expect(poison_exact.poison);
    const good_exact = try interp.evalFunction(gpa, sdiv_exact, &.{ eight, two });
    try expectScalarBits(good_exact, 4);
    const zero_exact = try interp.evalFunction(gpa, sdiv_exact, &.{ seven, zero });
    try expectScalarBits(zero_exact, 0);
    const udiv_exact = module.findFunction("udiv_safe_exact").?;
    const poison_udiv = try interp.evalFunction(gpa, udiv_exact, &.{ seven, two });
    try std.testing.expect(poison_udiv.poison);

    var arg_arena = std.heap.ArenaAllocator.init(gpa);
    defer arg_arena.deinit();
    const aa = arg_arena.allocator();
    const wide_seven = try wide.parseResult(aa, i256_ty, "7");
    const wide_two = try wide.parseResult(aa, i256_ty, "2");
    const wide_zero = try wide.parseResult(aa, i256_ty, "0");
    const wide_min = try wide.parseResult(
        aa,
        i256_ty,
        "-57896044618658097711785492504343953926634992332820282019728792003956564819968",
    );
    const wide_neg_one = try wide.parseResult(aa, i256_ty, "-1");

    const wide_sdiv = module.findFunction("wide_sdiv_safe").?;
    try expectDecimal(wide_sdiv, &.{ wide_seven, wide_zero }, "0");
    try expectDecimal(wide_sdiv, &.{ wide_min, wide_neg_one }, "0");
    try expectDecimal(wide_sdiv, &.{ wide_seven, wide_two }, "3");
    const wide_sdiv_exact = module.findFunction("wide_sdiv_safe_exact").?;
    var wide_poison = try interp.evalFunction(gpa, wide_sdiv_exact, &.{ wide_seven, wide_two });
    defer wide_poison.deinit(gpa);
    try std.testing.expect(wide_poison.poison);
    try expectDecimal(wide_sdiv_exact, &.{ wide_seven, wide_zero }, "0");
    const wide_udiv = module.findFunction("wide_udiv_safe").?;
    try expectDecimal(wide_udiv, &.{ wide_seven, wide_zero }, "0");
    try expectDecimal(wide_udiv, &.{ wide_seven, wide_two }, "3");
}

test "wide checked overflow and traps interpret" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const source =
        \\func @wide_ovf_u(%a: i256, %b: i256) -> (i256, i1) {
        \\  entry:
        \\    %r, %o = add.ovf.u.i256 %a, %b
        \\    ret %r, %o
        \\}
        \\func @wide_ovf_s(%a: i256, %b: i256) -> (i256, i1) {
        \\  entry:
        \\    %r, %o = sub.ovf.s.i256 %a, %b
        \\    ret %r, %o
        \\}
        \\func @wide_trap_s(%a: i256, %b: i256) -> i256 {
        \\  entry:
        \\    %r = add.trap.s.i256 %a, %b, trap 5
        \\    ret %r
        \\}
        \\func @wide_bounds(%i: i256, %len: i256) -> i256 {
        \\  entry:
        \\    check.bounds %i, %len, trap 8
        \\    ret %i
        \\}
    ;
    const module = try text.parseModule(gpa, &ctx, source);
    const i256_ty = try ctx.typeInt(256);
    var arg_arena = std.heap.ArenaAllocator.init(gpa);
    defer arg_arena.deinit();
    const aa = arg_arena.allocator();

    const max_u = try wide.parseResult(
        aa,
        i256_ty,
        "115792089237316195423570985008687907853269984665640564039457584007913129639935",
    );
    const one = try wide.parseResult(aa, i256_ty, "1");
    const zero = try wide.parseResult(aa, i256_ty, "0");
    const max_s = try wide.parseResult(
        aa,
        i256_ty,
        "57896044618658097711785492504343953926634992332820282019728792003956564819967",
    );
    const min_s = try wide.parseResult(
        aa,
        i256_ty,
        "-57896044618658097711785492504343953926634992332820282019728792003956564819968",
    );

    var ovf = try interp.evalFunction(gpa, module.findFunction("wide_ovf_u").?, &.{ max_u, one });
    defer ovf.deinit(gpa);
    try std.testing.expectEqual(@as(u128, 1), ovf.elements[1].bits);
    const zero_decimal = try wide.formatDecimal(gpa, i256_ty, ovf.elements[0].wide.?);
    defer gpa.free(zero_decimal);
    try std.testing.expectEqualStrings("0", zero_decimal);

    var sub_ovf = try interp.evalFunction(gpa, module.findFunction("wide_ovf_s").?, &.{ min_s, one });
    defer sub_ovf.deinit(gpa);
    try std.testing.expectEqual(@as(u128, 1), sub_ovf.elements[1].bits);
    const max_decimal = try wide.formatDecimal(gpa, i256_ty, sub_ovf.elements[0].wide.?);
    defer gpa.free(max_decimal);
    try std.testing.expectEqualStrings(
        "57896044618658097711785492504343953926634992332820282019728792003956564819967",
        max_decimal,
    );

    const wide_trap = module.findFunction("wide_trap_s").?;
    try std.testing.expectError(error.Trapped, interp.evalFunction(gpa, wide_trap, &.{ max_s, one }));
    var ok = try interp.evalFunction(gpa, wide_trap, &.{ max_s, zero });
    defer ok.deinit(gpa);
    try expectDecimalValue(ok, i256_ty, "57896044618658097711785492504343953926634992332820282019728792003956564819967");

    const bounds = module.findFunction("wide_bounds").?;
    const two = try wide.parseResult(aa, i256_ty, "2");
    const five = try wide.parseResult(aa, i256_ty, "5");
    var ok_bounds = try interp.evalFunction(gpa, bounds, &.{ two, five });
    defer ok_bounds.deinit(gpa);
    try expectDecimalValue(ok_bounds, i256_ty, "2");
    try std.testing.expectError(error.Trapped, interp.evalFunction(gpa, bounds, &.{ five, five }));
    try std.testing.expectError(error.Trapped, interp.evalFunction(gpa, bounds, &.{ zero, zero }));
}

fn expectDecimalValue(result: Result, ty: *const Type, expected: []const u8) !void {
    try std.testing.expect(!result.poison);
    const limbs = result.wide orelse return error.MissingWideResult;
    const decimal = try wide.formatDecimal(gpa, ty, limbs);
    defer gpa.free(decimal);
    try std.testing.expectEqualStrings(expected, decimal);
}

test "bf16 arithmetic conversions and memory interpret" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const source =
        \\func @add_bf16(%a: bf16, %b: bf16) -> bf16 {
        \\  entry:
        \\    %r = fadd.bf16 %a, %b
        \\    ret %r
        \\}
        \\func @sub_bf16(%a: bf16, %b: bf16) -> bf16 {
        \\  entry:
        \\    %r = fsub.bf16 %a, %b
        \\    ret %r
        \\}
        \\func @mul_bf16(%a: bf16, %b: bf16) -> bf16 {
        \\  entry:
        \\    %r = fmul.bf16 %a, %b
        \\    ret %r
        \\}
        \\func @div_bf16(%a: bf16, %b: bf16) -> bf16 {
        \\  entry:
        \\    %r = fdiv.bf16 %a, %b
        \\    ret %r
        \\}
        \\func @neg_bf16(%a: bf16) -> bf16 {
        \\  entry:
        \\    %r = fneg.bf16 %a
        \\    ret %r
        \\}
        \\func @abs_bf16(%a: bf16) -> bf16 {
        \\  entry:
        \\    %r = fabs.bf16 %a
        \\    ret %r
        \\}
        \\func @cmp_bf16(%a: bf16, %b: bf16) -> i1 {
        \\  entry:
        \\    %r = fcmp.ogt.bf16 %a, %b
        \\    ret %r
        \\}
        \\func @int_to_bf16(%x: i32) -> bf16 {
        \\  entry:
        \\    %r = sitofp.bf16 %x
        \\    ret %r
        \\}
        \\func @uint_to_bf16(%x: i32) -> bf16 {
        \\  entry:
        \\    %r = uitofp.bf16 %x
        \\    ret %r
        \\}
        \\func @bf16_to_i32(%x: bf16) -> i32 {
        \\  entry:
        \\    %r = fptosi.i32 %x
        \\    ret %r
        \\}
        \\func @bf16_to_ui32(%x: bf16) -> i32 {
        \\  entry:
        \\    %r = fptoui.i32 %x
        \\    ret %r
        \\}
        \\func @bf16_ext_f64(%x: bf16) -> f64 {
        \\  entry:
        \\    %r = fpext.f64 %x
        \\    ret %r
        \\}
        \\func @f32_trunc_bf16(%x: f32) -> bf16 {
        \\  entry:
        \\    %r = fptrunc.bf16 %x
        \\    ret %r
        \\}
        \\func @bf16_const() -> bf16 {
        \\  entry:
        \\    %x = const.bf16 1.5
        \\    ret %x
        \\}
        \\func @bf16_bitcast(%x: bf16) -> i16 {
        \\  entry:
        \\    %r = bitcast.i16 %x
        \\    ret %r
        \\}
        \\func @bf16_from_bits(%x: i16) -> bf16 {
        \\  entry:
        \\    %r = bitcast.bf16 %x
        \\    ret %r
        \\}
        \\func @bf16_mem(%x: bf16) -> bf16 {
        \\  entry:
        \\    %slot = alloca.bf16, align 2
        \\    store.bf16 %slot, %x, align 2
        \\    %v = load.bf16 %slot, align 2
        \\    ret %v
        \\}
    ;
    const module = try text.parseModule(gpa, &ctx, source);
    const bf16_ty = try ctx.typeBf16();
    const f32_ty = try ctx.typeFloat(32);
    const i16_ty = try ctx.typeInt(16);
    const i32_ty = try ctx.typeInt(32);

    const c15 = Result.fromFloat(bf16_ty, 0x3fc0);
    const c225 = Result.fromFloat(bf16_ty, 0x4010);
    const c375 = Result.fromFloat(bf16_ty, 0x4070);
    const chalf = Result.fromFloat(bf16_ty, 0x3f00);

    const add = try interp.evalFunction(gpa, module.findFunction("add_bf16").?, &.{ c15, c225 });
    try expectScalarBits(add, 0x4070);
    const sub = try interp.evalFunction(gpa, module.findFunction("sub_bf16").?, &.{ c375, c15 });
    try expectScalarBits(sub, 0x4010);
    const mul = try interp.evalFunction(gpa, module.findFunction("mul_bf16").?, &.{ c15, c225 });
    try expectScalarBits(mul, 0x4058);
    const div = try interp.evalFunction(gpa, module.findFunction("div_bf16").?, &.{ c15, chalf });
    try expectScalarBits(div, 0x4040);
    const neg = try interp.evalFunction(gpa, module.findFunction("neg_bf16").?, &.{c15});
    try expectScalarBits(neg, 0xbfc0);
    const abs = try interp.evalFunction(gpa, module.findFunction("abs_bf16").?, &.{neg});
    try expectScalarBits(abs, 0x3fc0);
    const cmp = try interp.evalFunction(gpa, module.findFunction("cmp_bf16").?, &.{ c375, c15 });
    try expectScalarBits(cmp, 1);
    const cmp_false = try interp.evalFunction(gpa, module.findFunction("cmp_bf16").?, &.{ c15, c375 });
    try expectScalarBits(cmp_false, 0);

    const int_to = try interp.evalFunction(gpa, module.findFunction("int_to_bf16").?, &.{Result.fromInt(i32_ty, 3)});
    try expectScalarBits(int_to, 0x4040);
    const uint_to = try interp.evalFunction(gpa, module.findFunction("uint_to_bf16").?, &.{Result.fromInt(i32_ty, -1)});
    try expectScalarBits(uint_to, 0x4f80);
    const to_int = try interp.evalFunction(gpa, module.findFunction("bf16_to_i32").?, &.{Result.fromFloat(bf16_ty, 0x4060)});
    try expectScalarBits(to_int, 3);
    const to_uint = try interp.evalFunction(gpa, module.findFunction("bf16_to_ui32").?, &.{Result.fromFloat(bf16_ty, 0x4060)});
    try expectScalarBits(to_uint, 3);
    const ext = try interp.evalFunction(gpa, module.findFunction("bf16_ext_f64").?, &.{c15});
    try expectScalarBits(ext, @as(u128, @as(u64, @bitCast(@as(f64, 1.5)))));
    const trunc = module.findFunction("f32_trunc_bf16").?;
    const round_down = try interp.evalFunction(gpa, trunc, &.{Result.fromFloat(f32_ty, 0x3f808000)});
    try expectScalarBits(round_down, 0x3f80);
    const round_up = try interp.evalFunction(gpa, trunc, &.{Result.fromFloat(f32_ty, 0x3f818000)});
    try expectScalarBits(round_up, 0x3f82);
    const const_res = try interp.evalFunction(gpa, module.findFunction("bf16_const").?, &.{});
    try expectScalarBits(const_res, 0x3fc0);
    const bitcast = try interp.evalFunction(gpa, module.findFunction("bf16_bitcast").?, &.{c15});
    try expectScalarBits(bitcast, 0x3fc0);
    const from_bits = try interp.evalFunction(gpa, module.findFunction("bf16_from_bits").?, &.{Result.fromInt(i16_ty, 0x3fc0)});
    try expectScalarBits(from_bits, 0x3fc0);
    const mem = try interp.evalFunction(gpa, module.findFunction("bf16_mem").?, &.{c225});
    try expectScalarBits(mem, 0x4010);
}

test "ref memory and pointer checks interpret" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const source =
        \\func @ref_roundtrip(%r: ref) -> ref {
        \\  entry:
        \\    %slot = alloca.ref, align 8
        \\    store.ref %slot, %r, align 8
        \\    %v = load.ref %slot, align 8
        \\    ret %v
        \\}
        \\func @ref_ptradd(%r: ref) -> ref {
        \\  entry:
        \\    %off = const.i64 8
        \\    %q = ptradd %r, %off
        \\    ret %q
        \\}
        \\func @ref_null() -> ref {
        \\  entry:
        \\    %n = const.null ref
        \\    ret %n
        \\}
    ;
    const module = try text.parseModule(gpa, &ctx, source);
    const ref_ty = try ctx.typeRef();

    const roundtrip = try interp.evalFunction(gpa, module.findFunction("ref_roundtrip").?, &.{
        Result.fromPtr(ref_ty, 0x1234),
    });
    try expectScalarBits(roundtrip, 0x1234);
    const added = try interp.evalFunction(gpa, module.findFunction("ref_ptradd").?, &.{
        Result.fromPtr(ref_ty, 0x100),
    });
    try expectScalarBits(added, 0x108);
    const null_ref = try interp.evalFunction(gpa, module.findFunction("ref_null").?, &.{});
    try expectScalarBits(null_ref, 0);
}
