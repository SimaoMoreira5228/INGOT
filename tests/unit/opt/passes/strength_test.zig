const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");
const optimize = @import("../../../../src/opt/mod.zig");
const strength = @import("../../../../src/opt/passes/strength.zig");
const loops_mod = @import("../../../../src/analysis/loops.zig");

const alloc = std.testing.allocator;

fn parseModule(ctx: *ir.Context, source: []const u8) !*ir.Module {
    return text.parseModule(alloc, ctx, source);
}

fn optimizeChecked(module: *ir.Module, level: u8) !void {
    try verifier.verifyModule(alloc, module);
    try optimize.optimizeModule(alloc, module, level);
    try verifier.verifyModule(alloc, module);
}

fn evalInt(
    ctx: *ir.Context,
    module: *ir.Module,
    name: []const u8,
    args: []const i64,
) !interp.Result {
    const func = module.findFunction(name) orelse return error.MissingFunction;
    const i64_ty = try ctx.typeInt(64);
    var inputs: [8]interp.Result = undefined;
    if (args.len > inputs.len) return error.TooManyArguments;
    for (args, 0..) |arg, index| {
        inputs[index] = .{ .ty = i64_ty, .bits = @as(u128, @as(u64, @bitCast(arg))) };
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

fn findValue(func: *ir.Function, name: []const u8) ?*ir.Value {
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.name) |value_name| {
                if (std.mem.eql(u8, value_name, name)) return value;
            }
        }
        for (block.params.items) |param| {
            if (param.name) |value_name| {
                if (std.mem.eql(u8, value_name, name)) return param;
            }
        }
    }
    return null;
}

const constant_source =
    \\func @const_ops(%x: i64) -> i64 {
    \\entry:
    \\  %m = mul.i64 %x, 8
    \\  %d = udiv.i64 %m, 4
    \\  %r = urem.i64 %d, 16
    \\  %neg = mul.i64 %x, -3
    \\  %one = mul.i64 %x, 1
    \\  %nz = urem.i64 %m, 1
    \\  %sum0 = add.i64 %r, %neg
    \\  %sum1 = add.i64 %sum0, %one
    \\  %sum2 = add.i64 %sum1, %nz
    \\  ret %sum2
    \\}
    \\func @flag_ops(%x: i64) -> i64 {
    \\entry:
    \\  %a = mul.i64 %x, 8, nuw
    \\  %b = udiv.i64 %x, 4, exact
    \\  %c = urem.i64 %x, 16
    \\  %d = mul.i64 %x, 8, nsw
    \\  %e = secret mul.i64 %x, 4
    \\  %f = mul.i64 %x, 16
    \\  %s1 = add.i64 %a, %b
    \\  %s2 = add.i64 %s1, %c
    \\  %s3 = add.i64 %s2, %d
    \\  %s4 = add.i64 %s3, %e
    \\  %s5 = add.i64 %s4, %f
    \\  ret %s5
    \\}
    \\func @narrow_ops(%x: i8) -> i8 {
    \\entry:
    \\  %m = mul.i8 %x, 32
    \\  %d = udiv.i8 %m, 64
    \\  %r = urem.i8 %d, 128
    \\  %s = add.i8 %r, %x
    \\  ret %s
    \\}
;

