const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const types = @import("../../../src/ir/types.zig");
const text = @import("../../../src/ir/text/mod.zig");
const binary = @import("../../../src/ir/binary/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const interp = @import("../../../src/interp/mod.zig");
const optimize = @import("../../../src/opt/mod.zig");
const const_fold = @import("../../../src/opt/passes/const_fold.zig");
const cse = @import("../../../src/opt/passes/cse.zig");
const dce = @import("../../../src/opt/passes/dce.zig");
const cfg = @import("../../../src/opt/passes/cfg.zig");

const alloc = std.testing.allocator;

fn parseModule(ctx: *ir.Context, source: []const u8) !*ir.Module {
    return text.parseModule(alloc, ctx, source);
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
    args: []const i64,
) !interp.Result {
    const func = module.findFunction(name) orelse return error.MissingFunction;
    const i64_ty = try ctx.typeInt(64);
    var inputs: [8]interp.Result = undefined;
    if (args.len > inputs.len) return error.TooManyArguments;
    for (args, 0..) |arg, i| {
        inputs[i] = .{
            .ty = i64_ty,
            .bits = @as(u128, @as(u64, @bitCast(arg))),
        };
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

fn totalInstructions(func: *ir.Function) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |v| : (cur = v.next) {
            count += 1;
        }
    }
    return count;
}

const fold_source =
    \\func @int_fold() -> i64 {
    \\entry:
    \\  %a = add.i64 40, 2
    \\  %b = sub.i64 %a, 5
    \\  %c = mul.i64 %b, 3
    \\  %d = and.i64 %c, 255
    \\  %e = or.i64 %d, 64
    \\  %f = xor.i64 %e, 15
    \\  %g = shl.i64 %f, 2
    \\  %h = lshr.i64 %g, 1
    \\  %i = ashr.i64 %h, 1
    \\  %j = udiv.i64 %i, 3
    \\  %k = urem.i64 %j, 7
    \\  ret %k
    \\}
    \\
    \\func @int_div_fold() -> i64 {
    \\entry:
    \\  %a = sdiv.i64 -10, 3
    \\  %b = srem.i64 -10, 3
    \\  %c = add.i64 %a, %b
    \\  ret %c
    \\}
    \\
    \\func @icmp_fold() -> i1 {
    \\entry:
    \\  %a = const.i64 -1
    \\  %b = const.i64 2
    \\  %c = icmp.slt.i64 %a, %b
    \\  ret %c
    \\}
    \\
    \\func @shift_flags_fold() -> i64 {
    \\entry:
    \\  %a = shl.i64 3, 4, nuw
    \\  %b = lshr.i64 %a, 1, exact
    \\  %c = add.i64 %b, 1, nsw, nuw
    \\  ret %c
    \\}
    \\
    \\func @add_wrap() -> i64 {
    \\entry:
    \\  %a = add.i8 127, 1
    \\  %b = sext.i64 %a
    \\  ret %b
    \\}
    \\
    \\func @conv_fold() -> i64 {
    \\entry:
    \\  %a = const.i8 -1
    \\  %b = sext.i64 %a
    \\  %c = trunc.i8 %b
    \\  %d = zext.i64 %c
    \\  ret %d
    \\}
    \\
    \\func @bitcast_fold() -> i64 {
    \\entry:
    \\  %a = const.f64 1.5
    \\  %b = bitcast.i64 %a
    \\  ret %b
    \\}
    \\
    \\func @float_fold() -> f64 {
    \\entry:
    \\  %a = const.f64 1.5
    \\  %b = const.f64 2.5
    \\  %c = fadd.f64 %a, %b
    \\  %d = fmul.f64 %c, %a
    \\  %e = fsub.f64 %d, %b
    \\  %f = fdiv.f64 %e, %a
    \\  %g = fneg.f64 %f
    \\  %h = fabs.f64 %g
    \\  ret %h
    \\}
    \\
    \\func @fcmp_fold() -> i1 {
    \\entry:
    \\  %a = const.f64 1.5
    \\  %b = const.f64 2.5
    \\  %c = fcmp.olt.f64 %a, %b
    \\  ret %c
    \\}
    \\
    \\func @float_int_fold() -> i64 {
    \\entry:
    \\  %a = const.i32 42
    \\  %b = sitofp.f64 %a
    \\  %c = fptrunc.f32 %b
    \\  %d = fpext.f64 %c
    \\  %e = fptosi.i64 %d
    \\  ret %e
    \\}
    \\
    \\func @unsigned_fold() -> i64 {
    \\entry:
    \\  %a = const.i64 200
    \\  %b = uitofp.f64 %a
    \\  %c = fptoui.i64 %b
    \\  ret %c
    \\}
    \\
    \\func @safe_div_fold() -> i8 {
    \\entry:
    \\  %a = udiv.safe.i8 5, 0
    \\  %b = sdiv.safe.i8 -128, -1
    \\  %c = add.i8 %a, %b
    \\  ret %c
    \\}
    \\
    \\func @ovf_fold_flag() -> i1 {
    \\entry:
    \\  %t = add.ovf.s.i8 120, 10
    \\  %f = extract.1 %t
    \\  ret %f
    \\}
    \\
    \\func @ovf_fold_value() -> i8 {
    \\entry:
    \\  %t = add.ovf.s.i8 120, 10
    \\  %v = extract.0 %t
    \\  ret %v
    \\}
    \\
    \\func @freeze_const() -> i64 {
    \\entry:
    \\  %c = const.i64 42
    \\  %f = freeze %c
    \\  ret %f
    \\}
    \\
    \\func @select_true(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %t = const.i1 1
    \\  %a = sub.i64 %x, %y
    \\  %b = add.i64 %x, %y
    \\  %s = select %t, %a, %b
    \\  ret %s
    \\}
    \\
    \\func @select_false(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %t = const.i1 0
    \\  %a = sub.i64 %x, %y
    \\  %b = add.i64 %x, %y
    \\  %s = select %t, %a, %b
    \\  ret %s
    \\}
;

test "constant folding evaluates pure scalar operations" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, fold_source);
    const opt = try parseModule(&opt_ctx, fold_source);
    try optimizeChecked(opt);

    const constant_functions = [_][]const u8{
        "int_fold",
        "int_div_fold",
        "icmp_fold",
        "shift_flags_fold",
        "add_wrap",
        "conv_fold",
        "bitcast_fold",
        "float_fold",
        "fcmp_fold",
        "float_int_fold",
        "unsigned_fold",
        "safe_div_fold",
        "ovf_fold_flag",
        "ovf_fold_value",
        "freeze_const",
    };
    for (constant_functions) |name| {
        const func = opt.findFunction(name) orelse return error.MissingFunction;
        try std.testing.expectEqual(@as(usize, 2), totalInstructions(func));
    }

    const flag_func = opt.findFunction("ovf_fold_flag").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(flag_func, .add_ovf_s));
    try std.testing.expectEqual(@as(usize, 0), countOp(flag_func, .extract));

    const select_true = opt.findFunction("select_true").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(select_true, .select));
    try std.testing.expectEqual(@as(usize, 0), countOp(select_true, .add));
    try std.testing.expectEqual(@as(usize, 1), countOp(select_true, .sub));

    const select_false = opt.findFunction("select_false").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(select_false, .select));
    try std.testing.expectEqual(@as(usize, 0), countOp(select_false, .sub));
    try std.testing.expectEqual(@as(usize, 1), countOp(select_false, .add));

    const no_args = [_][]const i64{&.{}};
    for (constant_functions) |name| {
        try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, name, &no_args);
    }

    const arg_sets = [_][]const i64{
        &.{ 10, 3 },
        &.{ 0, 5 },
        &.{ -4, 7 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "select_true", &arg_sets);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "select_false", &arg_sets);
}

