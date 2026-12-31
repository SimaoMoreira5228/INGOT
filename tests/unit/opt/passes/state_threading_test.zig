const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");
const state_threading = @import("../../../../src/opt/passes/state_threading.zig");

const alloc = std.testing.allocator;

// NOTE: reads sixteen two-bit symbols; the counters and the last state show the path taken.
const source =
    \\func @machine(%x: i64) -> i64 {
    \\entry:
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  %two = const.i64 2
    \\  %three = const.i64 3
    \\  br head(%zero, %x, %zero, %zero)
    \\head(%s: i64, %w: i64, %i: i64, %acc: i64):
    \\  %limit = const.i64 16
    \\  %more = icmp.ult.i64 %i, %limit
    \\  brif %more, body, done
    \\body:
    \\  %sym = and.i64 %w, %three
    \\  %rest = lshr.i64 %w, %two
    \\  %next = add.i64 %i, %one
    \\  %is0 = icmp.eq.i64 %s, %zero
    \\  brif %is0, s0, t1
    \\t1:
    \\  %is1 = icmp.eq.i64 %s, %one
    \\  brif %is1, s1, t2
    \\t2:
    \\  %is2 = icmp.eq.i64 %s, %two
    \\  brif %is2, s2, s3
    \\s0:
    \\  %a0 = icmp.eq.i64 %sym, %zero
    \\  %up = add.i64 %acc, %one
    \\  brif %a0, latch(%one, %up), latch(%two, %acc)
    \\s1:
    \\  %a1 = icmp.eq.i64 %sym, %one
    \\  %ten = const.i64 10
    \\  %more1 = add.i64 %acc, %ten
    \\  brif %a1, latch(%two, %more1), latch(%s, %acc)
    \\s2:
    \\  %a2 = icmp.eq.i64 %sym, %two
    \\  %hundred = const.i64 100
    \\  %more2 = add.i64 %acc, %hundred
    \\  brif %a2, latch(%three, %acc), latch(%zero, %more2)
    \\s3:
    \\  %thousand = const.i64 1000
    \\  %more3 = add.i64 %acc, %thousand
    \\  br latch(%zero, %more3)
    \\latch(%ns: i64, %na: i64):
    \\  br head(%ns, %rest, %next, %na)
    \\done:
    \\  %eight = const.i64 8
    \\  %high = mul.i64 %acc, %eight
    \\  %result = add.i64 %high, %s
    \\  ret %result
    \\}
    \\
;

const inputs = [_]u64{
    0,
    0x1,
    0x5555_5555,
    0xaaaa_aaaa,
    0xffff_ffff,
    0x1234_5678,
    0x9e37_79b9,
    0xdead_beef,
};

fn evaluate(ctx: *ir.Context, module: *ir.Module, input: u64) !u64 {
    const func = module.findFunction("machine").?;
    const argument = interp.Result{
        .ty = try ctx.typeInt(64),
        .bits = input,
    };
    const result = try interp.evalFunction(alloc, func, &.{argument});
    defer result.deinit(alloc);
    return @truncate(result.bits);
}

test "state threading keeps the results of a state machine" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try text.parseModule(alloc, &orig_ctx, source);
    const opt = try text.parseModule(alloc, &opt_ctx, source);
    try verifier.verifyModule(alloc, opt);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const func = opt.findFunction("machine").?;
    const blocks_before = func.blocks.items.len;

    try std.testing.expect(try state_threading.threadStateMachines(arena_state.allocator(), func));
    try verifier.verifyModule(alloc, opt);
    try std.testing.expect(func.blocks.items.len > blocks_before);

    for (inputs) |input| {
        const expected = try evaluate(&orig_ctx, orig, input);
        try std.testing.expectEqual(expected, try evaluate(&opt_ctx, opt, input));
    }
}

test "jit compiles a threaded state machine with matching results" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var jit_ctx = try ir.Context.init(alloc);
    defer jit_ctx.deinit();
    const orig = try text.parseModule(alloc, &orig_ctx, source);
    const jit_module = try text.parseModule(alloc, &jit_ctx, source);

    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(jit_module, .{ .opt_level = 2 });
    try verifier.verifyModule(alloc, jit_module);

    const raw = jit.lookup("machine") orelse return error.MissingFunction;
    const machine: *const fn (u64) callconv(.c) u64 = @ptrCast(@alignCast(raw));
    for (inputs) |input| {
        try std.testing.expectEqual(try evaluate(&orig_ctx, orig, input), machine(input));
    }
}