test "strength reduces constant operations and respects flags" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, constant_source);
    const opt = try parseModule(&opt_ctx, constant_source);
    try verifier.verifyModule(alloc, opt);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    const changed = try strength.reduceStrength(temp, opt.findFunction("const_ops").?);
    try std.testing.expect(changed);
    try verifier.verifyModule(alloc, opt);

    const const_func = opt.findFunction("const_ops").?;
    try std.testing.expectEqual(ir.Op.shl, findValue(const_func, "m").?.op);
    try std.testing.expectEqual(ir.Op.lshr, findValue(const_func, "d").?.op);
    try std.testing.expectEqual(ir.Op.and_, findValue(const_func, "r").?.op);
    try std.testing.expectEqual(ir.Op.mul, findValue(const_func, "neg").?.op);
    try std.testing.expectEqual(ir.Op.shl, findValue(const_func, "one").?.op);
    try std.testing.expectEqual(ir.Op.and_, findValue(const_func, "nz").?.op);

    const second = try strength.reduceStrength(temp, const_func);
    try std.testing.expect(!second);

    const flag_changed = try strength.reduceStrength(temp, opt.findFunction("flag_ops").?);
    try std.testing.expect(flag_changed);
    try verifier.verifyModule(alloc, opt);

    const flag_func = opt.findFunction("flag_ops").?;
    try std.testing.expectEqual(ir.Op.shl, findValue(flag_func, "a").?.op);
    try std.testing.expect(!findValue(flag_func, "a").?.flags.nuw);
    try std.testing.expectEqual(ir.Op.lshr, findValue(flag_func, "b").?.op);
    try std.testing.expect(findValue(flag_func, "b").?.flags.exact);
    try std.testing.expectEqual(ir.Op.and_, findValue(flag_func, "c").?.op);
    try std.testing.expectEqual(ir.Op.shl, findValue(flag_func, "d").?.op);
    try std.testing.expect(!findValue(flag_func, "d").?.flags.nsw);
    try std.testing.expectEqual(ir.Op.mul, findValue(flag_func, "e").?.op);
    try std.testing.expect(findValue(flag_func, "e").?.secret);
    try std.testing.expectEqual(ir.Op.shl, findValue(flag_func, "f").?.op);
    try std.testing.expectEqual(@as(usize, 1), countOp(flag_func, .mul));

    const narrow_changed = try strength.reduceStrength(temp, opt.findFunction("narrow_ops").?);
    try std.testing.expect(narrow_changed);
    try verifier.verifyModule(alloc, opt);
    const narrow_func = opt.findFunction("narrow_ops").?;
    try std.testing.expectEqual(ir.Op.shl, findValue(narrow_func, "m").?.op);
    try std.testing.expectEqual(ir.Op.lshr, findValue(narrow_func, "d").?.op);
    try std.testing.expectEqual(ir.Op.and_, findValue(narrow_func, "r").?.op);

    const arg_sets = [_][]const i64{
        &.{0},
        &.{1},
        &.{7},
        &.{-1},
        &.{65536},
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "const_ops", &arg_sets);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "flag_ops", &arg_sets);
}

