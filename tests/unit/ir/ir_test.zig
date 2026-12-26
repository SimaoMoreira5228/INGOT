const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const types = @import("../../../src/ir/types.zig");
const builder_mod = @import("../../../src/ir/builder.zig");
const verifier = @import("../../../src/ir/verifier.zig");

test "build sum loop with variables" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();

    const mod = try ctx.createModule("test");
    const i64_ty = try ctx.typeInt(64);
    const param_types = [_]*const types.Type{i64_ty};
    const func = try mod.createFunction("sum", .c, &param_types, i64_ty);

    var b = try builder_mod.FunctionBuilder.init(func);
    const n = try b.paramVar(0, "n");
    const acc = try b.newVar(i64_ty, "acc");
    const zero = try b.constInt(i64_ty, 0);
    try b.def(acc, zero);

    const head = try b.newBlock("head");
    const body = try b.newBlock("body");
    const done = try b.newBlock("done");
    _ = try b.br(head);

    b.at(head);
    const n_val = try b.use(n);
    const cond = try b.icmp(.sgt, n_val, zero);
    _ = try b.brif(cond, body, done);

    b.at(body);
    const n_body = try b.use(n);
    const acc_body = try b.use(acc);
    const sum = try b.binary(.add, acc_body, n_body, .{});
    try b.def(acc, sum);
    const one = try b.constInt(i64_ty, 1);
    const next = try b.binary(.sub, n_body, one, .{});
    try b.def(n, next);
    _ = try b.br(head);

    b.at(done);
    const result = try b.use(acc);
    _ = try b.ret(result);

    try b.seal(head);
    try b.seal(body);
    try b.seal(done);

    try verifier.verifyModule(std.testing.allocator, mod);
}

test "builder rejects variables without a reaching definition" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();

    const module = try ctx.createModule("undefined");
    const i32_ty = try ctx.typeInt(32);
    const f64_ty = try ctx.typeFloat(64);
    const function = try module.createFunction("f", .c, &.{}, i32_ty);
    var builder = try builder_mod.FunctionBuilder.init(function);
    const integer = try builder.newVar(i32_ty, "integer");
    const floating = try builder.newVar(f64_ty, "floating");

    try std.testing.expectError(error.UndefinedVariable, builder.use(integer));
    try std.testing.expectError(error.UndefinedVariable, builder.use(floating));
}

test "builder can explicitly select zero for variables without a reaching definition" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();

    const module = try ctx.createModule("zero-policy");
    const i32_ty = try ctx.typeInt(32);
    const function = try module.createFunction("f", .c, &.{}, i32_ty);
    var builder = try builder_mod.FunctionBuilder.init(function);
    builder.setUninitializedPolicy(.zero);
    const variable = try builder.newVar(i32_ty, "value");

    const value = try builder.use(variable);
    try std.testing.expectEqual(ir.Op.const_int, value.op);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, value.extra.int_const);
}

test "verifier rejects missing terminator" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();

    const mod = try ctx.createModule("bad");
    const i32_ty = try ctx.typeInt(32);
    const func = try mod.createFunction("f", .c, &.{}, i32_ty);
    var b = try builder_mod.FunctionBuilder.init(func);
    _ = try b.constInt(i32_ty, 1);

    try std.testing.expectError(error.MissingTerminator, verifier.verifyFunction(std.testing.allocator, func));
}

test "verifier rejects edge arg count mismatch" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();

    const mod = try ctx.createModule("bad");
    const i32_ty = try ctx.typeInt(32);
    const func = try mod.createFunction("f", .c, &.{}, i32_ty);
    var b = try builder_mod.FunctionBuilder.init(func);
    const target = try b.newBlock("target");
    _ = try target.addParam(i32_ty, null);
    _ = try b.br(target);

    b.at(target);
    const val = try b.constInt(i32_ty, 7);
    _ = try b.ret(val);

    try std.testing.expectError(error.MissingEdgeArg, verifier.verifyFunction(std.testing.allocator, func));
}

