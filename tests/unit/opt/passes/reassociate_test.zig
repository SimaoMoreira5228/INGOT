const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");
const optimize = @import("../../../../src/opt/mod.zig");
const reassociate = @import("../../../../src/opt/passes/reassociate.zig");

const alloc = std.testing.allocator;

fn parseModule(ctx: *ir.Context, input: []const u8) !*ir.Module {
    return text.parseModule(alloc, ctx, input);
}

fn optimizeChecked(module: *ir.Module) !void {
    try verifier.verifyModule(alloc, module);
    try optimize.optimizeModule(alloc, module, 2);
    try verifier.verifyModule(alloc, module);
}

fn evalInt(
    ctx: *ir.Context,
    module: *ir.Module,
    name: []const u8,
    width: u16,
    args: []const i128,
) !interp.Result {
    const func = module.findFunction(name) orelse return error.MissingFunction;
    const arg_ty = try ctx.typeInt(width);
    var inputs: [8]interp.Result = undefined;
    if (args.len > inputs.len) return error.TooManyArguments;
    for (args, 0..) |arg, i| {
        inputs[i] = interp.Result.fromInt(arg_ty, arg);
    }
    return interp.evalFunction(alloc, func, inputs[0..args.len]);
}

fn expectSameInt(
    orig_ctx: *ir.Context,
    orig: *ir.Module,
    opt_ctx: *ir.Context,
    opt: *ir.Module,
    name: []const u8,
    width: u16,
    arg_sets: []const []const i128,
) !void {
    for (arg_sets) |args| {
        const before = try evalInt(orig_ctx, orig, name, width, args);
        defer before.deinit(alloc);
        const after = try evalInt(opt_ctx, opt, name, width, args);
        defer after.deinit(alloc);
        try std.testing.expectEqual(before.poison, after.poison);
        try std.testing.expectEqual(before.bits, after.bits);
        try std.testing.expectEqual(before.wide == null, after.wide == null);
    }
}

fn countOp(func: *ir.Function, op: ir.Op) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |v| : (cur = v.next) {
            if (v.op == op) count += 1;
        }
    }
    return count;
}

fn retOperand(func: *ir.Function) ?*ir.Value {
    for (func.blocks.items) |block| {
        const term = block.last orelse continue;
        if (term.op != .ret) continue;
        if (term.operands.len != 1) continue;
        return term.operands[0];
    }
    return null;
}

fn addDepth(v: *ir.Value) usize {
    if (v.op != .add) return 0;
    if (v.operands.len != 2) return 0;
    const left = addDepth(v.operands[0]);
    const right = addDepth(v.operands[1]);
    return 1 + @max(left, right);
}

// NOTE: a rewritten sum leaves its old nodes behind until dead code is removed, so only the needed count.
fn countNeededAdds(
    arena: std.mem.Allocator,
    seen: *std.AutoHashMapUnmanaged(*ir.Value, void),
    value: *ir.Value,
) !usize {
    if ((try seen.getOrPut(arena, value)).found_existing) return 0;
    var count: usize = @intFromBool(value.op == .add);
    for (value.operands) |operand| count += try countNeededAdds(arena, seen, operand);
    return count;
}

