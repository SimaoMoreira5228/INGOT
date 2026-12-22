const std = @import("std");
const ir = @import("../../../src/ir/ir.zig");
const types = @import("../../../src/ir/types.zig");
const builder_mod = @import("../../../src/ir/builder.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const interp = @import("../../../src/interp/interp.zig");

const Result = interp.Result;
const gpa = std.testing.allocator;

fn f64Bits(value: f64) u64 {
    return @bitCast(value);
}

fn f32Bits(value: f32) u32 {
    return @bitCast(value);
}

fn f16Bits(value: f16) u16 {
    return @bitCast(value);
}

fn evalFn(func: *ir.Function, args: []const Result) !Result {
    return interp.evalFunction(gpa, func, args);
}

fn expectBits(func: *ir.Function, args: []const Result, expected: u128) !void {
    const result = try evalFn(func, args);
    try std.testing.expect(!result.poison);
    try std.testing.expectEqual(expected, result.bits);
}

fn expectPoison(func: *ir.Function, args: []const Result) !void {
    const result = try evalFn(func, args);
    try std.testing.expect(result.poison);
}

fn expectUb(func: *ir.Function, args: []const Result) !void {
    try std.testing.expectError(error.UndefinedBehavior, evalFn(func, args));
}

fn expectErr(func: *ir.Function, args: []const Result, expected: anyerror) !void {
    try std.testing.expectError(expected, evalFn(func, args));
}

fn makeBinary(
    mod: *ir.Module,
    name: []const u8,
    ty: *const types.Type,
    op: ir.Op,
    flags: ir.Flags,
) !*ir.Function {
    const param_types = [_]*const types.Type{ ty, ty };
    const func = try mod.createFunction(name, .c, &param_types, ty);
    var b = try builder_mod.FunctionBuilder.init(func);
    const value = try b.binary(op, func.params.items[0], func.params.items[1], flags);
    _ = try b.ret(value);
    return func;
}

fn makeFloatBinary(mod: *ir.Module, name: []const u8, ty: *const types.Type, op: ir.Op) !*ir.Function {
    return makeBinary(mod, name, ty, op, .{});
}

fn makeUnary(
    mod: *ir.Module,
    name: []const u8,
    from_ty: *const types.Type,
    to_ty: *const types.Type,
    op: ir.Op,
) !*ir.Function {
    const param_types = [_]*const types.Type{from_ty};
    const func = try mod.createFunction(name, .c, &param_types, to_ty);
    var b = try builder_mod.FunctionBuilder.init(func);
    const value = try b.convert(op, func.params.items[0], to_ty);
    _ = try b.ret(value);
    return func;
}

fn makeFloatUnary(mod: *ir.Module, name: []const u8, ty: *const types.Type, op: ir.Op) !*ir.Function {
    const param_types = [_]*const types.Type{ty};
    const func = try mod.createFunction(name, .c, &param_types, ty);
    var b = try builder_mod.FunctionBuilder.init(func);
    const value = try b.unary(op, func.params.items[0], .{});
    _ = try b.ret(value);
    return func;
}

fn expectInt(func: *ir.Function, args: []const Result, ty: *const types.Type, expected: i128) !void {
    const result = try evalFn(func, args);
    try std.testing.expect(!result.poison);
    try std.testing.expect(result.ty.eql(ty));
    const raw: u128 = @bitCast(expected);
    const mask: u128 = if (ty.bits >= 128) raw else raw & ((@as(u128, 1) << @intCast(ty.bits)) - 1);
    try std.testing.expectEqual(mask, result.bits);
}

test "integer arithmetic and comparisons" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const mod = try ctx.createModule("arith");
    const i64_ty = try ctx.typeInt(64);
    const i8_ty = try ctx.typeInt(8);
    const i32_ty = try ctx.typeInt(32);

    const add = try makeBinary(mod, "add", i64_ty, .add, .{});
    const sub = try makeBinary(mod, "sub", i64_ty, .sub, .{});
    const mul = try makeBinary(mod, "mul", i64_ty, .mul, .{});
    const and_fn = try makeBinary(mod, "and", i64_ty, .and_, .{});
    const or_fn = try makeBinary(mod, "or", i64_ty, .or_, .{});
    const xor_fn = try makeBinary(mod, "xor", i64_ty, .xor, .{});
    const ten = Result.fromInt(i64_ty, 10);
    const three = Result.fromInt(i64_ty, 3);

    try expectInt(add, &.{ ten, three }, i64_ty, 13);
    try expectInt(sub, &.{ ten, three }, i64_ty, 7);
    try expectInt(mul, &.{ ten, three }, i64_ty, 30);
    try expectInt(and_fn, &.{ Result.fromInt(i64_ty, 0xf0), Result.fromInt(i64_ty, 0x3c) }, i64_ty, 0x30);
    try expectInt(or_fn, &.{ Result.fromInt(i64_ty, 0xf0), Result.fromInt(i64_ty, 0x0c) }, i64_ty, 0xfc);
    try expectInt(xor_fn, &.{ Result.fromInt(i64_ty, 0xf0), Result.fromInt(i64_ty, 0x3c) }, i64_ty, 0xcc);

    const add_i8 = try makeBinary(mod, "add_i8", i8_ty, .add, .{});
    try expectInt(add_i8, &.{ Result.fromInt(i8_ty, 127), Result.fromInt(i8_ty, 1) }, i8_ty, -128);
    try expectInt(add_i8, &.{ Result.fromInt(i8_ty, -1), Result.fromInt(i8_ty, 2) }, i8_ty, 1);
    const sub_i8 = try makeBinary(mod, "sub_i8", i8_ty, .sub, .{});
    try expectInt(sub_i8, &.{ Result.fromInt(i8_ty, 0), Result.fromInt(i8_ty, 1) }, i8_ty, -1);

    const i128_ty = try ctx.typeInt(128);
    const mul_i128 = try makeBinary(mod, "mul_i128", i128_ty, .mul, .{});
    try expectInt(
        mul_i128,
        &.{ Result.fromInt(i128_ty, std.math.maxInt(i64)), Result.fromInt(i128_ty, 2) },
        i128_ty,
        @as(i128, std.math.maxInt(i64)) * 2,
    );

    const cmp_param_types = [_]*const types.Type{ i32_ty, i32_ty };
    const cmp_func = try mod.createFunction("cmp_combine", .c, &cmp_param_types, i32_ty);
    var cb = try builder_mod.FunctionBuilder.init(cmp_func);
    const a = cmp_func.params.items[0];
    const rhs = cmp_func.params.items[1];
    const lt = try cb.convert(.zext, try cb.icmp(.slt, a, rhs), i32_ty);
    const ult = try cb.convert(.zext, try cb.icmp(.ult, a, rhs), i32_ty);
    const eq = try cb.convert(.zext, try cb.icmp(.eq, a, rhs), i32_ty);
    const t1 = try cb.binary(.mul, ult, try cb.constInt(i32_ty, 2), .{});
    const t2 = try cb.binary(.mul, eq, try cb.constInt(i32_ty, 4), .{});
    const s1 = try cb.binary(.add, lt, t1, .{});
    _ = try cb.ret(try cb.binary(.add, s1, t2, .{}));

    try expectInt(cmp_func, &.{ Result.fromInt(i32_ty, -1), Result.fromInt(i32_ty, 1) }, i32_ty, 1);
    try expectInt(cmp_func, &.{ Result.fromInt(i32_ty, 1), Result.fromInt(i32_ty, -1) }, i32_ty, 2);
    try expectInt(cmp_func, &.{ Result.fromInt(i32_ty, 5), Result.fromInt(i32_ty, 5) }, i32_ty, 4);
}

