const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const optimize = @import("../../../../src/opt/mod.zig");
const specialize = @import("../../../../src/opt/passes/specialize.zig");

const alloc = std.testing.allocator;

fn parseModule(ctx: *ir.Context, source: []const u8) !*ir.Module {
    return text.parseModule(alloc, ctx, source);
}

fn optimizeChecked(module: *ir.Module, opt_level: u8) !void {
    try verifier.verifyModule(alloc, module);
    try optimize.optimizeModule(alloc, module, opt_level);
    try verifier.verifyModule(alloc, module);
}

fn evalInt(ctx: *ir.Context, module: *ir.Module, name: []const u8, args: []const i64) !interp.Result {
    _ = ctx;
    const func = module.findFunction(name) orelse return error.MissingFunction;
    var inputs: [8]interp.Result = undefined;
    if (args.len > inputs.len or args.len != func.params.items.len) return error.ArgumentCountMismatch;
    for (func.params.items, args, 0..) |param, arg, index| {
        if (!param.ty.isInt() or param.ty.bits > 64) return error.UnsupportedType;
        const raw: u128 = @as(u64, @bitCast(arg));
        const bits = if (param.ty.bits >= 64) raw else raw & ((@as(u128, 1) << @intCast(param.ty.bits)) - 1);
        inputs[index] = .{ .ty = param.ty, .bits = bits };
    }
    return interp.evalFunction(alloc, func, inputs[0..args.len]);
}

fn expectSameCalls(
    orig_ctx: *ir.Context,
    orig: *ir.Module,
    opt_ctx: *ir.Context,
    opt: *ir.Module,
    name: []const u8,
    arg_sets: []const []const i64,
) !void {
    for (arg_sets) |args| {
        const before = try evalInt(orig_ctx, orig, name, args);
        defer before.deinit(alloc);
        const after = try evalInt(opt_ctx, opt, name, args);
        defer after.deinit(alloc);
        try std.testing.expectEqual(before.poison, after.poison);
        try std.testing.expectEqual(before.bits, after.bits);
    }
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

fn findCallCallee(func: *ir.Function) ?*ir.Function {
    for (func.values.items) |value| {
        if (value.op != .call) continue;
        return switch (value.extra) {
            .call => |info| switch (info.callee) {
                .function => |callee| callee,
                else => null,
            },
            else => null,
        };
    }
    return null;
}

const spec_source =
    \\func @choose(%flag: i64) -> i64 {
    \\entry:
    \\  %zero = const.i64 0
    \\  %c = icmp.ne.i64 %flag, %zero
    \\  brif %c, yes, no
    \\yes:
    \\  %a = const.i64 10
    \\  ret %a
    \\no:
    \\  %b = const.i64 20
    \\  ret %b
    \\}
    \\
    \\func @mixed(%flag: i64, %x: i64) -> i64 {
    \\entry:
    \\  %one = const.i64 1
    \\  %c = icmp.eq.i64 %flag, %one
    \\  brif %c, yes, no
    \\yes:
    \\  %r1 = add.i64 %x, %flag
    \\  ret %r1
    \\no:
    \\  %r2 = sub.i64 %x, %flag
    \\  ret %r2
    \\}
    \\
    \\func @caller0() -> i64 {
    \\entry:
    \\  %zero = const.i64 0
    \\  %r = call.i64 @choose(%zero)
    \\  ret %r
    \\}
    \\
    \\func @caller0b() -> i64 {
    \\entry:
    \\  %zero = const.i64 0
    \\  %r = call.i64 @choose(%zero)
    \\  ret %r
    \\}
    \\
    \\func @caller5() -> i64 {
    \\entry:
    \\  %five = const.i64 5
    \\  %r = call.i64 @choose(%five)
    \\  ret %r
    \\}
    \\
    \\func @caller_var(%x: i64) -> i64 {
    \\entry:
    \\  %one = const.i64 1
    \\  %r = call.i64 @mixed(%one, %x)
    \\  ret %r
    \\}
    \\
    \\func @caller_var2(%x: i64) -> i64 {
    \\entry:
    \\  %two = const.i64 2
    \\  %r = call.i64 @mixed(%two, %x)
    \\  ret %r
    \\}
    \\
    \\func @caller_dyn(%x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 @choose(%x)
    \\  ret %r
    \\}
;

test "function specialization clones constant call sites and optimizes clones" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, spec_source);
    var opt = try parseModule(&opt_ctx, spec_source);
    try verifier.verifyModule(alloc, opt);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    try std.testing.expect(!try specialize.specializeModule(arena.allocator(), opt, 1));
    try std.testing.expect(try specialize.specializeModule(arena.allocator(), opt, 2));
    try verifier.verifyModule(alloc, opt);

    const caller0_clone = findCallCallee(opt.findFunction("caller0").?).?;
    const caller0b_clone = findCallCallee(opt.findFunction("caller0b").?).?;
    const caller5_clone = findCallCallee(opt.findFunction("caller5").?).?;
    const var_clone = findCallCallee(opt.findFunction("caller_var").?).?;
    const var2_clone = findCallCallee(opt.findFunction("caller_var2").?).?;
    try std.testing.expect(caller0_clone == caller0b_clone);
    try std.testing.expect(caller0_clone != opt.findFunction("choose").?);
    try std.testing.expect(caller5_clone != caller0_clone);
    try std.testing.expect(var_clone != var2_clone);
    try std.testing.expect(findCallCallee(opt.findFunction("caller_dyn").?) == opt.findFunction("choose").?);
    try std.testing.expectEqual(@as(usize, 12), opt.functions.items.len);

    for (opt.functions.items) |func| {
        try optimize.optimizeFunctionWithOptions(alloc, func, 2, .{});
    }
    try verifier.verifyModule(alloc, opt);
    try std.testing.expectEqual(@as(usize, 0), countOp(caller0_clone, .brif));
    try std.testing.expectEqual(@as(usize, 0), countOp(caller5_clone, .brif));
    try std.testing.expectEqual(@as(usize, 0), countOp(var_clone, .brif));
    try std.testing.expectEqual(@as(usize, 0), countOp(var2_clone, .brif));

    const no_args = [_][]const i64{&.{}};
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "caller0", &no_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "caller0b", &no_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "caller5", &no_args);
    const arg_sets = [_][]const i64{
        &.{0},
        &.{7},
        &.{-3},
        &.{1000},
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "caller_var", &arg_sets);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "caller_var2", &arg_sets);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "caller_dyn", &arg_sets);
}