const poison_source =
    \\func @add_nsw() -> i8 {
    \\entry:
    \\  %a = add.i8 127, 1, nsw
    \\  ret %a
    \\}
    \\
    \\func @shl_poison() -> i8 {
    \\entry:
    \\  %a = shl.i8 1, 8
    \\  ret %a
    \\}
    \\
    \\func @exact_poison() -> i8 {
    \\entry:
    \\  %a = sdiv.i8 7, 2, exact
    \\  ret %a
    \\}
    \\
    \\func @div_zero() -> i8 {
    \\entry:
    \\  %a = udiv.i8 5, 0
    \\  ret %a
    \\}
;

test "constant folding preserves poison and undefined cases" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, poison_source);
    const opt = try parseModule(&opt_ctx, poison_source);
    try optimizeChecked(opt);

    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("add_nsw").?, .add));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("shl_poison").?, .shl));
    try std.testing.expectEqual(@as(usize, 0), countOp(opt.findFunction("exact_poison").?, .sdiv));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("div_zero").?, .udiv));

    const no_args = [_][]const i64{&.{}};
    for ([_][]const u8{ "add_nsw", "shl_poison", "exact_poison" }) |name| {
        try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, name, &no_args);
        const orig_result = try evalInt(&orig_ctx, orig, name, &.{});
        defer orig_result.deinit(alloc);
        const opt_result = try evalInt(&opt_ctx, opt, name, &.{});
        defer opt_result.deinit(alloc);
        try std.testing.expect(orig_result.poison);
        try std.testing.expect(opt_result.poison);
    }

    try std.testing.expectError(error.UndefinedBehavior, evalInt(&orig_ctx, orig, "div_zero", &.{}));
    try std.testing.expectError(error.UndefinedBehavior, evalInt(&opt_ctx, opt, "div_zero", &.{}));
}