test "arbitrary width integer types and constants" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();

    try std.testing.expectError(error.InvalidType, ctx.typeInt(0));
    try std.testing.expectError(error.InvalidType, ctx.typeInt(65536));
    const i1_ty = try ctx.typeInt(1);
    const i7_ty = try ctx.typeInt(7);
    const i8_ty = try ctx.typeInt(8);
    const i32_ty = try ctx.typeInt(32);
    const i256_ty = try ctx.typeInt(256);
    const i65535_ty = try ctx.typeInt(65535);
    try std.testing.expectEqual(@as(u32, 1), i1_ty.sizeBytes());
    try std.testing.expectEqual(@as(u32, 1), i7_ty.sizeBytes());
    try std.testing.expectEqual(@as(u32, 32), i256_ty.sizeBytes());
    try std.testing.expectEqual(@as(u32, 8192), i65535_ty.sizeBytes());

    const mod = try ctx.createModule("wide");
    const func = try mod.createFunction("f", .c, &.{}, i256_ty);
    var b = try builder_mod.FunctionBuilder.init(func);
    const all_ones = try b.constInt(i256_ty, -1);
    try std.testing.expectEqual(@as(usize, 32), all_ones.extra.int_const.len);
    for (all_ones.extra.int_const) |byte| try std.testing.expectEqual(@as(u8, 0xff), byte);

    const one = try b.constInt(i256_ty, 1);
    try std.testing.expectEqual(@as(u8, 1), one.extra.int_const[0]);
    try std.testing.expectEqual(@as(u8, 0), one.extra.int_const[31]);

    const masked = try b.constIntBytes(i7_ty, &[_]u8{0xff});
    try std.testing.expectEqualSlices(u8, &[_]u8{0x7f}, masked.extra.int_const);
    try std.testing.expectError(error.InvalidConstant, b.constIntBytes(i7_ty, &[_]u8{ 0x80, 1 }));

    const short = try b.constIntBytes(i32_ty, &[_]u8{ 1, 2 });
    try std.testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 0, 0 }, short.extra.int_const);
    const padded = try b.constIntBytes(i8_ty, &[_]u8{ 5, 0, 0 });
    try std.testing.expectEqualSlices(u8, &[_]u8{5}, padded.extra.int_const);

    _ = try b.ret(try b.constInt(i256_ty, 0));

    const bad_func = try mod.createFunction("bad", .c, &.{}, i7_ty);
    const bad_block = try bad_func.createBlock("entry");
    const bad = try bad_func.newValue(.const_int, i7_ty, &.{}, .{}, .{ .int_const = &[_]u8{0x80} });
    try bad_func.appendInst(bad_block, bad);
    const ops = [_]*ir.Value{bad};
    const bad_ret = try bad_func.newValue(.ret, try ctx.typeVoid(), &ops, .{}, .none);
    try bad_func.appendInst(bad_block, bad_ret);
    try std.testing.expectError(error.InvalidIntConst, verifier.verifyModule(std.testing.allocator, mod));
}

test "verifier rejects non dominating use" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();

    const mod = try ctx.createModule("bad");
    const i32_ty = try ctx.typeInt(32);
    const func = try mod.createFunction("f", .c, &.{}, i32_ty);
    var b = try builder_mod.FunctionBuilder.init(func);
    const left = try b.newBlock("left");
    const right = try b.newBlock("right");
    const end = try b.newBlock("end");
    const cond = try b.constInt(i32_ty, 0);
    _ = try b.brif(try b.icmp(.ne, cond, try b.constInt(i32_ty, 0)), left, right);

    b.at(left);
    const defined = try b.constInt(i32_ty, 9);
    _ = try b.br(end);

    b.at(right);
    _ = try b.br(end);

    b.at(end);
    _ = try b.ret(defined);

    try std.testing.expectError(error.UseNotDominated, verifier.verifyFunction(std.testing.allocator, func));
}