test "shifts and poison propagation" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const mod = try ctx.createModule("shifts");
    const i8_ty = try ctx.typeInt(8);
    const shl = try makeBinary(mod, "shl", i8_ty, .shl, .{});
    const lshr = try makeBinary(mod, "lshr", i8_ty, .lshr, .{});
    const ashr = try makeBinary(mod, "ashr", i8_ty, .ashr, .{});

    try expectInt(shl, &.{ Result.fromInt(i8_ty, 1), Result.fromInt(i8_ty, 3) }, i8_ty, 8);
    try expectInt(lshr, &.{ Result.fromInt(i8_ty, -128), Result.fromInt(i8_ty, 7) }, i8_ty, 1);
    try expectInt(ashr, &.{ Result.fromInt(i8_ty, -8), Result.fromInt(i8_ty, 2) }, i8_ty, -2);
    try expectInt(ashr, &.{ Result.fromInt(i8_ty, 8), Result.fromInt(i8_ty, 2) }, i8_ty, 2);
    try expectPoison(shl, &.{ Result.fromInt(i8_ty, 1), Result.fromInt(i8_ty, 8) });

    const shl_nsw = try makeBinary(mod, "shl_nsw", i8_ty, .shl, .{ .nsw = true });
    const shl_nuw = try makeBinary(mod, "shl_nuw", i8_ty, .shl, .{ .nuw = true });
    const r_nuw = try evalFn(shl_nuw, &.{ Result.fromInt(i8_ty, 64), Result.fromInt(i8_ty, 1) });
    try std.testing.expect(!r_nuw.poison);
    try std.testing.expectEqual(@as(u128, 128), r_nuw.bits);
    try expectPoison(shl_nsw, &.{ Result.fromInt(i8_ty, 64), Result.fromInt(i8_ty, 1) });
    try expectPoison(shl_nuw, &.{ Result.fromInt(i8_ty, 128), Result.fromInt(i8_ty, 1) });

    const lshr_exact = try makeBinary(mod, "lshr_exact", i8_ty, .lshr, .{ .exact = true });
    const ashr_exact = try makeBinary(mod, "ashr_exact", i8_ty, .ashr, .{ .exact = true });
    try expectPoison(lshr_exact, &.{ Result.fromInt(i8_ty, 3), Result.fromInt(i8_ty, 1) });
    try expectBits(ashr_exact, &.{ Result.fromInt(i8_ty, -8), Result.fromInt(i8_ty, 2) }, 0xfe);

    const add_nsw = try makeBinary(mod, "add_nsw", i8_ty, .add, .{ .nsw = true });
    const add_nuw = try makeBinary(mod, "add_nuw", i8_ty, .add, .{ .nuw = true });
    try expectPoison(add_nsw, &.{ Result.fromInt(i8_ty, 127), Result.fromInt(i8_ty, 1) });
    try expectPoison(add_nuw, &.{ Result.fromInt(i8_ty, -1), Result.fromInt(i8_ty, 1) });

    const sub_nsw = try makeBinary(mod, "sub_nsw", i8_ty, .sub, .{ .nsw = true });
    try expectPoison(sub_nsw, &.{ Result.fromInt(i8_ty, 0), Result.fromInt(i8_ty, -128) });

    const mul_nsw = try makeBinary(mod, "mul_nsw", i8_ty, .mul, .{ .nsw = true });
    const mul_nuw = try makeBinary(mod, "mul_nuw", i8_ty, .mul, .{ .nuw = true });
    try expectPoison(mul_nsw, &.{ Result.fromInt(i8_ty, -128), Result.fromInt(i8_ty, -1) });
    try expectPoison(mul_nuw, &.{ Result.fromInt(i8_ty, 16), Result.fromInt(i8_ty, 16) });
    const mul_ok = try evalFn(mul_nuw, &.{ Result.fromInt(i8_ty, 15), Result.fromInt(i8_ty, 16) });
    try std.testing.expect(!mul_ok.poison);

    const param_types = [_]*const types.Type{ i8_ty, i8_ty };
    const freeze_func = try mod.createFunction("freeze_sum", .c, &param_types, i8_ty);
    var b = try builder_mod.FunctionBuilder.init(freeze_func);
    const sum = try b.binary(.add, freeze_func.params.items[0], freeze_func.params.items[1], .{ .nsw = true });
    _ = try b.ret(try b.freeze(sum));

    try expectBits(freeze_func, &.{ Result.fromInt(i8_ty, 127), Result.fromInt(i8_ty, 1) }, 0);
    try expectBits(freeze_func, &.{ Result.fromInt(i8_ty, 2), Result.fromInt(i8_ty, 3) }, 5);
}