const source =
    \\func @add_const(%x: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 3
    \\  %b = add.i64 %a, 4
    \\  ret %b
    \\}
    \\
    \\func @mul_const(%x: i64) -> i64 {
    \\entry:
    \\  %a = mul.i64 %x, 3
    \\  %b = mul.i64 %a, 4
    \\  ret %b
    \\}
    \\
    \\func @and_const(%x: i64) -> i64 {
    \\entry:
    \\  %a = and.i64 %x, 240
    \\  %b = and.i64 %a, 243
    \\  ret %b
    \\}
    \\
    \\func @or_const(%x: i64) -> i64 {
    \\entry:
    \\  %a = or.i64 %x, 16
    \\  %b = or.i64 %a, 33
    \\  ret %b
    \\}
    \\
    \\func @xor_const(%x: i64) -> i64 {
    \\entry:
    \\  %a = xor.i64 %x, 5
    \\  %b = xor.i64 %a, 9
    \\  ret %b
    \\}
    \\
    \\func @add_wrap_i8(%x: i8) -> i8 {
    \\entry:
    \\  %a = add.i8 %x, 200
    \\  %b = add.i8 %a, 100
    \\  ret %b
    \\}
    \\
    \\func @mul_wrap_i8(%x: i8) -> i8 {
    \\entry:
    \\  %a = mul.i8 %x, 100
    \\  %b = mul.i8 %a, 3
    \\  ret %b
    \\}
    \\
    \\func @flagged(%x: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 3, nsw
    \\  %b = add.i64 %a, 4
    \\  %c = add.i64 %b, 5, nuw
    \\  ret %c
    \\}
    \\
    \\func @poison(%x: i8, %y: i8) -> i8 {
    \\entry:
    \\  %a = add.i8 %x, %y, nsw
    \\  %b = add.i8 %a, 3
    \\  %c = add.i8 %b, 4
    \\  ret %c
    \\}
    \\
    \\func @balanced(%a: i64, %b: i64, %c: i64, %d: i64, %e: i64, %f: i64, %g: i64, %h: i64) -> i64 {
    \\entry:
    \\  %ab = add.i64 %a, %b
    \\  %abc = add.i64 %ab, %c
    \\  %abcd = add.i64 %abc, %d
    \\  %abcde = add.i64 %abcd, %e
    \\  %abcdef = add.i64 %abcde, %f
    \\  %abcdefg = add.i64 %abcdef, %g
    \\  %abcdefgh = add.i64 %abcdefg, %h
    \\  ret %abcdefgh
    \\}
    \\
    \\func @i32_const(%x: i32) -> i32 {
    \\entry:
    \\  %a = add.i32 %x, 3
    \\  %b = add.i32 %a, 4
    \\  ret %b
    \\}
    \\
    \\func @i128_const(%x: i128) -> i128 {
    \\entry:
    \\  %a = add.i128 %x, 5
    \\  %b = add.i128 %a, 7
    \\  ret %b
    \\}
;

const jit_source =
    \\func @jit_reassoc(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 3
    \\  %b = add.i64 %y, 4
    \\  %c = add.i64 %a, %b
    \\  %d = sub.i64 %c, %x
    \\  ret %d
    \\}
;

const wide_source =
    \\func @wide256(%x: i256) -> i256 {
    \\entry:
    \\  %a = add.i256 %x, 1000000000000000000000000000000
    \\  %b = add.i256 %a, 234
    \\  ret %b
    \\}
    \\
    \\func @wide256_const() -> i256 {
    \\entry:
    \\  %a = add.i256 1000000000000000000000000000000, 234
    \\  ret %a
    \\}
;

test "reassociation combines constants across associative operations" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, source);
    const opt = try parseModule(&opt_ctx, source);
    try optimizeChecked(opt);

    const add_func = opt.findFunction("add_const").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(add_func, .add));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("mul_const").?, .mul));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("and_const").?, .and_));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("or_const").?, .or_));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("xor_const").?, .xor));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("add_wrap_i8").?, .add));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("mul_wrap_i8").?, .mul));

    const i64_args = [_][]const i128{
        &.{0},
        &.{7},
        &.{-3},
        &.{123456789},
    };
    for ([_][]const u8{ "add_const", "mul_const", "and_const", "or_const", "xor_const" }) |name| {
        try expectSameInt(&orig_ctx, orig, &opt_ctx, opt, name, 64, &i64_args);
    }

    const i8_args = [_][]const i128{
        &.{0},
        &.{5},
        &.{-7},
        &.{100},
    };
    try expectSameInt(&orig_ctx, orig, &opt_ctx, opt, "add_wrap_i8", 8, &i8_args);
    try expectSameInt(&orig_ctx, orig, &opt_ctx, opt, "mul_wrap_i8", 8, &i8_args);

    const i32_args = [_][]const i128{
        &.{0},
        &.{11},
        &.{-9},
    };
    try expectSameInt(&orig_ctx, orig, &opt_ctx, opt, "i32_const", 32, &i32_args);

    const i128_args = [_][]const i128{
        &.{0},
        &.{1234567890123456789},
        &.{-987654321},
    };
    try expectSameInt(&orig_ctx, orig, &opt_ctx, opt, "i128_const", 128, &i128_args);
}

