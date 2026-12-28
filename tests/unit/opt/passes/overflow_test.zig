const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const optimize = @import("../../../../src/opt/mod.zig");
const overflow = @import("../../../../src/opt/passes/overflow.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");

const alloc = std.testing.allocator;

fn parseModule(ctx: *ir.Context, input: []const u8) !*ir.Module {
    const module = try text.parseModule(alloc, ctx, input);
    try verifier.verifyModule(alloc, module);
    return module;
}

fn optimizeChecked(module: *ir.Module, level: u8) !void {
    try verifier.verifyModule(alloc, module);
    try optimize.optimizeModule(alloc, module, level);
    try verifier.verifyModule(alloc, module);
}

fn evalInt(ctx: *ir.Context, module: *ir.Module, name: []const u8, args: []const i64) !interp.Result {
    const func = module.findFunction(name) orelse return error.MissingFunction;
    const i64_ty = try ctx.typeInt(64);
    var inputs: [8]interp.Result = undefined;
    if (args.len > inputs.len) return error.TooManyArguments;
    for (args, 0..) |arg, index| {
        inputs[index] = .{
            .ty = i64_ty,
            .bits = @as(u128, @as(u64, @bitCast(arg))),
        };
    }
    return interp.evalFunction(alloc, func, inputs[0..args.len]);
}

fn expectSameOutcome(
    orig_ctx: *ir.Context,
    orig: *ir.Module,
    opt_ctx: *ir.Context,
    opt: *ir.Module,
    name: []const u8,
    arg_sets: []const []const i64,
) !void {
    for (arg_sets) |args| {
        const before = evalInt(orig_ctx, orig, name, args);
        if (before) |value| {
            defer value.deinit(alloc);
            const after = evalInt(opt_ctx, opt, name, args) catch |err| return err;
            defer after.deinit(alloc);
            try std.testing.expectEqual(value.poison, after.poison);
            try std.testing.expectEqual(value.bits, after.bits);
        } else |before_err| {
            if (evalInt(opt_ctx, opt, name, args)) |value| {
                var result = value;
                result.deinit(alloc);
                return error.ExpectedTrap;
            } else |after_err| {
                try std.testing.expectEqual(before_err, after_err);
            }
        }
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

fn countTrapArithmetic(func: *ir.Function) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (isTrapOp(value.op)) count += 1;
        }
    }
    return count;
}

fn isTrapOp(op: ir.Op) bool {
    return switch (op) {
        .add_trap_s,
        .add_trap_u,
        .sub_trap_s,
        .sub_trap_u,
        .mul_trap_s,
        .mul_trap_u,
        => true,
        else => false,
    };
}

fn countChecks(func: *ir.Function, trap_code: u16) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op == .check_bounds and value.trap_code == trap_code) count += 1;
        }
    }
    return count;
}

fn lookup3(jit: *jit_mod.Jit, name: []const u8) !*const fn (i64, i64, i64) callconv(.c) i64 {
    const raw = jit.lookup(name) orelse return error.MissingFunction;
    return @ptrCast(@alignCast(raw));
}