test "division and remainder" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const mod = try ctx.createModule("div");
    const i8_ty = try ctx.typeInt(8);
    const udiv = try makeBinary(mod, "udiv", i8_ty, .udiv, .{});
    const sdiv = try makeBinary(mod, "sdiv", i8_ty, .sdiv, .{});
    const urem = try makeBinary(mod, "urem", i8_ty, .urem, .{});
    const srem = try makeBinary(mod, "srem", i8_ty, .srem, .{});

    try expectInt(udiv, &.{ Result.fromInt(i8_ty, -56), Result.fromInt(i8_ty, 3) }, i8_ty, 66);
    try expectInt(sdiv, &.{ Result.fromInt(i8_ty, -7), Result.fromInt(i8_ty, 2) }, i8_ty, -3);
    try expectInt(urem, &.{ Result.fromInt(i8_ty, -56), Result.fromInt(i8_ty, 3) }, i8_ty, 2);
    try expectInt(srem, &.{ Result.fromInt(i8_ty, -7), Result.fromInt(i8_ty, 2) }, i8_ty, -1);

    const zero = Result.fromInt(i8_ty, 0);
    const one = Result.fromInt(i8_ty, 1);
    try expectUb(udiv, &.{ one, zero });
    try expectUb(sdiv, &.{ one, zero });
    try expectUb(urem, &.{ one, zero });
    try expectUb(srem, &.{ one, zero });
    const min = Result.fromInt(i8_ty, -128);
    const neg_one = Result.fromInt(i8_ty, -1);
    try expectUb(sdiv, &.{ min, neg_one });
    try expectUb(srem, &.{ min, neg_one });

    const udiv_exact = try makeBinary(mod, "udiv_exact", i8_ty, .udiv, .{ .exact = true });
    const sdiv_exact = try makeBinary(mod, "sdiv_exact", i8_ty, .sdiv, .{ .exact = true });
    try expectPoison(udiv_exact, &.{ Result.fromInt(i8_ty, 7), Result.fromInt(i8_ty, 2) });
    const good_udiv = try evalFn(udiv_exact, &.{ Result.fromInt(i8_ty, 8), Result.fromInt(i8_ty, 2) });
    try std.testing.expect(!good_udiv.poison);
    try expectPoison(sdiv_exact, &.{ Result.fromInt(i8_ty, -7), Result.fromInt(i8_ty, 2) });

    const poison_types = [_]*const types.Type{ i8_ty, i8_ty };
    const poison_div_func = try mod.createFunction("poison_divisor", .c, &poison_types, i8_ty);
    var pb = try builder_mod.FunctionBuilder.init(poison_div_func);
    const divisor = try pb.binary(.add, poison_div_func.params.items[0], poison_div_func.params.items[1], .{ .nsw = true });
    _ = try pb.ret(try pb.binary(.udiv, poison_div_func.params.items[0], divisor, .{}));
    try expectUb(poison_div_func, &.{ Result.fromInt(i8_ty, 127), Result.fromInt(i8_ty, 1) });
}