const loop_source =
    \\func @mul_iv(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.sgt.i64 %n, %z
    \\  brif %c, loop(%z, %z), done(%z)
    \\loop(%i: i64, %acc: i64):
    \\  %derived = mul.i64 %i, 3
    \\  %acc2 = add.i64 %acc, %derived
    \\  %one = const.i64 1
    \\  %i2 = add.i64 %i, %one
    \\  %more = icmp.slt.i64 %i2, %n
    \\  brif %more, loop(%i2, %acc2), done(%acc2)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @neg_iv() -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %five = const.i64 5
    \\  br loop(%five, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %m = mul.i64 %i, -5
    \\  %acc2 = add.i64 %acc, %m
    \\  %one = const.i64 1
    \\  %i2 = sub.i64 %i, %one
    \\  %more = icmp.sgt.i64 %i2, %z
    \\  brif %more, loop(%i2, %acc2), done(%acc2)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @nonconst_start(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %start = add.i64 %n, 2
    \\  %c = icmp.sgt.i64 %n, %z
    \\  brif %c, loop(%start, %z), done(%z)
    \\loop(%i: i64, %acc: i64):
    \\  %m = mul.i64 %i, 3
    \\  %acc2 = add.i64 %acc, %m
    \\  %one = const.i64 1
    \\  %i2 = sub.i64 %i, %one
    \\  %more = icmp.sgt.i64 %i2, %z
    \\  brif %more, loop(%i2, %acc2), done(%acc2)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @flagged_iv() -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %five = const.i64 5
    \\  br loop(%five, %z)
    \\loop(%i: i64, %acc: i64):
    \\  %flag = mul.i64 %i, 3, nsw
    \\  %secret_mul = secret mul.i64 %i, 5
    \\  %ok = mul.i64 %i, 7
    \\  %s1 = add.i64 %acc, %flag
    \\  %s2 = add.i64 %s1, %secret_mul
    \\  %acc2 = add.i64 %s2, %ok
    \\  %one = const.i64 1
    \\  %i2 = sub.i64 %i, %one
    \\  %more = icmp.sgt.i64 %i2, %z
    \\  brif %more, loop(%i2, %acc2), done(%acc2)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @multi(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.sgt.i64 %n, %z
    \\  brif %c, loop1(%z, %z), done1(%z)
    \\loop1(%i: i64, %acc: i64):
    \\  %m = mul.i64 %i, 3
    \\  %acc2 = add.i64 %acc, %m
    \\  %one = const.i64 1
    \\  %i2 = add.i64 %i, %one
    \\  %more = icmp.slt.i64 %i2, %n
    \\  brif %more, loop1(%i2, %acc2), done1(%acc2)
    \\done1(%r: i64):
    \\  br loop2(%z, %r)
    \\loop2(%j: i64, %acc3: i64):
    \\  %m2 = mul.i64 %j, 5
    \\  %acc4 = add.i64 %acc3, %m2
    \\  %one2 = const.i64 1
    \\  %j2 = add.i64 %j, %one2
    \\  %more2 = icmp.slt.i64 %j2, %n
    \\  brif %more2, loop2(%j2, %acc4), done2(%acc4)
    \\done2(%r2: i64):
    \\  ret %r2
    \\}
;

test "strength derives loop multipliers from induction variables" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, loop_source);
    const opt = try parseModule(&opt_ctx, loop_source);
    try verifier.verifyModule(alloc, opt);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    try std.testing.expect(try strength.reduceStrength(temp, opt.findFunction("mul_iv").?));
    try std.testing.expect(try strength.reduceStrength(temp, opt.findFunction("neg_iv").?));
    try std.testing.expect(!try strength.reduceStrength(temp, opt.findFunction("nonconst_start").?));
    try std.testing.expect(try strength.reduceStrength(temp, opt.findFunction("flagged_iv").?));
    try std.testing.expect(try strength.reduceStrength(temp, opt.findFunction("multi").?));
    try verifier.verifyModule(alloc, opt);

    const mul_func = opt.findFunction("mul_iv").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(mul_func, .mul));
    try std.testing.expectEqual(@as(usize, 3), mul_func.findBlock("loop").?.params.items.len);
    try std.testing.expect(!try strength.reduceStrength(temp, mul_func));

    const neg_func = opt.findFunction("neg_iv").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(neg_func, .mul));
    try std.testing.expectEqual(@as(usize, 3), neg_func.findBlock("loop").?.params.items.len);

    const nonconst_func = opt.findFunction("nonconst_start").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(nonconst_func, .mul));
    try std.testing.expectEqual(@as(usize, 2), nonconst_func.findBlock("loop").?.params.items.len);

    const flagged_func = opt.findFunction("flagged_iv").?;
    try std.testing.expectEqual(@as(usize, 2), countOp(flagged_func, .mul));
    try std.testing.expectEqual(@as(usize, 3), flagged_func.findBlock("loop").?.params.items.len);

    const multi_func = opt.findFunction("multi").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(multi_func, .mul));
    try std.testing.expectEqual(@as(usize, 3), multi_func.findBlock("loop1").?.params.items.len);
    try std.testing.expectEqual(@as(usize, 3), multi_func.findBlock("loop2").?.params.items.len);

    var loops = try loops_mod.Loops.compute(temp, mul_func);
    defer loops.deinit();
    try std.testing.expectEqual(@as(usize, 1), loops.loops.len);

    const mul_args = [_][]const i64{
        &.{-2},
        &.{0},
        &.{1},
        &.{5},
        &.{13},
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "mul_iv", &mul_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "nonconst_start", &mul_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "neg_iv", &.{&.{}});
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "flagged_iv", &.{&.{}});
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "multi", &mul_args);
}

