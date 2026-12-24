const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const types = @import("../../../src/ir/types.zig");
const bigint = @import("../../../src/ir/bigint.zig");
const builder_mod = @import("../../../src/ir/builder.zig");
const text = @import("../../../src/ir/text/mod.zig");
const interp = @import("../../../src/interp/mod.zig");
const wide = @import("../../../src/interp/wide.zig");

const gpa = std.testing.allocator;
const Result = interp.Result;
const Type = types.Type;

fn resultDecimal(alloc: std.mem.Allocator, result: Result) ![]u8 {
    if (result.wide) |limbs| return wide.formatDecimal(alloc, result.ty, limbs);
    const bytes = try alloc.alloc(u8, result.ty.sizeBytes());
    defer alloc.free(bytes);
    for (bytes, 0..) |*byte, i| {
        const shift = i * 8;
        byte.* = if (shift < 128) @truncate(result.bits >> @intCast(shift)) else 0;
    }
    return bigint.formatIntDecimal(alloc, result.ty, bytes);
}

fn parseArg(alloc: std.mem.Allocator, ty: *const Type, literal: []const u8) !Result {
    return wide.parseResult(alloc, ty, literal);
}

fn expectDecimal(func: *ir.Function, args: []const Result, expected: []const u8) !void {
    var result = try interp.evalFunction(gpa, func, args);
    defer result.deinit(gpa);
    try std.testing.expect(!result.poison);
    const decimal = try resultDecimal(gpa, result);
    defer gpa.free(decimal);
    try std.testing.expectEqualStrings(expected, decimal);
}

fn expectBits(func: *ir.Function, args: []const Result, expected: u128) !void {
    var result = try interp.evalFunction(gpa, func, args);
    defer result.deinit(gpa);
    try std.testing.expect(!result.poison);
    try std.testing.expectEqual(expected, result.bits);
}

fn expectPoison(func: *ir.Function, args: []const Result) !void {
    var result = try interp.evalFunction(gpa, func, args);
    defer result.deinit(gpa);
    try std.testing.expect(result.poison);
}

fn expectUb(func: *ir.Function, args: []const Result) !void {
    try std.testing.expectError(error.UndefinedBehavior, interp.evalFunction(gpa, func, args));
}

fn makeBinary(
    mod: *ir.Module,
    name: []const u8,
    ty: *const Type,
    op: ir.Op,
    flags: ir.Flags,
) !*ir.Function {
    const param_types = [_]*const Type{ ty, ty };
    const func = try mod.createFunction(name, .c, &param_types, ty);
    var b = try builder_mod.FunctionBuilder.init(func);
    const value = try b.binary(op, func.params.items[0], func.params.items[1], flags);
    _ = try b.ret(value);
    return func;
}

fn makeUnary(
    mod: *ir.Module,
    name: []const u8,
    from_ty: *const Type,
    to_ty: *const Type,
    op: ir.Op,
) !*ir.Function {
    const param_types = [_]*const Type{from_ty};
    const func = try mod.createFunction(name, .c, &param_types, to_ty);
    var b = try builder_mod.FunctionBuilder.init(func);
    const value = try b.convert(op, func.params.items[0], to_ty);
    _ = try b.ret(value);
    return func;
}

fn makeIcmp(mod: *ir.Module, name: []const u8, ty: *const Type, pred: ir.CmpPred) !*ir.Function {
    const param_types = [_]*const Type{ ty, ty };
    const i1_ty = try mod.ctx.typeInt(1);
    const func = try mod.createFunction(name, .c, &param_types, i1_ty);
    var b = try builder_mod.FunctionBuilder.init(func);
    const value = try b.icmp(pred, func.params.items[0], func.params.items[1]);
    _ = try b.ret(value);
    return func;
}