const cse_source =
    \\func @cse_math(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, %y
    \\  %b = add.i64 %y, %x
    \\  %c = mul.i64 %a, %b
    \\  %d = mul.i64 %b, %a
    \\  %e = sub.i64 %a, %b
    \\  %f = add.i64 %e, %c
    \\  %g = add.i64 %e, %c
    \\  %r = add.i64 %f, %g
    \\  ret %r
    \\}
    \\
    \\func @secret_no_cse(%a: i64, %b: i64) -> i64 {
    \\entry:
    \\  %x = secret add.i64 %a, %b
    \\  %y = add.i64 %a, %b
    \\  %z = add.i64 %x, %y
    \\  ret %z
    \\}
    \\
    \\func @frame_no_cse(%a: i64, %b: i64) -> i64 {
    \\entry:
    \\  %x = add.i64 %a, %b, frame_state(%a)
    \\  %y = add.i64 %a, %b
    \\  %z = add.i64 %x, %y
    \\  ret %z
    \\}
;

test "local cse reuses equivalent pure values" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, cse_source);
    const opt = try parseModule(&opt_ctx, cse_source);
    try optimizeChecked(opt);

    const math = opt.findFunction("cse_math").?;
    try std.testing.expectEqual(@as(usize, 2), countOp(math, .add));
    try std.testing.expectEqual(@as(usize, 1), countOp(math, .mul));
    try std.testing.expectEqual(@as(usize, 0), countOp(math, .sub));

    try std.testing.expectEqual(@as(usize, 3), countOp(opt.findFunction("secret_no_cse").?, .add));
    try std.testing.expectEqual(@as(usize, 3), countOp(opt.findFunction("frame_no_cse").?, .add));

    const arg_sets = [_][]const i64{
        &.{ 3, 4 },
        &.{ -5, 2 },
        &.{ 0, 0 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "cse_math", &arg_sets);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "secret_no_cse", &arg_sets);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "frame_no_cse", &arg_sets);
}