const extended_source =
    \\module @extended {
    \\func @cannot_wrap(%n: i64) -> i64 {
    \\entry:
    \\  %limit = trunc.i32 %n
    \\  %start = const.i32 0
    \\  %z = const.i64 0
    \\  br loop(%start, %z)
    \\loop(%i: i32, %acc: i64):
    \\  %wide = sext.i64 %i
    \\  %offset = mul.i64 %wide, 3200
    \\  %acc2 = add.i64 %acc, %offset
    \\  %i2 = add.i32 %i, 1, nsw
    \\  %more = icmp.slt.i32 %i2, %limit
    \\  brif %more, loop(%i2, %acc2), done(%acc2)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\func @may_wrap(%n: i64) -> i64 {
    \\entry:
    \\  %limit = trunc.i8 %n
    \\  %start = const.i8 120
    \\  %z = const.i64 0
    \\  br loop(%start, %z)
    \\loop(%i: i8, %acc: i64):
    \\  %wide = sext.i64 %i
    \\  %offset = mul.i64 %wide, 3200
    \\  %acc2 = add.i64 %acc, %offset
    \\  %i2 = add.i8 %i, 1
    \\  %more = icmp.ne.i8 %i2, %limit
    \\  brif %more, loop(%i2, %acc2), done(%acc2)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\}
;

test "strength steps a sign extended induction variable's product only when it cannot wrap" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, extended_source);
    const opt = try parseModule(&opt_ctx, extended_source);
    try verifier.verifyModule(alloc, opt);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    const stepped = opt.findFunction("cannot_wrap").?;
    try std.testing.expect(try strength.reduceStrength(temp, stepped));
    try std.testing.expect(!try strength.reduceStrength(temp, opt.findFunction("may_wrap").?));
    try verifier.verifyModule(alloc, opt);
    try std.testing.expectEqual(@as(usize, 3), stepped.findBlock("loop").?.params.items.len);

    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "cannot_wrap", &.{ &.{0}, &.{1}, &.{7} });
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "may_wrap", &.{ &.{-126}, &.{5} });
}

test "optimizer runs strength reduction and matches jit" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    var jit_ctx = try ir.Context.init(alloc);
    defer jit_ctx.deinit();

    const orig = try parseModule(&orig_ctx, loop_source);
    const opt = try parseModule(&opt_ctx, loop_source);
    const jit_module = try parseModule(&jit_ctx, loop_source);
    try optimizeChecked(opt, 1);

    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(jit_module, .{ .opt_level = 1 });
    try verifier.verifyModule(alloc, jit_module);

    const arg_sets = [_][]const i64{
        &.{-3},
        &.{0},
        &.{1},
        &.{7},
        &.{19},
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "mul_iv", &arg_sets);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "nonconst_start", &arg_sets);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "multi", &arg_sets);

    const mul_addr = jit.lookup("mul_iv") orelse return error.MissingFunction;
    const mul_fn: *const fn (i64) callconv(.c) i64 = @ptrCast(@alignCast(mul_addr));
    for (arg_sets) |args| {
        const interpreted = try evalInt(&orig_ctx, orig, "mul_iv", args);
        defer interpreted.deinit(alloc);
        const expected: i64 = @bitCast(@as(u64, @truncate(interpreted.bits)));
        try std.testing.expectEqual(expected, mul_fn(args[0]));
    }

    const multi_addr = jit.lookup("multi") orelse return error.MissingFunction;
    const multi_fn: *const fn (i64) callconv(.c) i64 = @ptrCast(@alignCast(multi_addr));
    for (arg_sets) |args| {
        const interpreted = try evalInt(&orig_ctx, orig, "multi", args);
        defer interpreted.deinit(alloc);
        const expected: i64 = @bitCast(@as(u64, @truncate(interpreted.bits)));
        try std.testing.expectEqual(expected, multi_fn(args[0]));
    }

    const neg_addr = jit.lookup("neg_iv") orelse return error.MissingFunction;
    const neg_fn: *const fn () callconv(.c) i64 = @ptrCast(@alignCast(neg_addr));
    const neg_expected = try evalInt(&orig_ctx, orig, "neg_iv", &.{});
    defer neg_expected.deinit(alloc);
    try std.testing.expectEqual(
        @as(i64, @bitCast(@as(u64, @truncate(neg_expected.bits)))),
        neg_fn(),
    );
}

fn evalNarrow(ctx: *ir.Context, module: *ir.Module, width: u16, x: u64) !u128 {
    const func = module.findFunction("f") orelse return error.MissingFunction;
    const inputs = [_]interp.Result{
        .{ .ty = try ctx.typeInt(width), .bits = x },
    };
    const result = try interp.evalFunction(alloc, func, &inputs);
    defer result.deinit(alloc);
    try std.testing.expect(!result.poison);
    return result.bits;
}