test "wide constants through text and interpreter" {
    const cases = [_]struct {
        bits: u16,
        literal: []const u8,
        expected: []const u8,
    }{
        .{ .bits = 24, .literal = "0x123456", .expected = "1193046" },
        .{ .bits = 48, .literal = "-123456789012", .expected = "-123456789012" },
        .{
            .bits = 128,
            .literal = "-170141183460469231731687303715884105728",
            .expected = "-170141183460469231731687303715884105728",
        },
        .{
            .bits = 256,
            .literal = "0x100000000000000000000000000000000000000000000000000",
            .expected = "1606938044258990275541962092341162602522202993782792835301376",
        },
        .{ .bits = 65535, .literal = "-1", .expected = "-1" },
    };

    for (cases) |case| {
        var ctx = try ir.Context.init(gpa);
        defer ctx.deinit();
        const source = try std.fmt.allocPrint(gpa, "func @main() -> i{d} {{\n  entry:\n    %v = const.i{d} {s}\n    ret %v\n}}\n", .{ case.bits, case.bits, case.literal });
        defer gpa.free(source);
        const mod = try text.parseModule(gpa, &ctx, source);
        const func = mod.findFunction("main").?;
        try expectDecimal(func, &.{}, case.expected);
    }

    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const wide_literal = try gpa.alloc(u8, 2 + 256);
    defer gpa.free(wide_literal);
    @memcpy(wide_literal[0..2], "0x");
    for (0..16) |i| {
        @memcpy(wide_literal[2 + i * 16 .. 2 + (i + 1) * 16], "0123456789abcdef");
    }
    const source = try std.fmt.allocPrint(gpa, "func @main() -> i1024 {{\n  entry:\n    %v = const.i1024 {s}\n    ret %v\n}}\n", .{wide_literal});
    defer gpa.free(source);
    const mod = try text.parseModule(gpa, &ctx, source);
    try expectDecimal(
        mod.findFunction("main").?,
        &.{},
        "798974726605473726373578472635123084223089943696114682363114444509035080458875300740877754869002354944697148799904284045174741739343533915764928042398906202028261956857763323690684080452614519173044998110331041210825109686588118644751115830508595381358591379184132417865039538264943953485180521039612595695",
    );
}