test "reassociation skips flagged operations and preserves poison" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, source);
    const opt = try parseModule(&opt_ctx, source);
    try optimizeChecked(opt);

    const flagged = opt.findFunction("flagged").?;
    try std.testing.expectEqual(@as(usize, 3), countOp(flagged, .add));

    const poison_func = opt.findFunction("poison").?;
    try std.testing.expectEqual(@as(usize, 2), countOp(poison_func, .add));

    const safe_args = [_][]const i128{
        &.{ 1, 2 },
        &.{ -4, 9 },
        &.{ 0, 0 },
    };
    try expectSameInt(&orig_ctx, orig, &opt_ctx, opt, "poison", 8, &safe_args);

    const poison_args = [_][]const i128{
        &.{ 127, 1 },
        &.{ -128, -1 },
    };
    for (poison_args) |args| {
        const before = try evalInt(&orig_ctx, orig, "poison", 8, args);
        defer before.deinit(alloc);
        const after = try evalInt(&opt_ctx, opt, "poison", 8, args);
        defer after.deinit(alloc);
        try std.testing.expect(before.poison);
        try std.testing.expectEqual(before.poison, after.poison);
    }

    const flagged_args = [_][]const i128{
        &.{0},
        &.{17},
        &.{-5},
    };
    try expectSameInt(&orig_ctx, orig, &opt_ctx, opt, "flagged", 64, &flagged_args);
}

test "reassociation balances deep chains and keeps widths" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, source);
    const opt = try parseModule(&opt_ctx, source);
    try optimizeChecked(opt);

    const balanced = opt.findFunction("balanced").?;
    try std.testing.expectEqual(@as(usize, 7), countOp(balanced, .add));
    const root = retOperand(balanced) orelse return error.MissingReturn;
    try std.testing.expect(addDepth(root) <= 3);

    const arg_sets = [_][]const i128{
        &.{ 1, 2, 3, 4, 5, 6, 7, 8 },
        &.{ 0, -1, 0, -1, 10, 20, -30, 40 },
        &.{ 100, 200, 300, 400, 500, 600, 700, 800 },
    };
    try expectSameInt(&orig_ctx, orig, &opt_ctx, opt, "balanced", 64, &arg_sets);
}

test "reassociate pass is verifiable and idempotent" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, source);
    try verifier.verifyModule(alloc, module);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    const add_func = module.findFunction("add_const").?;
    const first = try reassociate.reassociate(temp, add_func);
    try std.testing.expect(first);
    try verifier.verifyModule(alloc, module);

    const second = try reassociate.reassociate(temp, add_func);
    try std.testing.expect(!second);
    try verifier.verifyModule(alloc, module);

    const flagged = module.findFunction("flagged").?;
    const flagged_changed = try reassociate.reassociate(temp, flagged);
    try std.testing.expect(!flagged_changed);
    try verifier.verifyModule(alloc, module);
}

test "reassociation handles wide integer constants" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, wide_source);
    try optimizeChecked(module);

    const wide = module.findFunction("wide256").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(wide, .add));
    const constant = module.findFunction("wide256_const").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(constant, .add));
    try std.testing.expectEqual(@as(usize, 1), countOp(constant, .const_int));

    const result = try interp.evalFunction(alloc, constant, &.{});
    defer result.deinit(alloc);
    try std.testing.expect(!result.poison);
}

