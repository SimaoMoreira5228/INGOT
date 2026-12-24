const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const support = @import("slp_test_support.zig");

const alloc = std.testing.allocator;
const parseValid = support.parseValid;
const optimizeChecked = support.optimizeChecked;
const countVectorOp = support.countVectorOp;
const countScalarStores = support.countScalarStores;
const countVectorStores = support.countVectorStores;
const countVectorLoads = support.countVectorLoads;
const findVectorValue = support.findVectorValue;
const expectSameScalar = support.expectSameScalar;

const edge_source =
    \\global @in: v8xi32 = { 1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0, 4, 0, 0, 0, 5, 0, 0, 0, 6, 0, 0, 0, 7, 0, 0, 0, 8, 0, 0, 0 }
    \\global @out: v8xi32 = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }
    \\
    \\func @non_contiguous() -> i32 {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %i0 = ptradd %in, 0
    \\  %i1 = ptradd %in, 4
    \\  %i2 = ptradd %in, 8
    \\  %i3 = ptradd %in, 12
    \\  %v0 = load.i32 %i0, align 4
    \\  %v1 = load.i32 %i1, align 4
    \\  %v2 = load.i32 %i2, align 4
    \\  %v3 = load.i32 %i3, align 4
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 8
    \\  %o2 = ptradd %out, 16
    \\  %o3 = ptradd %out, 24
    \\  store.i32 %o0, %v0, align 4
    \\  store.i32 %o1, %v1, align 4
    \\  store.i32 %o2, %v2, align 4
    \\  store.i32 %o3, %v3, align 4
    \\  %r = load.i32 %o0, align 4
    \\  ret %r
    \\}
    \\
    \\func @different_ops() -> i32 {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %i0 = ptradd %in, 0
    \\  %i1 = ptradd %in, 4
    \\  %i2 = ptradd %in, 8
    \\  %i3 = ptradd %in, 12
    \\  %v0 = load.i32 %i0, align 4
    \\  %v1 = load.i32 %i1, align 4
    \\  %v2 = load.i32 %i2, align 4
    \\  %v3 = load.i32 %i3, align 4
    \\  %a0 = add.i32 %v0, 1
    \\  %a1 = sub.i32 %v1, 1
    \\  %a2 = add.i32 %v2, 1
    \\  %a3 = sub.i32 %v3, 1
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 4
    \\  %o2 = ptradd %out, 8
    \\  %o3 = ptradd %out, 12
    \\  store.i32 %o0, %a0, align 4
    \\  store.i32 %o1, %a1, align 4
    \\  store.i32 %o2, %a2, align 4
    \\  store.i32 %o3, %a3, align 4
    \\  %r = load.i32 %o0, align 4
    \\  ret %r
    \\}
    \\
    \\func @mismatched_types() -> i32 {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %i0 = ptradd %in, 0
    \\  %i1 = ptradd %in, 8
    \\  %v0 = load.i32 %i0, align 4
    \\  %v1 = load.i64 %i1, align 8
    \\  %a0 = add.i32 %v0, 1
    \\  %a1 = add.i64 %v1, 1
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 8
    \\  store.i32 %o0, %a0, align 4
    \\  store.i64 %o1, %a1, align 8
    \\  %r = load.i32 %o0, align 4
    \\  ret %r
    \\}
    \\
    \\func @misaligned() -> i32 {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %i0 = ptradd %in, 1
    \\  %i1 = ptradd %in, 5
    \\  %i2 = ptradd %in, 9
    \\  %i3 = ptradd %in, 13
    \\  %v0 = load.i32 %i0, align 1
    \\  %v1 = load.i32 %i1, align 1
    \\  %v2 = load.i32 %i2, align 1
    \\  %v3 = load.i32 %i3, align 1
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 4
    \\  %o2 = ptradd %out, 8
    \\  %o3 = ptradd %out, 12
    \\  store.i32 %o0, %v0, align 4
    \\  store.i32 %o1, %v1, align 4
    \\  store.i32 %o2, %v2, align 4
    \\  store.i32 %o3, %v3, align 4
    \\  %r = load.i32 %o0, align 4
    \\  ret %r
    \\}
    \\
    \\func @outside_use() -> i32 {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %i0 = ptradd %in, 0
    \\  %i1 = ptradd %in, 4
    \\  %i2 = ptradd %in, 8
    \\  %i3 = ptradd %in, 12
    \\  %v0 = load.i32 %i0, align 4
    \\  %v1 = load.i32 %i1, align 4
    \\  %v2 = load.i32 %i2, align 4
    \\  %v3 = load.i32 %i3, align 4
    \\  %a0 = add.i32 %v0, 1
    \\  %a1 = add.i32 %v1, 1
    \\  %a2 = add.i32 %v2, 1
    \\  %a3 = add.i32 %v3, 1
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 4
    \\  %o2 = ptradd %out, 8
    \\  %o3 = ptradd %out, 12
    \\  %o4 = ptradd %out, 20
    \\  store.i32 %o0, %a0, align 4
    \\  store.i32 %o1, %a1, align 4
    \\  store.i32 %o2, %a2, align 4
    \\  store.i32 %o3, %a3, align 4
    \\  store.i32 %o4, %a0, align 4
    \\  %r = load.i32 %o0, align 4
    \\  ret %r
    \\}
    \\
    \\func @clobber() -> void {
    \\entry:
    \\  ret
    \\}
    \\
    \\func @intervening_call() -> i32 {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %i0 = ptradd %in, 0
    \\  %i1 = ptradd %in, 4
    \\  %i2 = ptradd %in, 8
    \\  %i3 = ptradd %in, 12
    \\  %v0 = load.i32 %i0, align 4
    \\  %v1 = load.i32 %i1, align 4
    \\  %v2 = load.i32 %i2, align 4
    \\  %v3 = load.i32 %i3, align 4
    \\  %a0 = add.i32 %v0, 1
    \\  %a1 = add.i32 %v1, 1
    \\  %a2 = add.i32 %v2, 1
    \\  %a3 = add.i32 %v3, 1
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 4
    \\  %o2 = ptradd %out, 8
    \\  %o3 = ptradd %out, 12
    \\  store.i32 %o0, %a0, align 4
    \\  call @clobber()
    \\  store.i32 %o1, %a1, align 4
    \\  store.i32 %o2, %a2, align 4
    \\  store.i32 %o3, %a3, align 4
    \\  %r = load.i32 %o0, align 4
    \\  ret %r
    \\}
    \\
    \\func @intervening_store() -> i32 {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %i0 = ptradd %in, 0
    \\  %i1 = ptradd %in, 4
    \\  %i2 = ptradd %in, 8
    \\  %i3 = ptradd %in, 12
    \\  %v0 = load.i32 %i0, align 4
    \\  %v1 = load.i32 %i1, align 4
    \\  %v2 = load.i32 %i2, align 4
    \\  %v3 = load.i32 %i3, align 4
    \\  %a0 = add.i32 %v0, 1
    \\  %a1 = add.i32 %v1, 1
    \\  %a2 = add.i32 %v2, 1
    \\  %a3 = add.i32 %v3, 1
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 4
    \\  %o2 = ptradd %out, 8
    \\  %o3 = ptradd %out, 12
    \\  %o4 = ptradd %out, 4
    \\  store.i32 %o0, %a0, align 4
    \\  store.i32 %o4, 99, align 4
    \\  store.i32 %o1, %a1, align 4
    \\  store.i32 %o2, %a2, align 4
    \\  store.i32 %o3, %a3, align 4
    \\  %r = load.i32 %o0, align 4
    \\  ret %r
    \\}
    \\
    \\func @unrelated_store() -> i32 {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %i0 = ptradd %in, 0
    \\  %i1 = ptradd %in, 4
    \\  %i2 = ptradd %in, 8
    \\  %i3 = ptradd %in, 12
    \\  %v0 = load.i32 %i0, align 4
    \\  %v1 = load.i32 %i1, align 4
    \\  %v2 = load.i32 %i2, align 4
    \\  %v3 = load.i32 %i3, align 4
    \\  %a0 = add.i32 %v0, 1
    \\  %a1 = add.i32 %v1, 1
    \\  %a2 = add.i32 %v2, 1
    \\  %a3 = add.i32 %v3, 1
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 4
    \\  %o2 = ptradd %out, 8
    \\  %o3 = ptradd %out, 12
    \\  %o4 = ptradd %out, 16
    \\  store.i32 %o0, %a0, align 4
    \\  store.i32 %o4, 99, align 4
    \\  store.i32 %o1, %a1, align 4
    \\  store.i32 %o2, %a2, align 4
    \\  store.i32 %o3, %a3, align 4
    \\  %r = load.i32 %o0, align 4
    \\  ret %r
    \\}
    \\
    \\func @volatile_loads() -> i32 {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %i0 = ptradd %in, 0
    \\  %i1 = ptradd %in, 4
    \\  %i2 = ptradd %in, 8
    \\  %i3 = ptradd %in, 12
    \\  %v0 = load.i32 %i0, align 4, volatile
    \\  %v1 = load.i32 %i1, align 4, volatile
    \\  %v2 = load.i32 %i2, align 4, volatile
    \\  %v3 = load.i32 %i3, align 4, volatile
    \\  %a0 = add.i32 %v0, 1
    \\  %a1 = add.i32 %v1, 1
    \\  %a2 = add.i32 %v2, 1
    \\  %a3 = add.i32 %v3, 1
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 4
    \\  %o2 = ptradd %out, 8
    \\  %o3 = ptradd %out, 12
    \\  store.i32 %o0, %a0, align 4
    \\  store.i32 %o1, %a1, align 4
    \\  store.i32 %o2, %a2, align 4
    \\  store.i32 %o3, %a3, align 4
    \\  %r = load.i32 %o0, align 4
    \\  ret %r
    \\}
    \\
    \\func @volatile_stores() -> i32 {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %i0 = ptradd %in, 0
    \\  %i1 = ptradd %in, 4
    \\  %i2 = ptradd %in, 8
    \\  %i3 = ptradd %in, 12
    \\  %v0 = load.i32 %i0, align 4
    \\  %v1 = load.i32 %i1, align 4
    \\  %v2 = load.i32 %i2, align 4
    \\  %v3 = load.i32 %i3, align 4
    \\  %a0 = add.i32 %v0, 1
    \\  %a1 = add.i32 %v1, 1
    \\  %a2 = add.i32 %v2, 1
    \\  %a3 = add.i32 %v3, 1
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 4
    \\  %o2 = ptradd %out, 8
    \\  %o3 = ptradd %out, 12
    \\  store.i32 %o0, %a0, align 4, volatile
    \\  store.i32 %o1, %a1, align 4, volatile
    \\  store.i32 %o2, %a2, align 4, volatile
    \\  store.i32 %o3, %a3, align 4, volatile
    \\  %r = load.i32 %o0, align 4
    \\  ret %r
    \\}
    \\
    \\func @flagged_ops() -> i32 {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %i0 = ptradd %in, 0
    \\  %i1 = ptradd %in, 4
    \\  %i2 = ptradd %in, 8
    \\  %i3 = ptradd %in, 12
    \\  %v0 = load.i32 %i0, align 4
    \\  %v1 = load.i32 %i1, align 4
    \\  %v2 = load.i32 %i2, align 4
    \\  %v3 = load.i32 %i3, align 4
    \\  %a0 = add.i32 %v0, 1, nsw
    \\  %a1 = add.i32 %v1, 1, nsw
    \\  %a2 = add.i32 %v2, 1, nsw
    \\  %a3 = add.i32 %v3, 1, nsw
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 4
    \\  %o2 = ptradd %out, 8
    \\  %o3 = ptradd %out, 12
    \\  store.i32 %o0, %a0, align 4
    \\  store.i32 %o1, %a1, align 4
    \\  store.i32 %o2, %a2, align 4
    \\  store.i32 %o3, %a3, align 4
    \\  %r = load.i32 %o0, align 4
    \\  ret %r
    \\}
    \\
    \\func @secret_ops() -> i32 {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %i0 = ptradd %in, 0
    \\  %i1 = ptradd %in, 4
    \\  %i2 = ptradd %in, 8
    \\  %i3 = ptradd %in, 12
    \\  %v0 = load.i32 %i0, align 4
    \\  %v1 = load.i32 %i1, align 4
    \\  %v2 = load.i32 %i2, align 4
    \\  %v3 = load.i32 %i3, align 4
    \\  %a0 = secret add.i32 %v0, 1
    \\  %a1 = secret add.i32 %v1, 1
    \\  %a2 = secret add.i32 %v2, 1
    \\  %a3 = secret add.i32 %v3, 1
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 4
    \\  %o2 = ptradd %out, 8
    \\  %o3 = ptradd %out, 12
    \\  store.i32 %o0, %a0, align 4
    \\  store.i32 %o1, %a1, align 4
    \\  store.i32 %o2, %a2, align 4
    \\  store.i32 %o3, %a3, align 4
    \\  %r = load.i32 %o0, align 4
    \\  ret %r
    \\}
    \\
    \\func @already_vector() -> i32 {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %v = load.v4xi32 %in, align 4
    \\  %k = const.i32 7
    \\  %s = splat.v4xi32 %k
    \\  %a = add.v4xi32 %v, %s
    \\  store.v4xi32 %out, %a, align 4
    \\  %r = load.i32 %out, align 4
    \\  ret %r
    \\}
    \\
    \\func @partial_group() -> i32 {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %i0 = ptradd %in, 0
    \\  %i1 = ptradd %in, 4
    \\  %i2 = ptradd %in, 8
    \\  %v0 = load.i32 %i0, align 4
    \\  %v1 = load.i32 %i1, align 4
    \\  %v2 = load.i32 %i2, align 4
    \\  %a0 = add.i32 %v0, 1
    \\  %a1 = add.i32 %v1, 1
    \\  %a2 = add.i32 %v2, 1
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 4
    \\  %o2 = ptradd %out, 8
    \\  store.i32 %o0, %a0, align 4
    \\  store.i32 %o1, %a1, align 4
    \\  store.i32 %o2, %a2, align 4
    \\  %r0 = load.i32 %o0, align 4
    \\  %r1 = load.i32 %o1, align 4
    \\  %r2 = load.i32 %o2, align 4
    \\  %m1 = mul.i32 %r1, 10
    \\  %m2 = mul.i32 %r2, 100
    \\  %s0 = add.i32 %r0, %m1
    \\  %s1 = add.i32 %s0, %m2
    \\  ret %s1
    \\}
    \\
