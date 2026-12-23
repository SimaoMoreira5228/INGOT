const std = @import("std");
const ir = @import("../../../../src/ir/ir.zig");
const text = @import("../../../../src/ir/text.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/interp.zig");
const optimize = @import("../../../../src/opt/optimize.zig");
const memory = @import("../../../../src/opt/mem/memory.zig");

const alloc = std.testing.allocator;

fn parseModule(ctx: *ir.Context, source: []const u8) !*ir.Module {
    return text.parseModule(alloc, ctx, source);
}

fn runMemoryPass(module: *ir.Module) !bool {
    try verifier.verifyModule(alloc, module);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    var changed = false;
    for (module.functions.items) |func| {
        const func_changed = try memory.optimizeMemory(temp, func);
        changed = changed or func_changed;
    }
    try verifier.verifyModule(alloc, module);
    return changed;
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

fn expectSameInt(orig: *ir.Module, opt_ctx: *ir.Context, opt: *ir.Module, name: []const u8, args: []const interp.Result) !void {
    const before = try interp.evalFunction(alloc, orig.findFunction(name).?, args);
    defer before.deinit(alloc);
    const opt_args = try alloc.alloc(interp.Result, args.len);
    defer alloc.free(opt_args);
    for (args, 0..) |arg, index| {
        opt_args[index] = arg;
        opt_args[index].ty = try opt_ctx.typeInt(arg.ty.bits);
    }
    const after = try interp.evalFunction(alloc, opt.findFunction(name).?, opt_args);
    defer after.deinit(alloc);
    try std.testing.expectEqual(before.poison, after.poison);
    try std.testing.expectEqual(before.bits, after.bits);
}

const cross_block_source =
    \\global @cg: i64 = 5
    \\func @cross_load() -> i64 {
    \\entry:
    \\  %p = global.addr @cg
    \\  %a = load.i64 %p, align 8
    \\  br next
    \\next:
    \\  %b = load.i64 %p, align 8
    \\  %r = add.i64 %a, %b
    \\  ret %r
    \\}
    \\func @branch_store(%c: i1) -> i64 {
    \\entry:
    \\  %p = global.addr @cg
    \\  %a = load.i64 %p, align 8
    \\  %nine = const.i64 9
    \\  brif %c, left, right
    \\left:
    \\  br join
    \\right:
    \\  store.i64 %p, %nine, align 8
    \\  br join
    \\join:
    \\  %b = load.i64 %p, align 8
    \\  %r = add.i64 %a, %b
    \\  ret %r
    \\}
    \\
;

test "memory pass forwards loads along single-predecessor blocks" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, cross_block_source);
    const opt = try parseModule(&opt_ctx, cross_block_source);
    try std.testing.expect(try runMemoryPass(opt));

    const cross = opt.findFunction("cross_load").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(cross, .load));
    const branch = opt.findFunction("branch_store").?;
    try std.testing.expectEqual(@as(usize, 2), countOp(branch, .load));

    try expectSameInt(orig, &opt_ctx, opt, "cross_load", &.{});
    const cty = try orig_ctx.typeInt(1);
    for ([_]u8{ 0, 1 }) |c| {
        try expectSameInt(orig, &opt_ctx, opt, "branch_store", &.{
            .{ .ty = cty, .bits = c },
        });
    }
}

const short_circuit_source =
    \\global @scg: i64 = 5
    \\func @short_circuit(%c: i1) -> i64 {
    \\entry:
    \\  %p = global.addr @scg
    \\  %base = load.i64 %p, align 8
    \\  %zero = const.i64 0
    \\  %z32 = const.i32 0
    \\  brif %c, check, join(%z32)
    \\check:
    \\  %v = load.i64 %p, align 8
    \\  %cmp = icmp.sgt.i64 %v, %zero
    \\  %z = zext.i32 %cmp
    \\  br join(%z)
    \\join(%flag: i32):
    \\  %cond = icmp.ne.i32 %flag, %z32
    \\  brif %cond, body, exit
    \\body:
    \\  %v2 = load.i64 %p, align 8
    \\  %r = add.i64 %base, %v2
    \\  ret %r
    \\exit:
    \\  ret %base
    \\}
    \\
;

test "optimizer forwards loads across a split short-circuit join" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, short_circuit_source);
    const opt = try parseModule(&opt_ctx, short_circuit_source);
    try verifier.verifyModule(alloc, opt);
    try optimize.optimizeModule(alloc, opt, 1);
    try verifier.verifyModule(alloc, opt);

    const kernel = opt.findFunction("short_circuit").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(kernel, .load));

    const cty = try orig_ctx.typeInt(1);
    for ([_]u8{ 0, 1 }) |c| {
        try expectSameInt(orig, &opt_ctx, opt, "short_circuit", &.{
            .{ .ty = cty, .bits = c },
        });
    }
}