test "select and freeze poison" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const mod = try ctx.createModule("select");
    const i1_ty = try ctx.typeInt(1);
    const i8_ty = try ctx.typeInt(8);
    const param_types = [_]*const types.Type{ i1_ty, i8_ty, i8_ty };
    const sel_func = try mod.createFunction("select", .c, &param_types, i8_ty);
    var sb = try builder_mod.FunctionBuilder.init(sel_func);
    _ = try sb.ret(try sb.select(sel_func.params.items[0], sel_func.params.items[1], sel_func.params.items[2]));

    try expectInt(sel_func, &.{
        Result.fromInt(i1_ty, 1),
        Result.fromInt(i8_ty, 5),
        Result.fromInt(i8_ty, 6),
    }, i8_ty, 5);
    try expectInt(sel_func, &.{
        Result.fromInt(i1_ty, 0),
        Result.fromInt(i8_ty, 5),
        Result.fromInt(i8_ty, 6),
    }, i8_ty, 6);

    const poison_cond_types = [_]*const types.Type{ i8_ty, i8_ty, i8_ty, i8_ty };
    const poison_cond_func = try mod.createFunction("poison_cond", .c, &poison_cond_types, i8_ty);
    var pc = try builder_mod.FunctionBuilder.init(poison_cond_func);
    const poison_i1 = try pc.binary(.add, poison_cond_func.params.items[0], poison_cond_func.params.items[1], .{ .nsw = true });
    const cond_poison = try pc.icmp(.eq, poison_i1, poison_i1);
    const selected = try pc.select(cond_poison, poison_cond_func.params.items[2], poison_cond_func.params.items[3]);
    _ = try pc.ret(selected);
    try expectPoison(poison_cond_func, &.{
        Result.fromInt(i8_ty, 127),
        Result.fromInt(i8_ty, 1),
        Result.fromInt(i8_ty, 5),
        Result.fromInt(i8_ty, 6),
    });

    const arm_types = [_]*const types.Type{ i8_ty, i8_ty };
    const arm_func = try mod.createFunction("poison_arm", .c, &arm_types, i8_ty);
    var ab = try builder_mod.FunctionBuilder.init(arm_func);
    const poison_arm = try ab.binary(.add, arm_func.params.items[0], arm_func.params.items[1], .{ .nsw = true });
    const true_cond = try ab.constInt(i1_ty, 1);
    _ = try ab.ret(try ab.select(true_cond, try ab.constInt(i8_ty, 5), poison_arm));
    try expectBits(arm_func, &.{ Result.fromInt(i8_ty, 127), Result.fromInt(i8_ty, 1) }, 5);

    const poison_arm_func = try mod.createFunction("poison_arm_selected", .c, &arm_types, i8_ty);
    var pab = try builder_mod.FunctionBuilder.init(poison_arm_func);
    const p_arm = try pab.binary(.add, poison_arm_func.params.items[0], poison_arm_func.params.items[1], .{ .nsw = true });
    const zero_cond = try pab.constInt(i1_ty, 0);
    _ = try pab.ret(try pab.select(zero_cond, try pab.constInt(i8_ty, 5), p_arm));
    try expectPoison(poison_arm_func, &.{ Result.fromInt(i8_ty, 127), Result.fromInt(i8_ty, 1) });
}

test "conversions" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const mod = try ctx.createModule("conv");
    const i8_ty = try ctx.typeInt(8);
    const i32_ty = try ctx.typeInt(32);
    const i64_ty = try ctx.typeInt(64);
    const f16_ty = try ctx.typeFloat(16);
    const f32_ty = try ctx.typeFloat(32);
    const f64_ty = try ctx.typeFloat(64);

    const sext = try makeUnary(mod, "sext", i8_ty, i32_ty, .sext);
    const zext = try makeUnary(mod, "zext", i8_ty, i32_ty, .zext);
    const trunc = try makeUnary(mod, "trunc", i32_ty, i8_ty, .trunc);
    try expectInt(sext, &.{Result.fromInt(i8_ty, -1)}, i32_ty, -1);
    try expectInt(zext, &.{Result.fromInt(i8_ty, -1)}, i32_ty, 255);
    try expectInt(trunc, &.{Result.fromInt(i32_ty, 0x123456ff)}, i8_ty, -1);

    const bitcast_i2f = try makeUnary(mod, "bitcast_i2f", i32_ty, f32_ty, .bitcast);
    const bitcast_f2i = try makeUnary(mod, "bitcast_f2i", f32_ty, i32_ty, .bitcast);
    const one_f32_bits: u32 = f32Bits(1.0);
    try expectBits(bitcast_i2f, &.{Result.fromInt(i32_ty, @intCast(one_f32_bits))}, one_f32_bits);
    try expectBits(bitcast_f2i, &.{Result.fromFloat(f32_ty, one_f32_bits)}, one_f32_bits);

    const sitofp = try makeUnary(mod, "sitofp", i8_ty, f64_ty, .sitofp);
    const uitofp = try makeUnary(mod, "uitofp", i8_ty, f64_ty, .uitofp);
    try expectBits(sitofp, &.{Result.fromInt(i8_ty, -1)}, f64Bits(-1.0));
    try expectBits(uitofp, &.{Result.fromInt(i8_ty, -1)}, f64Bits(255.0));

    const fptosi = try makeUnary(mod, "fptosi", f64_ty, i32_ty, .fptosi);
    const fptoui = try makeUnary(mod, "fptoui", f64_ty, i32_ty, .fptoui);
    try expectBits(fptosi, &.{Result.fromFloat(f64_ty, f64Bits(-3.9))}, @as(u32, @bitCast(@as(i32, -3))));
    try expectBits(fptoui, &.{Result.fromFloat(f64_ty, f64Bits(3.9))}, 3);

    const fptosi_i8 = try makeUnary(mod, "fptosi_i8", f64_ty, i8_ty, .fptosi);
    try expectUb(fptosi_i8, &.{Result.fromFloat(f64_ty, f64Bits(128.0))});
    try expectUb(fptosi_i8, &.{Result.fromFloat(f64_ty, f64Bits(std.math.nan(f64)))});
    try expectUb(fptoui, &.{Result.fromFloat(f64_ty, f64Bits(-1.0))});

    const fpext = try makeUnary(mod, "fpext", f32_ty, f64_ty, .fpext);
    const fptrunc = try makeUnary(mod, "fptrunc", f64_ty, f32_ty, .fptrunc);
    try expectBits(fpext, &.{Result.fromFloat(f32_ty, f32Bits(1.5))}, f64Bits(1.5));
    try expectBits(fptrunc, &.{Result.fromFloat(f64_ty, f64Bits(1.5))}, f32Bits(1.5));

    const f16_ext = try makeUnary(mod, "f16_to_f64", f16_ty, f64_ty, .fpext);
    try expectBits(f16_ext, &.{Result.fromFloat(f16_ty, f16Bits(1.5))}, f64Bits(1.5));
    const i64_to_f16 = try makeUnary(mod, "i64_to_f16", i64_ty, f16_ty, .sitofp);
    try expectBits(i64_to_f16, &.{Result.fromInt(i64_ty, 3)}, f16Bits(3.0));
}