const pinned_source =
    \\extern @ext: i64
    \\func @effectful(%x: i64) -> i64 {
    \\entry:
    \\  %dead1 = add.i64 %x, %x
    \\  %dead2 = mul.i64 %dead1, %x
    \\  %slot = alloca.i64, align 8
    \\  store.i64 %slot, %x, align 8
    \\  store.i64 %slot, %x, align 8
    \\  %a = load.i64 %slot, align 8
    \\  %b = load.i64 %slot, align 8
    \\  %sum = add.i64 %a, %b
    \\  ret %sum
    \\}
    \\
    \\func @sink(%p: ptr, %x: i64) -> i64 {
    \\entry:
    \\  %dead = add.i64 %x, %x
    \\  %c = call.i64 @ext(%x)
    \\  store.i64 %p, %x, align 8
    \\  check.null %p, trap 3
    \\  %v = load.i64 %p, align 8
    \\  ret %v
    \\}
    \\
    \\func @trapper(%x: i64) -> void {
    \\entry:
    \\  %dead = mul.i64 %x, %x
    \\  trap 9
    \\}
;

test "dce removes only dead pure instructions" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, pinned_source);
    const opt = try parseModule(&opt_ctx, pinned_source);
    try optimizeChecked(opt);

    const effectful = opt.findFunction("effectful").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(effectful, .mul));
    try std.testing.expectEqual(@as(usize, 1), countOp(effectful, .add));
    try std.testing.expectEqual(@as(usize, 0), countOp(effectful, .alloca));
    try std.testing.expectEqual(@as(usize, 0), countOp(effectful, .store));
    try std.testing.expectEqual(@as(usize, 0), countOp(effectful, .load));

    const sink = opt.findFunction("sink").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(sink, .add));
    try std.testing.expectEqual(@as(usize, 1), countOp(sink, .call));
    try std.testing.expectEqual(@as(usize, 1), countOp(sink, .store));
    try std.testing.expectEqual(@as(usize, 1), countOp(sink, .check_null));
    try std.testing.expectEqual(@as(usize, 0), countOp(sink, .load));

    const trapper = opt.findFunction("trapper").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(trapper, .mul));
    try std.testing.expectEqual(@as(usize, 1), countOp(trapper, .trap));

    const arg_sets = [_][]const i64{
        &.{5},
        &.{-7},
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "effectful", &arg_sets);
}