test "wide arithmetic bitwise shifts and comparisons" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    var arg_arena = std.heap.ArenaAllocator.init(gpa);
    defer arg_arena.deinit();
    const aa = arg_arena.allocator();
    const mod = try ctx.createModule("wide_arith");
    const i256_ty = try ctx.typeInt(256);

    const add = try makeBinary(mod, "add", i256_ty, .add, .{});
    const sub = try makeBinary(mod, "sub", i256_ty, .sub, .{});
    const mul = try makeBinary(mod, "mul", i256_ty, .mul, .{});
    const and_fn = try makeBinary(mod, "and", i256_ty, .and_, .{});
    const or_fn = try makeBinary(mod, "or", i256_ty, .or_, .{});
    const xor_fn = try makeBinary(mod, "xor", i256_ty, .xor, .{});
    const udiv = try makeBinary(mod, "udiv", i256_ty, .udiv, .{});
    const urem = try makeBinary(mod, "urem", i256_ty, .urem, .{});
    const sdiv = try makeBinary(mod, "sdiv", i256_ty, .sdiv, .{});
    const srem = try makeBinary(mod, "srem", i256_ty, .srem, .{});
    const shl = try makeBinary(mod, "shl", i256_ty, .shl, .{});
    const lshr = try makeBinary(mod, "lshr", i256_ty, .lshr, .{});
    const ashr = try makeBinary(mod, "ashr", i256_ty, .ashr, .{});

    const thousand = try parseArg(aa, i256_ty, "1000");
    const two_hundred = try parseArg(aa, i256_ty, "200");
    try expectDecimal(add, &.{ thousand, two_hundred }, "1200");
    try expectDecimal(sub, &.{ thousand, two_hundred }, "800");
    try expectDecimal(mul, &.{ thousand, two_hundred }, "200000");
    try expectDecimal(udiv, &.{ thousand, two_hundred }, "5");
    try expectDecimal(urem, &.{ thousand, two_hundred }, "0");

    const seventy = try parseArg(aa, i256_ty, "70");
    const seven = try parseArg(aa, i256_ty, "7");
    try expectDecimal(udiv, &.{ seventy, seven }, "10");
    try expectDecimal(urem, &.{ seventy, seven }, "0");

    const neg_seven = try parseArg(aa, i256_ty, "-7");
    const two = try parseArg(aa, i256_ty, "2");
    try expectDecimal(sdiv, &.{ neg_seven, two }, "-3");
    try expectDecimal(srem, &.{ neg_seven, two }, "-1");

    const all_ones = try parseArg(aa, i256_ty, "-1");
    const one = try parseArg(aa, i256_ty, "1");
    try expectDecimal(add, &.{ all_ones, one }, "0");

    const f0 = try parseArg(aa, i256_ty, "0xf0");
    const three_c = try parseArg(aa, i256_ty, "0x3c");
    try expectDecimal(and_fn, &.{ f0, three_c }, "48");
    try expectDecimal(or_fn, &.{ f0, three_c }, "252");
    try expectDecimal(xor_fn, &.{ f0, three_c }, "204");

    const one_k = try parseArg(aa, i256_ty, "0x100");
    const four = try parseArg(aa, i256_ty, "4");
    try expectDecimal(shl, &.{ one_k, four }, "4096");
    try expectDecimal(lshr, &.{ one_k, four }, "16");

    const neg_sixteen = try parseArg(aa, i256_ty, "-16");
    try expectDecimal(ashr, &.{ neg_sixteen, two }, "-4");

    const two100 = try parseArg(aa, i256_ty, "1267650600228229401496703205376");
    const two200 = try parseArg(aa, i256_ty, "1606938044258990275541962092341162602522202993782792835301376");
    try expectDecimal(mul, &.{ two100, two100 }, "1606938044258990275541962092341162602522202993782792835301376");
    try expectDecimal(udiv, &.{ two200, two100 }, "1267650600228229401496703205376");

    const hundred = try parseArg(aa, i256_ty, "100");
    try expectDecimal(shl, &.{ one, hundred }, "1267650600228229401496703205376");

    const big = try parseArg(aa, i256_ty, "1000");
    const lt = try makeIcmp(mod, "slt", i256_ty, .slt);
    const ult = try makeIcmp(mod, "ult", i256_ty, .ult);
    try expectBits(lt, &.{ all_ones, one }, 1);
    try expectBits(ult, &.{ all_ones, one }, 0);
    try expectBits(ult, &.{ one, all_ones }, 1);
    try expectBits(lt, &.{ one, big }, 1);
    try expectBits(lt, &.{ one, one }, 0);
    const eq = try makeIcmp(mod, "eq", i256_ty, .eq);
    const ne = try makeIcmp(mod, "ne", i256_ty, .ne);
    try expectBits(eq, &.{ all_ones, all_ones }, 1);
    try expectBits(ne, &.{ all_ones, one }, 1);
    const ule = try makeIcmp(mod, "ule", i256_ty, .ule);
    const ugt = try makeIcmp(mod, "ugt", i256_ty, .ugt);
    const uge = try makeIcmp(mod, "uge", i256_ty, .uge);
    const sle = try makeIcmp(mod, "sle", i256_ty, .sle);
    const sgt = try makeIcmp(mod, "sgt", i256_ty, .sgt);
    const sge = try makeIcmp(mod, "sge", i256_ty, .sge);
    try expectBits(ule, &.{ one, one }, 1);
    try expectBits(ugt, &.{ all_ones, one }, 1);
    try expectBits(uge, &.{ one, one }, 1);
    try expectBits(sle, &.{ all_ones, one }, 1);
    try expectBits(sgt, &.{ one, all_ones }, 1);
    try expectBits(sge, &.{ one, one }, 1);
}