test "floats and fcmp" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const mod = try ctx.createModule("float");
    const f16_ty = try ctx.typeFloat(16);
    const f32_ty = try ctx.typeFloat(32);
    const f64_ty = try ctx.typeFloat(64);
    const i1_ty = try ctx.typeInt(1);

    const fadd64 = try makeFloatBinary(mod, "fadd64", f64_ty, .fadd);
    const fsub64 = try makeFloatBinary(mod, "fsub64", f64_ty, .fsub);
    const fmul64 = try makeFloatBinary(mod, "fmul64", f64_ty, .fmul);
    const fdiv64 = try makeFloatBinary(mod, "fdiv64", f64_ty, .fdiv);
    const two = Result.fromFloat(f64_ty, f64Bits(2.0));
    const three = Result.fromFloat(f64_ty, f64Bits(3.0));
    try expectBits(fadd64, &.{ two, three }, f64Bits(5.0));
    try expectBits(fsub64, &.{ two, three }, f64Bits(-1.0));
    try expectBits(fmul64, &.{ two, three }, f64Bits(6.0));
    try expectBits(fdiv64, &.{ two, three }, f64Bits(2.0 / 3.0));

    const fadd32 = try makeFloatBinary(mod, "fadd32", f32_ty, .fadd);
    try expectBits(fadd32, &.{
        Result.fromFloat(f32_ty, f32Bits(2.0)),
        Result.fromFloat(f32_ty, f32Bits(3.0)),
    }, f32Bits(5.0));

    const fadd16 = try makeFloatBinary(mod, "fadd16", f16_ty, .fadd);
    try expectBits(fadd16, &.{
        Result.fromFloat(f16_ty, f16Bits(1.5)),
        Result.fromFloat(f16_ty, f16Bits(2.25)),
    }, f16Bits(3.75));

    const fneg = try makeFloatUnary(mod, "fneg", f64_ty, .fneg);
    const fabs_fn = try makeFloatUnary(mod, "fabs", f64_ty, .fabs);
    const pos_one = Result.fromFloat(f64_ty, f64Bits(1.0));
    const neg_one = Result.fromFloat(f64_ty, f64Bits(-1.0));
    try expectBits(fneg, &.{pos_one}, f64Bits(-1.0));
    try expectBits(fabs_fn, &.{neg_one}, f64Bits(1.0));

    const preds = [_]ir.CmpPred{ .oeq, .one, .olt, .ole, .ogt, .oge, .ord, .uno };
    const param_types = [_]*const types.Type{ f64_ty, f64_ty };
    var funcs: [preds.len]*ir.Function = undefined;
    var names: [preds.len][16]u8 = undefined;
    for (preds, 0..) |pred, i| {
        const name = try std.fmt.bufPrint(&names[i], "fcmp_{d}", .{i});
        const func = try mod.createFunction(name, .c, &param_types, i1_ty);
        var b = try builder_mod.FunctionBuilder.init(func);
        _ = try b.ret(try b.fcmp(pred, func.params.items[0], func.params.items[1]));
        funcs[i] = func;
    }

    const nan = Result.fromFloat(f64_ty, f64Bits(std.math.nan(f64)));
    const expected_ordered = [_]u128{ 0, 1, 1, 1, 0, 0, 1, 0 };
    const expected_unordered = [_]u128{ 0, 0, 0, 0, 0, 0, 0, 1 };
    for (funcs, 0..) |func, i| {
        try expectBits(func, &.{ pos_one, two }, expected_ordered[i]);
        try expectBits(func, &.{ nan, pos_one }, expected_unordered[i]);
    }
    try expectBits(funcs[0], &.{ pos_one, pos_one }, 1);
    try expectBits(funcs[1], &.{ pos_one, pos_one }, 0);
}

