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