test "wide arithmetic beyond 1024 and 65535 bits" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    var arg_arena = std.heap.ArenaAllocator.init(gpa);
    defer arg_arena.deinit();
    const aa = arg_arena.allocator();
    const mod = try ctx.createModule("huge_arith");

    const widths = [_]u32{ 1024, 65535 };
    for (widths) |bits| {
        const ty = try ctx.typeInt(bits);
        var name_buf: [32]u8 = undefined;
        const add = try makeBinary(mod, try std.fmt.bufPrint(&name_buf, "add{d}", .{bits}), ty, .add, .{});
        const sub = try makeBinary(mod, try std.fmt.bufPrint(&name_buf, "sub{d}", .{bits}), ty, .sub, .{});
        const mul = try makeBinary(mod, try std.fmt.bufPrint(&name_buf, "mul{d}", .{bits}), ty, .mul, .{});
        const udiv = try makeBinary(mod, try std.fmt.bufPrint(&name_buf, "udiv{d}", .{bits}), ty, .udiv, .{});
        const urem = try makeBinary(mod, try std.fmt.bufPrint(&name_buf, "urem{d}", .{bits}), ty, .urem, .{});
        const sdiv = try makeBinary(mod, try std.fmt.bufPrint(&name_buf, "sdiv{d}", .{bits}), ty, .sdiv, .{});
        const srem = try makeBinary(mod, try std.fmt.bufPrint(&name_buf, "srem{d}", .{bits}), ty, .srem, .{});
        const shl = try makeBinary(mod, try std.fmt.bufPrint(&name_buf, "shl{d}", .{bits}), ty, .shl, .{});
        const lshr = try makeBinary(mod, try std.fmt.bufPrint(&name_buf, "lshr{d}", .{bits}), ty, .lshr, .{});
        const ashr = try makeBinary(mod, try std.fmt.bufPrint(&name_buf, "ashr{d}", .{bits}), ty, .ashr, .{});

        const thousand = try parseArg(aa, ty, "1000");
        const two_hundred = try parseArg(aa, ty, "200");
        const seven = try parseArg(aa, ty, "7");
        const neg_one = try parseArg(aa, ty, "-1");
        const one = try parseArg(aa, ty, "1");
        const neg_seven = try parseArg(aa, ty, "-7");
        const two = try parseArg(aa, ty, "2");
        const ten = try parseArg(aa, ty, "10");
        const neg1024 = try parseArg(aa, ty, "-1024");

        try expectDecimal(add, &.{ neg_one, one }, "0");
        try expectDecimal(sub, &.{ thousand, two_hundred }, "800");
        try expectDecimal(mul, &.{ thousand, two_hundred }, "200000");
        try expectDecimal(udiv, &.{ thousand, seven }, "142");
        try expectDecimal(urem, &.{ thousand, seven }, "6");
        try expectDecimal(sdiv, &.{ neg_seven, two }, "-3");
        try expectDecimal(srem, &.{ neg_seven, two }, "-1");
        try expectDecimal(shl, &.{ one, ten }, "1024");
        try expectDecimal(lshr, &.{ thousand, ten }, "0");
        try expectDecimal(ashr, &.{ neg1024, ten }, "-1");
    }
}

test "wide conversions across the 128 boundary" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    var arg_arena = std.heap.ArenaAllocator.init(gpa);
    defer arg_arena.deinit();
    const aa = arg_arena.allocator();
    const mod = try ctx.createModule("wide_conv");
    const i64_ty = try ctx.typeInt(64);
    const i100_ty = try ctx.typeInt(100);
    const i200_ty = try ctx.typeInt(200);
    const i256_ty = try ctx.typeInt(256);
    const i1024_ty = try ctx.typeInt(1024);

    const sext64_256 = try makeUnary(mod, "sext64_256", i64_ty, i256_ty, .sext);
    const zext64_256 = try makeUnary(mod, "zext64_256", i64_ty, i256_ty, .zext);
    const trunc256_64 = try makeUnary(mod, "trunc256_64", i256_ty, i64_ty, .trunc);
    const sext100_200 = try makeUnary(mod, "sext100_200", i100_ty, i200_ty, .sext);
    const zext100_200 = try makeUnary(mod, "zext100_200", i100_ty, i200_ty, .zext);
    const trunc200_100 = try makeUnary(mod, "trunc200_100", i200_ty, i100_ty, .trunc);
    const sext256_1024 = try makeUnary(mod, "sext256_1024", i256_ty, i1024_ty, .sext);
    const zext256_1024 = try makeUnary(mod, "zext256_1024", i256_ty, i1024_ty, .zext);
    const bitcast256 = try makeUnary(mod, "bitcast256", i256_ty, i256_ty, .bitcast);

    const i64_neg1 = Result.fromInt(i64_ty, -1);
    try expectDecimal(sext64_256, &.{i64_neg1}, "-1");
    try expectDecimal(zext64_256, &.{i64_neg1}, "18446744073709551615");

    const i256_neg1 = try parseArg(aa, i256_ty, "-1");
    try expectDecimal(trunc256_64, &.{i256_neg1}, "-1");
    try expectDecimal(sext256_1024, &.{i256_neg1}, "-1");
    try expectDecimal(
        zext256_1024,
        &.{i256_neg1},
        "115792089237316195423570985008687907853269984665640564039457584007913129639935",
    );
    try expectDecimal(bitcast256, &.{i256_neg1}, "-1");

    const i100_neg1 = Result.fromInt(i100_ty, -1);
    try expectDecimal(sext100_200, &.{i100_neg1}, "-1");
    try expectDecimal(zext100_200, &.{i100_neg1}, "1267650600228229401496703205375");

    const i200_neg1 = try parseArg(aa, i200_ty, "-1");
    try expectDecimal(trunc200_100, &.{i200_neg1}, "-1");
}