const cfg_source =
    \\func @branch_fold() -> i64 {
    \\entry:
    \\  %c = icmp.slt.i64 1, 2
    \\  brif %c, then, else
    \\then:
    \\  %t = add.i64 10, 5
    \\  br exit(%t)
    \\else:
    \\  %e = mul.i64 3, 7
    \\  br exit(%e)
    \\exit(%r: i64):
    \\  ret %r
    \\}
    \\
    \\func @branch_false(%x: i64) -> i64 {
    \\entry:
    \\  %c = icmp.sgt.i64 1, 2
    \\  brif %c, taken(%x), skipped(%x)
    \\taken(%a: i64):
    \\  %p = mul.i64 %a, 3
    \\  ret %p
    \\skipped(%b: i64):
    \\  %q = add.i64 %b, 8
    \\  ret %q
    \\}
    \\
    \\func @inv_loop(%n: i64, %step: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %start = add.i64 %n, %step
    \\  %c = icmp.sgt.i64 %n, %z
    \\  brif %c, loop(%start, %z, %n), done(%start)
    \\loop(%inv: i64, %acc: i64, %i: i64):
    \\  %acc2 = add.i64 %acc, %inv
    \\  %one = const.i64 1
    \\  %i2 = sub.i64 %i, %one
    \\  %more = icmp.sgt.i64 %i2, %z
    \\  brif %more, loop(%inv, %acc2, %i2), done(%acc2)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\
    \\func @dead_block(%x: i64) -> i64 {
    \\entry:
    \\  ret %x
    \\dead:
    \\  %y = add.i64 %x, %x
    \\  ret %y
    \\}
;

test "cfg simplification folds branches removes blocks and trivial params" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, cfg_source);
    const opt = try parseModule(&opt_ctx, cfg_source);
    try optimizeChecked(opt);

    const branch_fold = opt.findFunction("branch_fold").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(branch_fold, .brif));
    try std.testing.expectEqual(@as(usize, 0), countOp(branch_fold, .mul));
    try std.testing.expectEqual(@as(usize, 2), branch_fold.blocks.items.len);
    try std.testing.expect(branch_fold.findBlock("else") == null);

    const branch_false = opt.findFunction("branch_false").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(branch_false, .brif));
    try std.testing.expectEqual(@as(usize, 0), countOp(branch_false, .mul));
    try std.testing.expect(branch_false.findBlock("taken") == null);

    const inv_loop = opt.findFunction("inv_loop").?;
    const loop_block = inv_loop.findBlock("loop") orelse return error.MissingBlock;
    try std.testing.expectEqual(@as(usize, 2), loop_block.params.items.len);
    for (loop_block.params.items, 0..) |param, i| {
        try std.testing.expectEqual(@as(u32, @intCast(i)), param.param_index);
    }
    for (inv_loop.blocks.items) |block| {
        const term = block.last orelse continue;
        switch (term.extra) {
            .br => |edge| try std.testing.expectEqual(edge.block.params.items.len, edge.args.len),
            .brif => |info| {
                try std.testing.expectEqual(info.then_edge.block.params.items.len, info.then_edge.args.len);
                try std.testing.expectEqual(info.else_edge.block.params.items.len, info.else_edge.args.len);
            },
            else => {},
        }
    }

    const dead_block = opt.findFunction("dead_block").?;
    try std.testing.expectEqual(@as(usize, 1), dead_block.blocks.items.len);
    try std.testing.expectEqual(@as(usize, 1), totalInstructions(dead_block));

    const no_args = [_][]const i64{&.{}};
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "branch_fold", &no_args);

    const one_arg = [_][]const i64{
        &.{0},
        &.{7},
        &.{-3},
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "branch_false", &one_arg);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "dead_block", &one_arg);

    const loop_args = [_][]const i64{
        &.{ 0, 5 },
        &.{ 1, 3 },
        &.{ 4, 3 },
        &.{ 7, -2 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "inv_loop", &loop_args);
}

test "cfg batches trivial loop parameters and preserves frame states" {
    const source =
        \\func @loop(%n: i64, %x: i64) -> i64 {
        \\entry:
        \\  br body(%x, %x, %n)
        \\body(%a: i64, %b: i64, %i: i64):
        \\  %sum = add.i64 %a, %b, frame_state(%a, %b)
        \\  %next = sub.i64 %i, 1
        \\  %more = icmp.sgt.i64 %next, 0
        \\  brif %more, body(%a, %b, %next), done(%sum)
        \\done(%result: i64):
        \\  ret %result
        \\}
        \\
    ;
    var original_ctx = try ir.Context.init(alloc);
    defer original_ctx.deinit();
    var simplified_ctx = try ir.Context.init(alloc);
    defer simplified_ctx.deinit();
    const original = try parseModule(&original_ctx, source);
    const simplified = try parseModule(&simplified_ctx, source);
    const func = simplified.findFunction("loop").?;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    try std.testing.expect(try cfg.simplifyCfg(arena.allocator(), func));
    try verifier.verifyModule(alloc, simplified);
    const body = func.findBlock("body").?;
    try std.testing.expectEqual(@as(usize, 1), body.params.items.len);
    var checked_frame = false;
    for (func.values.items) |value| {
        if (value.frame_state.len != 2) continue;
        try std.testing.expect(value.frame_state[0] == func.params.items[1]);
        try std.testing.expect(value.frame_state[1] == func.params.items[1]);
        checked_frame = true;
    }
    try std.testing.expect(checked_frame);
    const inputs = [_][]const i64{ &.{ 1, 7 }, &.{ 4, -3 } };
    try expectSameCalls(&original_ctx, original, &simplified_ctx, simplified, "loop", &inputs);
}