test "memory alloca load store ptradd" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const mod = try ctx.createModule("memory");
    const i8_ty = try ctx.typeInt(8);
    const i32_ty = try ctx.typeInt(32);
    const i64_ty = try ctx.typeInt(64);
    const ptr_ty = try ctx.typePtr(0);
    const i1_ty = try ctx.typeInt(1);
    const mem = ir.MemoryInfo{ .alignment = 4 };

    const roundtrip = try mod.createFunction("roundtrip", .c, &.{}, i64_ty);
    var b = try builder_mod.FunctionBuilder.init(roundtrip);
    const buf = try b.alloca(i32_ty, try b.constInt(i64_ty, 2), 4);
    const p0 = try b.ptradd(buf, try b.constInt(i64_ty, 0), true);
    const p1 = try b.ptradd(buf, try b.constInt(i64_ty, 4), true);
    _ = try b.store(p0, try b.constInt(i32_ty, 0x11223344), mem);
    _ = try b.store(p1, try b.constInt(i32_ty, 0x55667788), mem);
    const loaded = try b.load(i32_ty, p1, mem);
    _ = try b.ret(try b.convert(.zext, loaded, i64_ty));
    try expectBits(roundtrip, &.{}, 0x55667788);

    const byte_load = try mod.createFunction("byte_load", .c, &.{}, i64_ty);
    var bb = try builder_mod.FunctionBuilder.init(byte_load);
    const buf2 = try bb.alloca(i32_ty, null, 4);
    _ = try bb.store(buf2, try bb.constInt(i32_ty, 0x11223344), mem);
    const pb1 = try bb.ptradd(buf2, try bb.constInt(i64_ty, 1), true);
    const low = try bb.load(i8_ty, pb1, .{ .alignment = 1 });
    _ = try bb.ret(try bb.convert(.zext, low, i64_ty));
    try expectBits(byte_load, &.{}, 0x33);

    const uninit = try mod.createFunction("uninit", .c, &.{}, i32_ty);
    var ub = try builder_mod.FunctionBuilder.init(uninit);
    const ubuf = try ub.alloca(i32_ty, try ub.constInt(i64_ty, 2), 8);
    const uptr = try ub.ptradd(ubuf, try ub.constInt(i64_ty, 4), true);
    _ = try ub.ret(try ub.load(i32_ty, uptr, mem));
    try expectBits(uninit, &.{}, 0);

    const neg_off = try mod.createFunction("neg_offset", .c, &.{}, i32_ty);
    var nb = try builder_mod.FunctionBuilder.init(neg_off);
    const nbuf = try nb.alloca(i32_ty, try nb.constInt(i64_ty, 2), 4);
    _ = try nb.store(nbuf, try nb.constInt(i32_ty, 77), mem);
    const np1 = try nb.ptradd(nbuf, try nb.constInt(i64_ty, 4), true);
    const np0 = try nb.ptradd(np1, try nb.constInt(i64_ty, -4), true);
    _ = try nb.ret(try nb.load(i32_ty, np0, mem));
    try expectBits(neg_off, &.{}, 77);

    const oob_load = try mod.createFunction("oob_load", .c, &.{}, i32_ty);
    var ob = try builder_mod.FunctionBuilder.init(oob_load);
    const obuf = try ob.alloca(i32_ty, null, 4);
    const optr = try ob.ptradd(obuf, try ob.constInt(i64_ty, 4), false);
    _ = try ob.ret(try ob.load(i32_ty, optr, mem));
    try expectErr(oob_load, &.{}, error.InvalidMemoryAccess);

    const oob_store = try mod.createFunction("oob_store", .c, &.{}, i32_ty);
    var osb = try builder_mod.FunctionBuilder.init(oob_store);
    const osbuf = try osb.alloca(i32_ty, null, 4);
    const osptr = try osb.ptradd(osbuf, try osb.constInt(i64_ty, 4), false);
    _ = try osb.store(osptr, try osb.constInt(i32_ty, 1), mem);
    _ = try osb.ret(try osb.constInt(i32_ty, 0));
    try expectErr(oob_store, &.{}, error.InvalidMemoryAccess);

    const inbounds_bad = try mod.createFunction("inbounds_bad", .c, &.{}, i64_ty);
    var ib = try builder_mod.FunctionBuilder.init(inbounds_bad);
    const ibuf = try ib.alloca(i32_ty, null, 4);
    const iptr = try ib.ptradd(ibuf, try ib.constInt(i64_ty, 100), true);
    const ifrozen = try ib.freeze(iptr);
    _ = try ib.ret(try ib.convert(.bitcast, ifrozen, i64_ty));
    try expectBits(inbounds_bad, &.{}, 0);

    const aligned_fn = try mod.createFunction("aligned", .c, &.{}, ptr_ty);
    var alb = try builder_mod.FunctionBuilder.init(aligned_fn);
    _ = try alb.ret(try alb.alloca(i32_ty, null, 64));
    const aligned_result = try evalFn(aligned_fn, &.{});
    try std.testing.expect(aligned_result.bits != 0);
    try std.testing.expectEqual(@as(u128, 0), aligned_result.bits % 64);

    const cmp_param_types = [_]*const types.Type{ ptr_ty, ptr_ty };
    const ptr_cmp = try mod.createFunction("ptr_cmp", .c, &cmp_param_types, i1_ty);
    var pcb = try builder_mod.FunctionBuilder.init(ptr_cmp);
    _ = try pcb.ret(try pcb.icmp(.ult, ptr_cmp.params.items[0], ptr_cmp.params.items[1]));
    try expectBits(ptr_cmp, &.{ Result.fromPtr(ptr_ty, 0), Result.fromPtr(ptr_ty, 8) }, 1);
    try expectBits(ptr_cmp, &.{ Result.fromPtr(ptr_ty, 8), Result.fromPtr(ptr_ty, 8) }, 0);
}