test "optimization pipeline specializes non-inlineable constant-argument calls" {
    var source_buf: std.ArrayList(u8) = .empty;
    defer source_buf.deinit(alloc);
    try source_buf.appendSlice(alloc,
        \\func @big(%flag: i64, %x: i64) -> i64 {
        \\entry:
        \\  %zero = const.i64 0
        \\  %c = icmp.ne.i64 %flag, %zero
        \\  brif %c, yes, no
        \\no:
        \\  ret %x
        \\yes:
        \\  %one = const.i64 1
        \\  %v0 = add.i64 %x, %one
        \\
    );
    var index: usize = 1;
    while (index < 130) : (index += 1) {
        const line = try std.fmt.allocPrint(alloc, "  %v{d} = add.i64 %v{d}, %one\n", .{ index, index - 1 });
        defer alloc.free(line);
        try source_buf.appendSlice(alloc, line);
    }
    const ret_line = try std.fmt.allocPrint(alloc, "  ret %v{d}\n}}\n", .{index - 1});
    defer alloc.free(ret_line);
    try source_buf.appendSlice(alloc, ret_line);
    try source_buf.appendSlice(alloc,
        \\func @caller_zero(%x: i64) -> i64 {
        \\entry:
        \\  %zero = const.i64 0
        \\  %r = call.i64 @big(%zero, %x)
        \\  ret %r
        \\}
        \\func @caller_one(%x: i64) -> i64 {
        \\entry:
        \\  %one = const.i64 1
        \\  %r = call.i64 @big(%one, %x)
        \\  ret %r
        \\}
    );

    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, source_buf.items);
    const opt = try parseModule(&opt_ctx, source_buf.items);
    try optimizeChecked(opt, 2);

    try std.testing.expect(opt.functions.items.len > orig.functions.items.len);
    const zero_callee = findCallCallee(opt.findFunction("caller_zero").?).?;
    const one_callee = findCallCallee(opt.findFunction("caller_one").?).?;
    try std.testing.expect(zero_callee != opt.findFunction("big").?);
    try std.testing.expect(one_callee != opt.findFunction("big").?);
    try std.testing.expect(zero_callee != one_callee);
    try std.testing.expectEqual(@as(usize, 0), countOp(zero_callee, .brif));

    const args = [_][]const i64{
        &.{0},
        &.{5},
        &.{-7},
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "caller_zero", &args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "caller_one", &args);
}