test "wide flags poison division and shifts" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    var arg_arena = std.heap.ArenaAllocator.init(gpa);
    defer arg_arena.deinit();
    const aa = arg_arena.allocator();
    const mod = try ctx.createModule("wide_flags");
    const i256_ty = try ctx.typeInt(256);

    const add_nuw = try makeBinary(mod, "add_nuw", i256_ty, .add, .{ .nuw = true });
    const add_nsw = try makeBinary(mod, "add_nsw", i256_ty, .add, .{ .nsw = true });
    const sub_nuw = try makeBinary(mod, "sub_nuw", i256_ty, .sub, .{ .nuw = true });
    const sub_nsw = try makeBinary(mod, "sub_nsw", i256_ty, .sub, .{ .nsw = true });
    const mul_nuw = try makeBinary(mod, "mul_nuw", i256_ty, .mul, .{ .nuw = true });
    const mul_nsw = try makeBinary(mod, "mul_nsw", i256_ty, .mul, .{ .nsw = true });
    const shl_nuw = try makeBinary(mod, "shl_nuw", i256_ty, .shl, .{ .nuw = true });
    const shl_nsw = try makeBinary(mod, "shl_nsw", i256_ty, .shl, .{ .nsw = true });
    const lshr_exact = try makeBinary(mod, "lshr_exact", i256_ty, .lshr, .{ .exact = true });
    const ashr_exact = try makeBinary(mod, "ashr_exact", i256_ty, .ashr, .{ .exact = true });
    const shl = try makeBinary(mod, "shl", i256_ty, .shl, .{});
    const udiv = try makeBinary(mod, "udiv", i256_ty, .udiv, .{});
    const udiv_exact = try makeBinary(mod, "udiv_exact", i256_ty, .udiv, .{ .exact = true });
    const sdiv = try makeBinary(mod, "sdiv", i256_ty, .sdiv, .{});
    const sdiv_exact = try makeBinary(mod, "sdiv_exact", i256_ty, .sdiv, .{ .exact = true });
    const srem = try makeBinary(mod, "srem", i256_ty, .srem, .{});
    const add = try makeBinary(mod, "add", i256_ty, .add, .{});
    const ashr = try makeBinary(mod, "ashr", i256_ty, .ashr, .{});

    const one = try parseArg(aa, i256_ty, "1");
    const zero = try parseArg(aa, i256_ty, "0");
    const max_u = try parseArg(aa, i256_ty, "0xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff");
    const max_s = try parseArg(aa, i256_ty, "0x7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff");
    const min_s = try parseArg(aa, i256_ty, "-57896044618658097711785492504343953926634992332820282019728792003956564819968");
    const neg_one = try parseArg(aa, i256_ty, "-1");
    const neg_two = try parseArg(aa, i256_ty, "-2");
    const two = try parseArg(aa, i256_ty, "2");
    const two200 = try parseArg(aa, i256_ty, "1606938044258990275541962092341162602522202993782792835301376");
    const two255 = try parseArg(aa, i256_ty, "0x8000000000000000000000000000000000000000000000000000000000000000");
    const two254 = try parseArg(aa, i256_ty, "0x4000000000000000000000000000000000000000000000000000000000000000");
    const shift254 = try parseArg(aa, i256_ty, "254");
    const shift255 = try parseArg(aa, i256_ty, "255");
    const three = try parseArg(aa, i256_ty, "3");
    const seven = try parseArg(aa, i256_ty, "7");
    const neg_seven = try parseArg(aa, i256_ty, "-7");
    const eight = try parseArg(aa, i256_ty, "8");
    const width = try parseArg(aa, i256_ty, "256");

    try expectPoison(add_nuw, &.{ max_u, one });
    try expectPoison(add_nsw, &.{ max_s, one });
    try expectDecimal(add, &.{ max_u, one }, "0");
    try expectPoison(sub_nuw, &.{ zero, one });
    try expectPoison(sub_nsw, &.{ min_s, one });
    try expectPoison(mul_nuw, &.{ two200, two200 });
    try expectPoison(mul_nsw, &.{ max_s, two });
    try expectPoison(mul_nsw, &.{ min_s, neg_one });
    try expectDecimal(mul_nsw, &.{ min_s, one }, "-57896044618658097711785492504343953926634992332820282019728792003956564819968");
    try expectPoison(shl_nuw, &.{ two255, one });
    try expectPoison(shl_nsw, &.{ two254, one });
    try expectPoison(shl, &.{ one, width });
    try expectDecimal(shl, &.{ one, shift255 }, "-57896044618658097711785492504343953926634992332820282019728792003956564819968");
    try expectDecimal(shl, &.{ one, shift254 }, "28948022309329048855892746252171976963317496166410141009864396001978282409984");
    try expectPoison(lshr_exact, &.{ three, one });
    try expectPoison(ashr_exact, &.{ three, one });
    try expectDecimal(ashr_exact, &.{ neg_two, one }, "-1");
    try expectDecimal(ashr, &.{ neg_one, shift255 }, "-1");

    try expectUb(udiv, &.{ one, zero });
    try expectUb(sdiv, &.{ one, zero });
    try expectUb(sdiv, &.{ min_s, neg_one });
    try expectUb(srem, &.{ min_s, neg_one });
    try expectPoison(udiv_exact, &.{ seven, two });
    try expectPoison(sdiv_exact, &.{ neg_seven, two });
    try expectDecimal(udiv_exact, &.{ eight, two }, "4");
}