const memory_source =
    \\global @counter: i64 = 7
    \\func @bump(%x: i64) -> i64 {
    \\entry:
    \\  %dead = mul.i64 %x, 123
    \\  %slot = alloca.i64, align 8
    \\  store.i64 %slot, %x, align 8
    \\  %s = load.i64 %slot, align 8
    \\  %p = global.addr @counter
    \\  %old = load.i64 %p, align 8
    \\  %new = add.i64 %old, %s
    \\  store.i64 %p, %new, align 8
    \\  ret %new
    \\}
    \\func @get() -> i64 {
    \\entry:
    \\  %p = global.addr @counter
    \\  %v = load.i64 %p, align 8
    \\  ret %v
    \\}
;

test "optimization preserves memory and global semantics" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, memory_source);
    const opt = try parseModule(&opt_ctx, memory_source);
    try optimizeChecked(opt);

    try std.testing.expectEqual(@as(usize, 0), countOp(opt.findFunction("bump").?, .mul));
    try std.testing.expectEqual(@as(usize, 0), countOp(opt.findFunction("bump").?, .alloca));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("bump").?, .load));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("bump").?, .store));

    const bump_args = [_][]const i64{
        &.{5},
        &.{-2},
        &.{0},
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "bump", &bump_args);

    const no_args = [_][]const i64{&.{}};
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "get", &no_args);
}

test "passes keep module verifiable individually" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, cfg_source);
    const func = module.findFunction("branch_fold") orelse return error.MissingFunction;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    try verifier.verifyModule(alloc, module);
    _ = try const_fold.foldConstants(temp, func);
    try verifier.verifyModule(alloc, module);
    _ = try cse.localCse(temp, func);
    try verifier.verifyModule(alloc, module);
    _ = try dce.deadCodeElimination(temp, func);
    try verifier.verifyModule(alloc, module);
    _ = try cfg.simplifyCfg(temp, func);
    try verifier.verifyModule(alloc, module);
}

test "pipeline reaches a fixed point and opt level zero is unchanged" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, cfg_source);

    const before = try text.printModule(alloc, module);
    defer alloc.free(before);
    try verifier.verifyModule(alloc, module);
    try optimize.optimizeModule(alloc, module, 0);
    const unchanged = try text.printModule(alloc, module);
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings(before, unchanged);

    try optimize.optimizeModule(alloc, module, 1);
    try verifier.verifyModule(alloc, module);
    const once = try text.printModule(alloc, module);
    defer alloc.free(once);
    try optimize.optimizeModule(alloc, module, 3);
    try verifier.verifyModule(alloc, module);
    const twice = try text.printModule(alloc, module);
    defer alloc.free(twice);
    try std.testing.expectEqualStrings(once, twice);
}

test "optimized modules round-trip through text and binary" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, cfg_source);
    try optimizeChecked(module);

    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);
    const reparsed = try parseModule(&ctx, printed);
    try verifier.verifyModule(alloc, reparsed);

    const bytes = try binary.encodeModule(alloc, module);
    defer alloc.free(bytes);
    const decoded = try binary.decodeModule(alloc, &ctx, bytes);
    try verifier.verifyModule(alloc, decoded);
    const decoded_text = try text.printModule(alloc, decoded);
    defer alloc.free(decoded_text);
    try std.testing.expectEqualStrings(printed, decoded_text);
}

