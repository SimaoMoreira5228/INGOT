const std = @import("std");
const ir = @import("../../../src/ir/ir.zig");
const text = @import("../../../src/ir/text.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const interp = @import("../../../src/interp/interp.zig");
const optimize = @import("../../../src/opt/optimize.zig");

const alloc = std.testing.allocator;

const vector_loop_source =
    \\global @arr: v8xi32 = {
    \\  1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0, 4, 0, 0, 0,
    \\  5, 0, 0, 0, 6, 0, 0, 0, 7, 0, 0, 0, 8, 0, 0, 0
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
    \\func @dup_ops(%a: v4xi32, %b: v4xi32) -> v4xi32 {
    \\  entry:
    \\    %s1 = splat.v4xi32 5
    \\    %s2 = splat.v4xi32 5
    \\    %x = add.v4xi32 %a, %s1
    \\    %y = add.v4xi32 %a, %s2
    \\    %z = shuffle.v4xi32 %x, %y, [0, 4, 1, 5]
    \\    %dead = mul.v4xi32 %z, %b
    \\    ret %z
    \\}
    \\
;

fn evalInt(ctx: *ir.Context, module: *ir.Module, name: []const u8, arg: i64) !interp.Result {
    const func = module.findFunction(name) orelse return error.MissingFunction;
    const i64_ty = try ctx.typeInt(64);
    const args = [_]interp.Result{interp.Result.fromInt(i64_ty, arg)};
    return interp.evalFunction(alloc, func, &args);
}

fn countOp(func: *ir.Function, op: ir.Op) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op == op) count += 1;
        }
    }
    return count;
}

test "optimizer handles vector operations without miscompiling" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try text.parseModule(alloc, &orig_ctx, vector_loop_source);
    try verifier.verifyModule(alloc, orig);
    const opt = try text.parseModule(alloc, &opt_ctx, vector_loop_source);
    try optimize.optimizeModule(alloc, opt, 2);
    try verifier.verifyModule(alloc, opt);

    const before = try evalInt(&orig_ctx, orig, "vec_sum", 8);
    defer before.deinit(alloc);
    const after = try evalInt(&opt_ctx, opt, "vec_sum", 8);
    defer after.deinit(alloc);
    try std.testing.expect(!before.poison and !after.poison);
    try std.testing.expectEqual(@as(u128, 36), before.bits);
    try std.testing.expectEqual(before.bits, after.bits);

    const dup = opt.findFunction("dup_ops").?;
    try std.testing.expect(countOp(dup, .splat) <= 1);
    try std.testing.expectEqual(@as(usize, 0), countOp(dup, .mul));

    const i32_ty = try opt_ctx.typeInt(32);
    const v4i32 = try opt_ctx.typeVector(4, i32_ty, false);
    const a_lanes = [_]interp.Result{
        interp.Result.fromInt(i32_ty, 10),
        interp.Result.fromInt(i32_ty, 20),
        interp.Result.fromInt(i32_ty, 30),
        interp.Result.fromInt(i32_ty, 40),
    };
    const b_lanes = [_]interp.Result{
        interp.Result.fromInt(i32_ty, 1),
        interp.Result.fromInt(i32_ty, 2),
        interp.Result.fromInt(i32_ty, 3),
        interp.Result.fromInt(i32_ty, 4),
    };
    const args = [_]interp.Result{
        interp.Result.fromVector(v4i32, &a_lanes),
        interp.Result.fromVector(v4i32, &b_lanes),
    };
    const dup_result = try interp.evalFunction(alloc, dup, &args);
    defer dup_result.deinit(alloc);
    try std.testing.expectEqual(@as(u128, 15), dup_result.elements[0].bits);
    try std.testing.expectEqual(@as(u128, 15), dup_result.elements[1].bits);
    try std.testing.expectEqual(@as(u128, 25), dup_result.elements[2].bits);
    try std.testing.expectEqual(@as(u128, 25), dup_result.elements[3].bits);
}