test "wide select freeze and poison propagation" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    var arg_arena = std.heap.ArenaAllocator.init(gpa);
    defer arg_arena.deinit();
    const aa = arg_arena.allocator();
    const mod = try ctx.createModule("wide_select");
    const i1_ty = try ctx.typeInt(1);
    const i256_ty = try ctx.typeInt(256);

    const param_types = [_]*const Type{ i1_ty, i256_ty, i256_ty };
    const sel_func = try mod.createFunction("select", .c, &param_types, i256_ty);
    var sb = try builder_mod.FunctionBuilder.init(sel_func);
    _ = try sb.ret(try sb.select(sel_func.params.items[0], sel_func.params.items[1], sel_func.params.items[2]));

    const true_cond = Result.fromInt(i1_ty, 1);
    const false_cond = Result.fromInt(i1_ty, 0);
    const five = try parseArg(aa, i256_ty, "5");
    const six = try parseArg(aa, i256_ty, "6");
    try expectDecimal(sel_func, &.{ true_cond, five, six }, "5");
    try expectDecimal(sel_func, &.{ false_cond, five, six }, "6");

    const max_s = try parseArg(aa, i256_ty, "0x7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff");
    const one = try parseArg(aa, i256_ty, "1");

    const poison_types = [_]*const Type{ i256_ty, i256_ty };
    const bad_func = try mod.createFunction("poison_selected", .c, &poison_types, i256_ty);
    var bb = try builder_mod.FunctionBuilder.init(bad_func);
    const psum = try bb.binary(.add, bad_func.params.items[0], bad_func.params.items[1], .{ .nsw = true });
    const zero_cond = try bb.constInt(i1_ty, 0);
    _ = try bb.ret(try bb.select(zero_cond, try bb.constInt(i256_ty, 5), psum));
    try expectPoison(bad_func, &.{ max_s, one });

    const arm_types = [_]*const Type{ i256_ty, i256_ty };
    const safe_func = try mod.createFunction("poison_arm_unused", .c, &arm_types, i256_ty);
    var ab = try builder_mod.FunctionBuilder.init(safe_func);
    const arm_sum = try ab.binary(.add, safe_func.params.items[0], safe_func.params.items[1], .{ .nsw = true });
    const true_cond_const = try ab.constInt(i1_ty, 1);
    _ = try ab.ret(try ab.select(true_cond_const, try ab.constInt(i256_ty, 5), arm_sum));
    try expectDecimal(safe_func, &.{ max_s, one }, "5");

    const freeze_func = try mod.createFunction("freeze_poison", .c, &arm_types, i256_ty);
    var fb = try builder_mod.FunctionBuilder.init(freeze_func);
    const fsum = try fb.binary(.add, freeze_func.params.items[0], freeze_func.params.items[1], .{ .nsw = true });
    _ = try fb.ret(try fb.freeze(fsum));
    try expectDecimal(freeze_func, &.{ max_s, one }, "0");
}