test "loops and block params" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const mod = try ctx.createModule("loops");
    const i64_ty = try ctx.typeInt(64);

    const sum_param_types = [_]*const types.Type{i64_ty};
    const sum_func = try mod.createFunction("sum", .c, &sum_param_types, i64_ty);
    var sb = try builder_mod.FunctionBuilder.init(sum_func);
    const n = sum_func.params.items[0];
    const entry = sum_func.entry.?;
    const head = try sb.newBlock("head");
    const body = try sb.newBlock("body");
    const exit = try sb.newBlock("exit");
    const i_param = try head.addParam(i64_ty, "i");
    const acc_param = try head.addParam(i64_ty, "acc");
    const exit_param = try exit.addParam(i64_ty, "result");

    sb.at(entry);
    const zero = try sb.constInt(i64_ty, 0);
    _ = try sb.brArgs(head, &.{ zero, zero });

    sb.at(head);
    const cond = try sb.icmp(.slt, i_param, n);
    _ = try sb.brifArgs(cond, body, &.{}, exit, &.{acc_param});

    sb.at(body);
    const acc_next = try sb.binary(.add, acc_param, i_param, .{});
    const i_next = try sb.binary(.add, i_param, try sb.constInt(i64_ty, 1), .{});
    _ = try sb.brArgs(head, &.{ i_next, acc_next });

    sb.at(exit);
    _ = try sb.ret(exit_param);

    try verifier.verifyModule(gpa, mod);
    try expectInt(sum_func, &.{Result.fromInt(i64_ty, 10)}, i64_ty, 45);
    try expectInt(sum_func, &.{Result.fromInt(i64_ty, 0)}, i64_ty, 0);
    try expectInt(sum_func, &.{Result.fromInt(i64_ty, 1)}, i64_ty, 0);
    try expectInt(sum_func, &.{Result.fromInt(i64_ty, 5)}, i64_ty, 10);

    const swap_func = try mod.createFunction("swap_loop", .c, &.{}, i64_ty);
    var swb = try builder_mod.FunctionBuilder.init(swap_func);
    const sw_entry = swap_func.entry.?;
    const sw_loop = try swb.newBlock("loop");
    const sw_exit = try swb.newBlock("exit");
    const a_param = try sw_loop.addParam(i64_ty, "a");
    const b_param = try sw_loop.addParam(i64_ty, "b");
    const count_param = try sw_loop.addParam(i64_ty, "count");
    const sw_exit_param = try sw_exit.addParam(i64_ty, "result");

    swb.at(sw_entry);
    const c_one = try swb.constInt(i64_ty, 1);
    const c_two = try swb.constInt(i64_ty, 2);
    _ = try swb.brArgs(sw_loop, &.{ c_one, c_two, c_one });

    swb.at(sw_loop);
    const sw_zero = try swb.constInt(i64_ty, 0);
    const sw_cond = try swb.icmp(.sgt, count_param, sw_zero);
    const count_next = try swb.binary(.sub, count_param, c_one, .{});
    _ = try swb.brifArgs(sw_cond, sw_loop, &.{ b_param, a_param, count_next }, sw_exit, &.{a_param});

    swb.at(sw_exit);
    _ = try swb.ret(sw_exit_param);

    try verifier.verifyModule(gpa, mod);
    try expectInt(swap_func, &.{}, i64_ty, 2);
}

test "recursion factorial and fib" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const mod = try ctx.createModule("rec");
    const i64_ty = try ctx.typeInt(64);
    const param_types = [_]*const types.Type{i64_ty};

    const fact = try mod.createFunction("fact", .c, &param_types, i64_ty);
    var fb = try builder_mod.FunctionBuilder.init(fact);
    const n = fact.params.items[0];
    const base = try fb.newBlock("base");
    const rec = try fb.newBlock("rec");
    const one = try fb.constInt(i64_ty, 1);
    _ = try fb.brif(try fb.icmp(.sle, n, one), base, rec);

    fb.at(base);
    _ = try fb.ret(one);

    fb.at(rec);
    const n1 = try fb.binary(.sub, n, one, .{});
    const call_res = try fb.call(.{ .function = fact }, &.{n1}, i64_ty, .c);
    _ = try fb.ret(try fb.binary(.mul, n, call_res, .{}));

    const fib = try mod.createFunction("fib", .c, &param_types, i64_ty);
    var fibb = try builder_mod.FunctionBuilder.init(fib);
    const fn_param = fib.params.items[0];
    const fib_base = try fibb.newBlock("base");
    const fib_rec = try fibb.newBlock("rec");
    const fib_one = try fibb.constInt(i64_ty, 1);
    _ = try fibb.brif(try fibb.icmp(.sle, fn_param, fib_one), fib_base, fib_rec);

    fibb.at(fib_base);
    _ = try fibb.ret(fn_param);

    fibb.at(fib_rec);
    const fn1 = try fibb.binary(.sub, fn_param, fib_one, .{});
    const fn2 = try fibb.binary(.sub, fn_param, try fibb.constInt(i64_ty, 2), .{});
    const c1 = try fibb.call(.{ .function = fib }, &.{fn1}, i64_ty, .c);
    const c2 = try fibb.call(.{ .function = fib }, &.{fn2}, i64_ty, .c);
    _ = try fibb.ret(try fibb.binary(.add, c1, c2, .{}));

    try verifier.verifyModule(gpa, mod);
    try expectInt(fact, &.{Result.fromInt(i64_ty, 0)}, i64_ty, 1);
    try expectInt(fact, &.{Result.fromInt(i64_ty, 1)}, i64_ty, 1);
    try expectInt(fact, &.{Result.fromInt(i64_ty, 5)}, i64_ty, 120);
    try expectInt(fact, &.{Result.fromInt(i64_ty, 10)}, i64_ty, 3628800);
    try expectInt(fib, &.{Result.fromInt(i64_ty, 0)}, i64_ty, 0);
    try expectInt(fib, &.{Result.fromInt(i64_ty, 1)}, i64_ty, 1);
    try expectInt(fib, &.{Result.fromInt(i64_ty, 10)}, i64_ty, 55);

    const void_ty = try ctx.typeVoid();
    const infinite = try mod.createFunction("infinite", .c, &.{}, void_ty);
    var ib = try builder_mod.FunctionBuilder.init(infinite);
    _ = try ib.call(.{ .function = infinite }, &.{}, void_ty, .c);
    _ = try ib.ret(null);
    try expectErr(infinite, &.{}, error.StackOverflow);
}