test "jit compiles reassociated arithmetic with matching results" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var jit_ctx = try ir.Context.init(alloc);
    defer jit_ctx.deinit();

    const orig = try parseModule(&orig_ctx, jit_source);
    const jit_module = try parseModule(&jit_ctx, jit_source);

    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(jit_module, .{ .opt_level = 2 });
    try verifier.verifyModule(alloc, jit_module);

    const raw = jit.lookup("jit_reassoc") orelse return error.MissingFunction;
    const jit_fn: *const fn (i64, i64) callconv(.c) i64 = @ptrCast(@alignCast(raw));
    const arg_sets = [_][2]i64{
        .{ 1, 2 },
        .{ -5, 9 },
        .{ 1000, -999 },
        .{ 0, 0 },
    };
    for (arg_sets) |args| {
        const interpreted = try evalInt(&orig_ctx, orig, "jit_reassoc", 64, &.{ args[0], args[1] });
        defer interpreted.deinit(alloc);
        const expected: i64 = @bitCast(@as(u64, @truncate(interpreted.bits)));
        try std.testing.expectEqual(expected, jit_fn(args[0], args[1]));
    }
}

const shared_source =
    \\func @shared_dag(%x: i64) -> i64 {
    \\entry:
    \\  %a0 = add.i64 %x, %x
    \\  %a1 = add.i64 %a0, %a0
    \\  %a2 = add.i64 %a1, %a1
    \\  %a3 = add.i64 %a2, %a2
    \\  %a4 = add.i64 %a3, %a3
    \\  %a5 = add.i64 %a4, %a4
    \\  %a6 = add.i64 %a5, %a5
    \\  %a7 = add.i64 %a6, %a6
    \\  %a8 = add.i64 %a7, %a7
    \\  %a9 = add.i64 %a8, %a8
    \\  %a10 = add.i64 %a9, %a9
    \\  %a11 = add.i64 %a10, %a10
    \\  %a12 = add.i64 %a11, %a11
    \\  %a13 = add.i64 %a12, %a12
    \\  %a14 = add.i64 %a13, %a13
    \\  %a15 = add.i64 %a14, %a14
    \\  %a16 = add.i64 %a15, %a15
    \\  %a17 = add.i64 %a16, %a16
    \\  %a18 = add.i64 %a17, %a17
    \\  ret %a18
    \\}
    \\;
;

test "reassociation bounds shared expression DAG expansion" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, shared_source);
    const opt = try parseModule(&opt_ctx, shared_source);
    const func = opt.findFunction("shared_dag").?;
    const before = func.values.items.len;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    try std.testing.expect(!try reassociate.reassociate(temp, func));
    try verifier.verifyModule(alloc, opt);
    try std.testing.expectEqual(before, func.values.items.len);
    try optimizeChecked(opt);

    const arg_sets = [_][]const i128{
        &.{0},
        &.{1},
        &.{-7},
        &.{123456789},
    };
    try expectSameInt(&orig_ctx, orig, &opt_ctx, opt, "shared_dag", 64, &arg_sets);
}

test "reassociate leaves a sum that has other users in one piece" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx,
        \\func @running_sum(%a: i32, %b: i32, %c: i32, %d: i32) -> i32 {
        \\entry:
        \\  %first = add.i32 %a, %b
        \\  %mixed = xor.i32 %first, %d
        \\  %second = add.i32 %first, %c
        \\  %third = add.i32 %second, %mixed
        \\  ret %third
        \\}
        \\
    );
    const func = module.findFunction("running_sum").?;

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    _ = try reassociate.reassociate(arena.allocator(), func);
    try verifier.verifyModule(alloc, module);

    var seen: std.AutoHashMapUnmanaged(*ir.Value, void) = .empty;
    const result = retOperand(func).?;
    try std.testing.expectEqual(@as(usize, 3), try countNeededAdds(arena.allocator(), &seen, result));
}