test "wide memory load store and ptradd" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const mod = try ctx.createModule("wide_mem");
    const i8_ty = try ctx.typeInt(8);
    const i64_ty = try ctx.typeInt(64);
    const i256_ty = try ctx.typeInt(256);
    const ptr_ty = try ctx.typePtr(0);
    const mem = ir.MemoryInfo{ .alignment = 8 };

    const roundtrip = try mod.createFunction("roundtrip", .c, &.{}, i256_ty);
    var b = try builder_mod.FunctionBuilder.init(roundtrip);
    const buf = try b.alloca(i256_ty, null, 8);
    _ = try b.store(buf, try b.constInt(i256_ty, -1), mem);
    _ = try b.ret(try b.load(i256_ty, buf, mem));
    try expectDecimal(roundtrip, &.{}, "-1");

    var bytes: [32]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @intCast(i + 1);

    const loaded_fn = try mod.createFunction("loaded", .c, &.{}, i256_ty);
    var lb = try builder_mod.FunctionBuilder.init(loaded_fn);
    const lbuf = try lb.alloca(i256_ty, null, 8);
    _ = try lb.store(lbuf, try lb.constIntBytes(i256_ty, &bytes), mem);
    _ = try lb.ret(try lb.load(i256_ty, lbuf, mem));
    try expectDecimal(
        loaded_fn,
        &.{},
        "14528991250861404666834535435384615765856667510756806797353855100662256435713",
    );

    const low_fn = try mod.createFunction("low64", .c, &.{}, i256_ty);
    var lowb = try builder_mod.FunctionBuilder.init(low_fn);
    const low_buf = try lowb.alloca(i256_ty, null, 8);
    _ = try lowb.store(low_buf, try lowb.constIntBytes(i256_ty, &bytes), mem);
    const low_val = try lowb.load(i64_ty, low_buf, mem);
    _ = try lowb.ret(try lowb.convert(.zext, low_val, i256_ty));
    try expectDecimal(low_fn, &.{}, "578437695752307201");

    const byte_fn = try mod.createFunction("byte31", .c, &.{}, i256_ty);
    var byb = try builder_mod.FunctionBuilder.init(byte_fn);
    const by_buf = try byb.alloca(i256_ty, null, 8);
    _ = try byb.store(by_buf, try byb.constIntBytes(i256_ty, &bytes), mem);
    const p31 = try byb.ptradd(by_buf, try byb.constInt(i64_ty, 31), false);
    const b31 = try byb.load(i8_ty, p31, .{ .alignment = 1 });
    _ = try byb.ret(try byb.convert(.zext, b31, i256_ty));
    try expectDecimal(byte_fn, &.{}, "32");

    const valid_fn = try mod.createFunction("valid_offset", .c, &.{}, i64_ty);
    var vb = try builder_mod.FunctionBuilder.init(valid_fn);
    const vbuf = try vb.alloca(i256_ty, null, 8);
    const wide_off = try vb.constInt(i256_ty, 16);
    const vptr = try vb.ptradd(vbuf, wide_off, true);
    _ = try vb.store(vptr, try vb.constInt(i64_ty, 0x1122334455667788), mem);
    _ = try vb.ret(try vb.load(i64_ty, vptr, mem));
    try expectBits(valid_fn, &.{}, 0x1122334455667788);

    const bad_offset_fn = try mod.createFunction("bad_offset", .c, &.{}, ptr_ty);
    var ob = try builder_mod.FunctionBuilder.init(bad_offset_fn);
    const obuf = try ob.alloca(i256_ty, null, 8);
    const huge_off = try ob.constInt(i256_ty, 0x1);
    const over = try ob.binary(.shl, huge_off, try ob.constInt(i256_ty, 100), .{});
    const op = try ob.ptradd(obuf, over, false);
    _ = try ob.ret(op);
    try expectPoison(bad_offset_fn, &.{});
}