const source =
    \\global @sink: i64 = 0
    \\func @chain_add(%a: i64, %b: i64, %c: i64) -> i64 {
    \\entry:
    \\  %r1 = add.trap.s.i64 %a, %b, trap 42
    \\  %r2 = add.trap.s.i64 %r1, %c, trap 42
    \\  ret %r2
    \\}
    \\func @chain_mixed(%a: i64, %b: i64, %c: i64) -> i64 {
    \\entry:
    \\  %r1 = add.trap.u.i64 %a, %b, trap 7
    \\  %r2 = sub.trap.s.i64 %r1, %c, trap 7
    \\  ret %r2
    \\}
    \\func @chain_separator(%a: i64, %b: i64, %c: i64) -> i64 {
    \\entry:
    \\  %r1 = add.trap.s.i64 %a, %b, trap 9
    \\  %t = mul.i64 %r1, 2
    \\  %r2 = add.trap.s.i64 %t, %c, trap 9
    \\  ret %r2
    \\}
    \\func @chain_i8(%a: i64, %b: i64, %c: i64) -> i64 {
    \\entry:
    \\  %a8 = trunc.i8 %a
    \\  %b8 = trunc.i8 %b
    \\  %c8 = trunc.i8 %c
    \\  %r1 = add.trap.s.i8 %a8, %b8, trap 13
    \\  %r2 = add.trap.s.i8 %r1, %c8, trap 13
    \\  %r = sext.i64 %r2
    \\  ret %r
    \\}
    \\func @chain_diff_code(%a: i64, %b: i64, %c: i64) -> i64 {
    \\entry:
    \\  %r1 = add.trap.s.i64 %a, %b, trap 1
    \\  %r2 = add.trap.s.i64 %r1, %c, trap 2
    \\  ret %r2
    \\}
    \\func @chain_memory(%a: i64, %b: i64) -> i64 {
    \\entry:
    \\  %gp = global.addr @sink
    \\  %r1 = add.trap.s.i64 %a, %b, trap 5
    \\  store.i64 %gp, %r1, align 8
    \\  %r2 = add.trap.s.i64 %r1, %b, trap 5
    \\  ret %r2
    \\}
    \\func @chain_poison(%a: i64, %b: i64) -> i64 {
    \\entry:
    \\  %p = add.i64 %a, %b, nsw
    \\  %r1 = add.trap.s.i64 %p, %b, trap 3
    \\  %r2 = add.trap.s.i64 %r1, %a, trap 3
    \\  ret %r2
    \\}
;

test "merges adjacent trapping arithmetic checks with the same trap code" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, source);
    const opt = try parseModule(&opt_ctx, source);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    const merged = [_]struct { name: []const u8, code: u16 }{
        .{ .name = "chain_add", .code = 42 },
        .{ .name = "chain_mixed", .code = 7 },
        .{ .name = "chain_separator", .code = 9 },
        .{ .name = "chain_i8", .code = 13 },
    };
    for (merged) |case| {
        const func = opt.findFunction(case.name).?;
        try std.testing.expect(try overflow.mergeOverflowChecks(temp, func));
        try verifier.verifyModule(alloc, opt);
        try std.testing.expectEqual(@as(usize, 0), countTrapArithmetic(func));
        try std.testing.expectEqual(@as(usize, 1), countChecks(func, case.code));
    }

    const skipped = [_][]const u8{ "chain_diff_code", "chain_memory", "chain_poison" };
    for (skipped) |name| {
        const func = opt.findFunction(name).?;
        try std.testing.expect(!try overflow.mergeOverflowChecks(temp, func));
        try std.testing.expectEqual(@as(usize, 2), countTrapArithmetic(func));
        try std.testing.expectEqual(@as(usize, 0), countChecks(func, 1));
    }

    for (opt.functions.items) |func| {
        try std.testing.expect(!try overflow.mergeOverflowChecks(temp, func));
    }
    try verifier.verifyModule(alloc, opt);

    const max = std.math.maxInt(i64);
    const min = std.math.minInt(i64);
    const add_args = [_][]const i64{
        &.{ 1, 2, 3 },
        &.{ max, 1, 0 },
        &.{ 0, 0, max },
        &.{ max, 1, 1 },
        &.{ min, -1, 0 },
        &.{ 10, -4, 5 },
    };
    try expectSameOutcome(&orig_ctx, orig, &opt_ctx, opt, "chain_add", &add_args);
    try expectSameOutcome(&orig_ctx, orig, &opt_ctx, opt, "chain_separator", &add_args);
    try expectSameOutcome(&orig_ctx, orig, &opt_ctx, opt, "chain_diff_code", &add_args);
    try expectSameOutcome(&orig_ctx, orig, &opt_ctx, opt, "chain_i8", &add_args);

    const mixed_args = [_][]const i64{
        &.{ 1, 2, 3 },
        &.{ -1, 0, 1 },
        &.{ max, 1, 0 },
        &.{ 0, 0, min },
        &.{ max, 0, -1 },
    };
    try expectSameOutcome(&orig_ctx, orig, &opt_ctx, opt, "chain_mixed", &mixed_args);

    const memory_args = [_][]const i64{
        &.{ 1, 2 },
        &.{ max, 1 },
        &.{ -3, 7 },
    };
    try expectSameOutcome(&orig_ctx, orig, &opt_ctx, opt, "chain_memory", &memory_args);
    try expectSameOutcome(&orig_ctx, orig, &opt_ctx, opt, "chain_poison", &memory_args);
}