;

fn expectNoVectorization(source: []const u8, names: []const []const u8) !void {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseValid(&orig_ctx, source);
    const opt = try parseValid(&opt_ctx, source);
    try optimizeChecked(opt, 3);

    for (names) |name| {
        const kernel = opt.findFunction(name).?;
        try std.testing.expectEqual(@as(usize, 0), countVectorStores(kernel));
        try std.testing.expectEqual(@as(usize, 0), countVectorLoads(kernel));
        try expectSameScalar(orig.findFunction(name).?, kernel);
    }
}

test "slp skips unsafe or mismatched groups" {
    try expectNoVectorization(edge_source, &.{
        "non_contiguous",
        "different_ops",
        "mismatched_types",
        "misaligned",
        "outside_use",
        "intervening_call",
        "intervening_store",
        "volatile_loads",
        "volatile_stores",
        "flagged_ops",
        "secret_ops",
    });
}

test "slp handles partial groups and already-vector code" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseValid(&orig_ctx, edge_source);
    const opt = try parseValid(&opt_ctx, edge_source);
    try optimizeChecked(opt, 3);

    const partial = opt.findFunction("partial_group").?;
    try std.testing.expectEqual(@as(usize, 1), countVectorStores(partial));
    try std.testing.expectEqual(@as(usize, 1), countScalarStores(partial));
    try std.testing.expectEqual(@as(usize, 1), countVectorLoads(partial));
    try std.testing.expectEqual(@as(usize, 1), countVectorOp(partial, .add));
    const partial_vec_store = findVectorValue(partial, .store, 2).?;
    try std.testing.expectEqual(@as(u32, 64), partial_vec_store.operands[1].ty.totalBits());
    try expectSameScalar(orig.findFunction("partial_group").?, partial);

    const already = opt.findFunction("already_vector").?;
    try std.testing.expectEqual(@as(usize, 1), countVectorStores(already));
    try std.testing.expectEqual(@as(usize, 1), countVectorLoads(already));
    try std.testing.expectEqual(@as(usize, 1), countVectorOp(already, .add));
    try std.testing.expectEqual(@as(usize, 0), countScalarStores(already));
    try expectSameScalar(orig.findFunction("already_vector").?, already);

    const unrelated = opt.findFunction("unrelated_store").?;
    try std.testing.expectEqual(@as(usize, 1), countVectorStores(unrelated));
    try std.testing.expectEqual(@as(usize, 1), countScalarStores(unrelated));
    try expectSameScalar(orig.findFunction("unrelated_store").?, unrelated);
}
