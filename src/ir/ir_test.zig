const std = @import("std");
const ir = @import("ir.zig");
const types = @import("types.zig");
const builder_mod = @import("builder.zig");
const verifier = @import("verifier.zig");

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