test "overflow merging is gated to O2 and preserves executed behavior" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    const orig = try parseModule(&orig_ctx, source);

    var o1_ctx = try ir.Context.init(alloc);
    defer o1_ctx.deinit();
    const o1 = try parseModule(&o1_ctx, source);
    try optimizeChecked(o1, 1);
    for ([_][]const u8{ "chain_add", "chain_mixed", "chain_separator", "chain_i8" }) |name| {
        const func = o1.findFunction(name).?;
        try std.testing.expectEqual(@as(usize, 2), countTrapArithmetic(func));
        try std.testing.expectEqual(@as(usize, 0), countOp(func, .check_bounds));
    }

    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const opt = try parseModule(&opt_ctx, source);
    try optimizeChecked(opt, 2);
    for ([_][]const u8{ "chain_add", "chain_mixed", "chain_separator", "chain_i8" }) |name| {
        const func = opt.findFunction(name).?;
        try std.testing.expectEqual(@as(usize, 0), countTrapArithmetic(func));
        try std.testing.expectEqual(@as(usize, 1), countOp(func, .check_bounds));
    }
    for ([_][]const u8{ "chain_diff_code", "chain_memory", "chain_poison" }) |name| {
        const func = opt.findFunction(name).?;
        try std.testing.expectEqual(@as(usize, 2), countTrapArithmetic(func));
    }

    const max = std.math.maxInt(i64);
    const min = std.math.minInt(i64);
    const add_args = [_][]const i64{
        &.{ 1, 2, 3 },
        &.{ max, 1, 0 },
        &.{ 0, 0, max },
        &.{ max, 1, 1 },
        &.{ min, -1, 0 },
        &.{ 10, -4, 5 },
    };
    try expectSameOutcome(&orig_ctx, orig, &opt_ctx, opt, "chain_add", &add_args);
    try expectSameOutcome(&orig_ctx, orig, &opt_ctx, opt, "chain_separator", &add_args);
    try expectSameOutcome(&orig_ctx, orig, &opt_ctx, opt, "chain_diff_code", &add_args);
    try expectSameOutcome(&orig_ctx, orig, &opt_ctx, opt, "chain_i8", &add_args);

    const mixed_args = [_][]const i64{
        &.{ 1, 2, 3 },
        &.{ -1, 0, 1 },
        &.{ max, 1, 0 },
        &.{ 0, 0, min },
        &.{ max, 0, -1 },
    };
    try expectSameOutcome(&orig_ctx, orig, &opt_ctx, opt, "chain_mixed", &mixed_args);

    const memory_args = [_][]const i64{
        &.{ 1, 2 },
        &.{ max, 1 },
        &.{ -3, 7 },
    };
    try expectSameOutcome(&orig_ctx, orig, &opt_ctx, opt, "chain_memory", &memory_args);
    try expectSameOutcome(&orig_ctx, orig, &opt_ctx, opt, "chain_poison", &memory_args);

    var jit_ctx = try ir.Context.init(alloc);
    defer jit_ctx.deinit();
    const jit_module = try parseModule(&jit_ctx, source);
    try optimizeChecked(jit_module, 2);

    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(jit_module, .{ .opt_level = 0 });

    const chain_add = try lookup3(&jit, "chain_add");
    const chain_mixed = try lookup3(&jit, "chain_mixed");
    const chain_separator = try lookup3(&jit, "chain_separator");
    const chain_i8 = try lookup3(&jit, "chain_i8");

    const safe_args = [_][3]i64{
        .{ 1, 2, 3 },
        .{ 10, -4, 5 },
        .{ 100, 200, -50 },
    };
    for (safe_args) |args| {
        const expected_add = try evalInt(&orig_ctx, orig, "chain_add", &args);
        defer expected_add.deinit(alloc);
        const add_bits: i64 = @bitCast(@as(u64, @truncate(expected_add.bits)));
        try std.testing.expectEqual(add_bits, chain_add(args[0], args[1], args[2]));

        const expected_separator = try evalInt(&orig_ctx, orig, "chain_separator", &args);
        defer expected_separator.deinit(alloc);
        const separator_bits: i64 = @bitCast(@as(u64, @truncate(expected_separator.bits)));
        try std.testing.expectEqual(separator_bits, chain_separator(args[0], args[1], args[2]));

        const expected_i8 = try evalInt(&orig_ctx, orig, "chain_i8", &args);
        defer expected_i8.deinit(alloc);
        const i8_bits: i64 = @bitCast(@as(u64, @truncate(expected_i8.bits)));
        try std.testing.expectEqual(i8_bits, chain_i8(args[0], args[1], args[2]));
    }

    const mixed_safe = [_][3]i64{
        .{ 1, 2, 3 },
        .{ 42, 7, 19 },
        .{ 0, 0, 5 },
    };
    for (mixed_safe) |args| {
        const expected = try evalInt(&orig_ctx, orig, "chain_mixed", &args);
        defer expected.deinit(alloc);
        const bits: i64 = @bitCast(@as(u64, @truncate(expected.bits)));
        try std.testing.expectEqual(bits, chain_mixed(args[0], args[1], args[2]));
    }
}