test "error cases and poison boundaries" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const mod = try ctx.createModule("errors");
    const i8_ty = try ctx.typeInt(8);
    const i32_ty = try ctx.typeInt(32);
    const i64_ty = try ctx.typeInt(64);
    const void_ty = try ctx.typeVoid();
    const ptr_ty = try ctx.typePtr(0);

    const param_types = [_]*const types.Type{i64_ty};
    const one_arg = try mod.createFunction("one_arg", .c, &param_types, i64_ty);
    var ob = try builder_mod.FunctionBuilder.init(one_arg);
    _ = try ob.ret(one_arg.params.items[0]);
    try expectErr(one_arg, &.{}, error.ArgumentCountMismatch);
    try expectErr(one_arg, &.{Result.fromInt(i32_ty, 1)}, error.ArgumentTypeMismatch);

    const missing_entry = try mod.createFunction("missing_entry", .c, &.{}, void_ty);
    _ = try missing_entry.createBlock("entry");
    missing_entry.entry = null;
    try expectErr(missing_entry, &.{}, error.MissingEntry);

    const missing_term = try mod.createFunction("missing_term", .c, &.{}, void_ty);
    _ = try missing_term.createBlock("entry");
    try expectErr(missing_term, &.{}, error.MissingTerminator);

    const unreach = try mod.createFunction("unreach", .c, &.{}, void_ty);
    var urb = try builder_mod.FunctionBuilder.init(unreach);
    _ = try urb.unreachable_();
    try expectErr(unreach, &.{}, error.Unreachable);

    const ext_call = try mod.createFunction("ext_call", .c, &.{}, void_ty);
    var eb = try builder_mod.FunctionBuilder.init(ext_call);
    _ = try eb.call(.{ .symbol = "unknown_external" }, &.{}, void_ty, .c);
    _ = try eb.ret(null);
    try expectErr(ext_call, &.{}, error.UnsupportedExternalCall);

    const trap_call = try mod.createFunction("trap_call", .c, &.{}, void_ty);
    var tb = try builder_mod.FunctionBuilder.init(trap_call);
    _ = try tb.call(.{ .symbol = "llvm.trap" }, &.{}, void_ty, .c);
    _ = try tb.ret(null);
    try expectUb(trap_call, &.{});

    const indirect_param_types = [_]*const types.Type{ptr_ty};
    const indirect_call = try mod.createFunction("indirect_call", .c, &indirect_param_types, void_ty);
    var icb = try builder_mod.FunctionBuilder.init(indirect_call);
    _ = try icb.callIndirect(indirect_call.params.items[0], &.{}, void_ty, .c);
    _ = try icb.ret(null);
    try expectErr(indirect_call, &.{Result.fromPtr(ptr_ty, 0)}, error.UnsupportedIndirectCall);

    const poison_cond_types = [_]*const types.Type{ i8_ty, i8_ty };
    const poison_branch = try mod.createFunction("poison_branch", .c, &poison_cond_types, i8_ty);
    var pb = try builder_mod.FunctionBuilder.init(poison_branch);
    const pb_then = try pb.newBlock("then");
    const pb_else = try pb.newBlock("else");
    const pval = try pb.binary(.add, poison_branch.params.items[0], poison_branch.params.items[1], .{ .nsw = true });
    const pcond = try pb.icmp(.eq, pval, pval);
    const pfive = try pb.constInt(i8_ty, 5);
    _ = try pb.brif(pcond, pb_then, pb_else);
    pb.at(pb_then);
    _ = try pb.ret(pfive);
    pb.at(pb_else);
    _ = try pb.ret(pfive);
    try expectUb(poison_branch, &.{ Result.fromInt(i8_ty, 127), Result.fromInt(i8_ty, 1) });

    const store_poison = try mod.createFunction("store_poison", .c, &.{}, i32_ty);
    var spb = try builder_mod.FunctionBuilder.init(store_poison);
    const spbuf = try spb.alloca(i32_ty, null, 4);
    const sppoison = try spb.binary(.add, try spb.constInt(i32_ty, std.math.maxInt(i32)), try spb.constInt(i32_ty, 1), .{ .nsw = true });
    _ = try spb.store(spbuf, sppoison, .{ .alignment = 4 });
    _ = try spb.ret(try spb.load(i32_ty, spbuf, .{ .alignment = 4 }));
    try expectBits(store_poison, &.{}, 0);

    const callee_param_types = [_]*const types.Type{i32_ty};
    const poison_callee = try mod.createFunction("poison_callee", .c, &callee_param_types, i32_ty);
    var pcb = try builder_mod.FunctionBuilder.init(poison_callee);
    _ = try pcb.ret(poison_callee.params.items[0]);

    const poison_arg = try mod.createFunction("poison_arg", .c, &.{}, i32_ty);
    var pab = try builder_mod.FunctionBuilder.init(poison_arg);
    const ppoison = try pab.binary(.add, try pab.constInt(i32_ty, std.math.maxInt(i32)), try pab.constInt(i32_ty, 1), .{ .nsw = true });
    _ = try pab.ret(try pab.call(.{ .function = poison_callee }, &.{ppoison}, i32_ty, .c));
    try expectPoison(poison_arg, &.{});

    const global = try mod.createGlobal("g", i32_ty, false);
    global.alignment = 4;
    global.init = &[_]u8{ 1, 2, 3, 4 };
    try expectInt(one_arg, &.{Result.fromInt(i64_ty, 42)}, i64_ty, 42);
}