test "division by a constant narrower than the register needs no wide divide" {
    const divisors = [_]u32{ 3, 5, 6, 7, 10, 11, 14, 25, 127, 641, 65535, 0x7fffffff, 0x80000000, 0x80000001, 0xffffffff };
    const widths = [_]u16{ 8, 16, 32 };

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    for (widths) |width| {
        const mask = @as(u64, std.math.maxInt(u64)) >> @intCast(64 - width);
        for (divisors) |divisor| {
            if (divisor > mask) continue;
            const source = try std.fmt.allocPrint(temp,
                \\func @f(%x: i{[w]d}) -> i{[w]d} {{
                \\entry:
                \\  %q = udiv.i{[w]d} %x, {[d]d}
                \\  %r = urem.i{[w]d} %x, {[d]d}
                \\  %s = xor.i{[w]d} %q, %r
                \\  ret %s
                \\}}
            , .{ .w = width, .d = divisor });

            var orig_ctx = try ir.Context.init(alloc);
            defer orig_ctx.deinit();
            var opt_ctx = try ir.Context.init(alloc);
            defer opt_ctx.deinit();
            const orig = try parseModule(&orig_ctx, source);
            const reduced = try parseModule(&opt_ctx, source);

            const func = reduced.findFunction("f").?;
            _ = try strength.reduceStrength(temp, func);
            try verifier.verifyModule(alloc, reduced);
            try std.testing.expectEqual(@as(usize, 0), countOp(func, .udiv) + countOp(func, .urem));
            try std.testing.expectEqual(@as(usize, 0), countOp(func, .umulh));

            const quotients = mask / divisor;
            for ([_]u64{ 0, 1, divisor / 2, quotients / 2, quotients }) |multiple| {
                for ([_]u64{ 0, 1, mask }) |offset| {
                    const x = (multiple *% divisor +% offset) & mask;
                    const before = try evalNarrow(&orig_ctx, orig, width, x);
                    const after = try evalNarrow(&opt_ctx, reduced, width, x);
                    try std.testing.expectEqual(before, after);
                }
            }
        }
    }
}

test "signed division by a constant narrower than the register needs no divide" {
    const divisors = [_]u32{ 3, 5, 6, 7, 10, 11, 14, 25, 100, 127, 641, 32767, 0x7fffffff };
    const widths = [_]u16{ 8, 16, 32 };

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    for (widths) |width| {
        const mask = @as(u64, std.math.maxInt(u64)) >> @intCast(64 - width);
        const lowest = @as(u64, 1) << @intCast(width - 1);
        for (divisors) |divisor| {
            if (divisor >= lowest) continue;
            const source = try std.fmt.allocPrint(temp,
                \\func @f(%x: i{[w]d}) -> i{[w]d} {{
                \\entry:
                \\  %q = sdiv.i{[w]d} %x, {[d]d}
                \\  %r = srem.i{[w]d} %x, {[d]d}
                \\  %s = xor.i{[w]d} %q, %r
                \\  ret %s
                \\}}
            , .{ .w = width, .d = divisor });

            var orig_ctx = try ir.Context.init(alloc);
            defer orig_ctx.deinit();
            var opt_ctx = try ir.Context.init(alloc);
            defer opt_ctx.deinit();
            const orig = try parseModule(&orig_ctx, source);
            const reduced = try parseModule(&opt_ctx, source);

            const func = reduced.findFunction("f").?;
            _ = try strength.reduceStrength(temp, func);
            try verifier.verifyModule(alloc, reduced);
            try std.testing.expectEqual(@as(usize, 0), countOp(func, .sdiv) + countOp(func, .srem));

            var x: u64 = 0;
            const step: u64 = if (width == 8) 1 else mask / 251;
            while (x <= mask) : (x += step) {
                const before = try evalNarrow(&orig_ctx, orig, width, x);
                const after = try evalNarrow(&opt_ctx, reduced, width, x);
                try std.testing.expectEqual(before, after);
            }
            for ([_]u64{ lowest - 1, lowest, lowest + 1, mask, divisor, mask - divisor + 1 }) |edge| {
                const before = try evalNarrow(&orig_ctx, orig, width, edge);
                const after = try evalNarrow(&opt_ctx, reduced, width, edge);
                try std.testing.expectEqual(before, after);
            }
        }
    }
}