test "division by a constant agrees with the division it replaces" {
    const widths = [_]u16{ 8, 16, 32, 64 };
    const divisors = [_]i64{ 1, 2, 3, 4, 7, 10, 12, 24, 64, 100, 127, 641, 65536, 1000000, 2147483647 };
    const inputs = [_]i64{ 0, 1, -1, 2, -2, 5, -5, 99, -99, 127, -128, 1000, -1000, 32767, -32768, 2147483647, -2147483648, 123456789012345, -123456789012345, std.math.maxInt(i64), std.math.minInt(i64) };

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var source: std.ArrayList(u8) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    for (widths) |bits| {
        for (divisors) |divisor| {
            if (bits < 64 and divisor > @as(i64, std.math.maxInt(i64)) >> @intCast(64 - bits)) continue;
            for ([_][]const u8{ "sdiv", "srem", "udiv", "urem", "exact" }) |kind| {
                const exact = std.mem.eql(u8, kind, "exact");
                const name = try std.fmt.allocPrint(arena, "{s}{d}by{d}", .{ kind, bits, divisor });
                try names.append(arena, name);
                const cast = if (bits == 64) "freeze" else try std.fmt.allocPrint(arena, "trunc.i{d}", .{bits});
                const widen = if (bits == 64) "freeze" else "sext.i64";
                try source.print(arena, "func @{s}(%a: i64) -> i64 {{\nentry:\n  %x = {s} %a\n  %d = const.i{d} {d}\n", .{ name, cast, bits, divisor });
                if (exact) {
                    const room = 64 - @clz(@as(u64, @intCast(divisor)));
                    try source.print(arena, "  %k = const.i{d} {d}\n  %s = ashr.i{d} %x, %k\n  %m = mul.i{d} %s, %d\n  %q = sdiv.i{d} %m, %d, exact\n", .{ bits, room, bits, bits, bits });
                } else {
                    try source.print(arena, "  %q = {s}.i{d} %x, %d\n", .{ kind, bits });
                }
                try source.print(arena, "  %r = {s} %q\n  ret %r\n}}\n", .{widen});
            }
        }
    }

    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, source.items);
    const opt = try parseModule(&opt_ctx, source.items);
    try optimizeChecked(opt);

    for (names.items) |name| {
        for (inputs) |input| {
            const before = try evalInt(&orig_ctx, orig, name, &.{input});
            defer before.deinit(alloc);
            const after = try evalInt(&opt_ctx, opt, name, &.{input});
            defer after.deinit(alloc);
            if (before.poison) continue;
            std.testing.expectEqual(before.bits, after.bits) catch |err| {
                std.debug.print("{s} of {d}\n", .{ name, input });
                return err;
            };
        }
    }
    try std.testing.expectEqual(@as(usize, 0), countOp(opt.findFunction("sdiv64by64").?, .sdiv));
    try std.testing.expectEqual(@as(usize, 0), countOp(opt.findFunction("sdiv32by641").?, .sdiv));
    try std.testing.expectEqual(@as(usize, 0), countOp(opt.findFunction("urem32by10").?, .urem));
    try std.testing.expectEqual(@as(usize, 0), countOp(opt.findFunction("exact64by24").?, .sdiv));
}

const unknown_trip_source =
    \\func @total(%p: ptr, %n: i64) -> i64 {
    \\entry:
    \\  %zero = const.i64 0
    \\  br loop(%zero, %zero)
    \\loop(%i: i64, %sum: i64):
    \\  %more = icmp.slt.i64 %i, %n
    \\  brif %more, body, done
    \\body:
    \\  %eight = const.i64 8
    \\  %offset = mul.i64 %i, %eight
    \\  %slot = ptradd %p, %offset
    \\  %value = load.i64 %slot, align 8
    \\  %next_sum = xor.i64 %sum, %value
    \\  %one = const.i64 1
    \\  %next = add.i64 %i, %one
    \\  br loop(%next, %next_sum)
    \\done:
    \\  ret %sum
    \\}
    \\
;

test "optimizing for size does not unroll a loop with an unknown trip count" {
    var loads: [2]usize = undefined;
    for ([_]bool{ false, true }, &loads) |optimize_size, *count| {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const module = try parseModule(&ctx, unknown_trip_source);
        try optimize.optimizeModuleWithOptions(alloc, module, 3, .{ .optimize_size = optimize_size });
        try verifier.verifyModule(alloc, module);
        count.* = countOp(module.findFunction("total").?, .load);
    }
    try std.testing.expect(loads[0] > 1);
    try std.testing.expectEqual(@as(usize, 1), loads[1]);
}