test "merged overflow checks report the location of the operation that failed" {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    const located =
        \\file @0 "lines.src"
        \\func @lines(%a: i64, %b: i64, %c: i64) -> i64 {
        \\entry:
        \\  %r1 = add.trap.s.i64 %a, %b, trap 5, loc 0:10:1
        \\  %r2 = add.trap.s.i64 %r1, %c, trap 5, loc 0:11:1
        \\  %r3 = add.trap.s.i64 %r2, %r1, trap 5, loc 0:12:1
        \\  ret %r3
        \\}
    ;
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    const orig = try parseModule(&orig_ctx, located);
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const opt = try parseModule(&opt_ctx, located);

    const func = opt.findFunction("lines").?;
    try std.testing.expect(try overflow.mergeOverflowChecks(temp, func));
    try verifier.verifyModule(alloc, opt);
    try std.testing.expectEqual(@as(usize, 3), func.blocks.items.len);

    var lines: [3]u32 = undefined;
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            if (value.op != .check_bounds) continue;
            lines[count] = value.source_loc.?.line;
            count += 1;
        }
    }
    try std.testing.expectEqualSlices(u32, &.{ 10, 11, 12 }, lines[0..count]);

    const max = std.math.maxInt(i64);
    const args = [_][]const i64{ &.{ 1, 2, 3 }, &.{ max, 1, 0 }, &.{ 0, max, 1 }, &.{ max - 1, 0, 1 } };
    try expectSameOutcome(&orig_ctx, orig, &opt_ctx, opt, "lines", &args);
}

test "merges chains in later blocks after the block list moves" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx,
        \\func @f(%a: i64) -> i64 {
        \\entry:
        \\  %x = add.trap.s.i64 %a, %a, trap 1
        \\  %y = add.trap.s.i64 %x, %a, trap 1
        \\  br next
        \\next:
        \\  %z = add.trap.s.i64 %y, %a, trap 1
        \\  %w = add.trap.s.i64 %z, %a, trap 1
        \\  ret %w
        \\}
        \\
    );

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const func = module.findFunction("f").?;
    const file = try module.addSourceFile("chains.c");
    var line: u32 = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            line += 1;
            value.source_loc = .{ .file = file, .line = line };
        }
    }
    // NOTE: the arena would otherwise grow the list in place and hide a stale slice.
    func.blocks.shrinkAndFree(ctx.alloc, func.blocks.items.len);
    _ = try ctx.alloc.create(u64);

    try std.testing.expect(try overflow.mergeOverflowChecks(arena_state.allocator(), func));
    try verifier.verifyModule(alloc, module);
    try std.testing.expectEqual(@as(usize, 0), countTrapArithmetic(func));
    try std.testing.expectEqual(@as(usize, 4), countChecks(func, 1));

    const result = try evalInt(&ctx, module, "f", &.{1});
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(u128, 5), result.bits);
}
