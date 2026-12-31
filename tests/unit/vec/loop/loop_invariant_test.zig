const std = @import("std");
const jit_mod = @import("../../../../src/jit/mod.zig");
const ir = @import("../../../../src/ir/mod.zig");
const support = @import("loop_test_support.zig");

const alloc = std.testing.allocator;

const source =
    \\func @add_at(%out: ptr, %k: ptr, %n: i64) -> void {
    \\entry:
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%zero)
    \\loop(%i: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, exit
    \\body:
    \\  %off = shl.i64 %i, 2
    \\  %p = ptradd %out, %off
    \\  %v = load.i32 %p, align 4
    \\  %added = load.i32 %k, align 4
    \\  %sum = add.i32 %v, %added
    \\  store.i32 %p, %sum, align 4
    \\  br latch
    \\latch:
    \\  %next = add.i64 %i, %one
    \\  br loop(%next)
    \\exit:
    \\  ret
    \\}
    \\func @add_next(%out: ptr, %in: ptr, %n: i64) -> void {
    \\entry:
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%zero)
    \\loop(%i: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, exit
    \\body:
    \\  %next = add.i64 %i, %one
    \\  %off = shl.i64 %i, 2
    \\  %next_off = shl.i64 %next, 2
    \\  %p = ptradd %in, %off
    \\  %q = ptradd %in, %next_off
    \\  %a = load.i32 %p, align 4
    \\  %b = load.i32 %q, align 4
    \\  %sum = add.i32 %a, %b
    \\  %r = ptradd %out, %off
    \\  store.i32 %r, %sum, align 4
    \\  br latch
    \\latch:
    \\  br loop(%next)
    \\exit:
    \\  ret
    \\}
    \\func @add_extended(%out: ptr, %in: ptr, %n: i32) -> void {
    \\entry:
    \\  %zero = const.i32 0
    \\  %one = const.i32 1
    \\  br loop(%zero)
    \\loop(%i: i32):
    \\  %cond = icmp.slt.i32 %i, %n
    \\  brif %cond, body, exit
    \\body:
    \\  %after = add.i32 %one, %i, nsw
    \\  %wide = sext.i64 %i
    \\  %after_wide = sext.i64 %after
    \\  %off = shl.i64 %wide, 2
    \\  %after_off = shl.i64 %after_wide, 2
    \\  %p = ptradd %in, %off
    \\  %q = ptradd %in, %after_off
    \\  %a = load.i32 %p, align 4
    \\  %b = load.i32 %q, align 4
    \\  %sum = add.i32 %a, %b
    \\  %r = ptradd %out, %off
    \\  store.i32 %r, %sum, align 4
    \\  br latch
    \\latch:
    \\  br loop(%after)
    \\exit:
    \\  ret
    \\}
    \\
;

test "loop vectorizes invariant loads and an index shared with the induction step" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try support.parseValid(&ctx, source);

    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = 3 });

    const add_at = module.findFunction("add_at").?;
    const add_next = module.findFunction("add_next").?;
    try std.testing.expectEqual(@as(usize, 1), support.countVectorOp(add_at, .store));
    try std.testing.expectEqual(@as(usize, 1), support.countVectorOp(add_next, .store));
    try std.testing.expectEqual(@as(usize, 2), support.countVectorOp(add_next, .load));
    const add_extended = module.findFunction("add_extended").?;
    try std.testing.expectEqual(@as(usize, 2), support.countVectorOp(add_extended, .load));

    const Fn = *const fn ([*]i32, [*]i32, i64) callconv(.c) void;
    const add_at_fn = @as(Fn, @ptrCast(@alignCast(jit.lookup("add_at") orelse return error.MissingFunction)));
    const add_next_fn = @as(Fn, @ptrCast(@alignCast(jit.lookup("add_next") orelse return error.MissingFunction)));
    const Narrow = *const fn ([*]i32, [*]i32, i32) callconv(.c) void;
    const add_extended_fn = @as(Narrow, @ptrCast(@alignCast(jit.lookup("add_extended") orelse return error.MissingFunction)));

    const initial = [_]i32{ 10, -4, 7, 13, 2, -8, 9, 21, 5, 6 };
    for ([_]usize{ 0, 1, 3, 4, 9 }) |n| {
        // NOTE: `k` points into `out` at every position, where an early store must change later sums.
        for (0..initial.len) |k| {
            var out = initial;
            var expected = initial;
            add_at_fn(&out, @ptrCast(&out[k]), @intCast(n));
            for (0..n) |i| expected[i] +%= expected[k];
            try std.testing.expectEqualSlices(i32, &expected, &out);
        }

        var input = initial;
        var out: [10]i32 = @splat(-99);
        add_next_fn(&out, &input, @intCast(n));
        for (0..out.len) |i| {
            const expected = if (i < n) input[i] +% input[i + 1] else -99;
            try std.testing.expectEqual(expected, out[i]);
        }

        var extended: [10]i32 = @splat(-99);
        add_extended_fn(&extended, &input, @intCast(n));
        try std.testing.expectEqualSlices(i32, &out, &extended);
    }
}
