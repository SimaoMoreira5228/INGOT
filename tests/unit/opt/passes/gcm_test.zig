const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const optimize = @import("../../../../src/opt/mod.zig");
const gcm = @import("../../../../src/opt/passes/gcm.zig");

const alloc = std.testing.allocator;

fn parseModule(ctx: *ir.Context, source: []const u8) !*ir.Module {
    return text.parseModule(alloc, ctx, source);
}

fn runGcm(func: *ir.Function) !bool {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const temp = arena_state.allocator();
    const changed = try gcm.placeFloatingValues(temp, func);
    try verifier.verifyModule(alloc, func.module);
    return changed;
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
        inputs[index] = .{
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

fn findValue(func: *ir.Function, name: []const u8) ?*ir.Value {
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.name) |value_name| {
                if (std.mem.eql(u8, value_name, name)) return value;
            }
        }
    }
    for (func.blocks.items) |block| {
        for (block.params.items) |param| {
            if (param.name) |value_name| {
                if (std.mem.eql(u8, value_name, name)) return param;
            }
        }
    }
    return null;
}

fn instructionPosition(block: *ir.Block, target: *ir.Value) ?usize {
    var index: usize = 0;
    var cur = block.first;
    while (cur) |value| : (cur = value.next) {
        if (value == target) return index;
        index += 1;
    }
    return null;
}

fn countOpInBlock(block: *ir.Block, op: ir.Op) usize {
    var count: usize = 0;
    var cur = block.first;
    while (cur) |value| : (cur = value.next) {
        if (value.op == op) count += 1;
    }
    return count;
}

const branch_source =
    \\func @branch_sink(%c: i1, %x: i64) -> i64 {
    \\entry:
    \\  %only = add.i64 %x, 7
    \\  %shared = mul.i64 %x, 5
    \\  brif %c, left, right
    \\left:
    \\  %a = add.i64 %only, %shared
    \\  ret %a
    \\right:
    \\  %b = sub.i64 %shared, %x
    \\  ret %b
    \\}
    \\
    \\func @const_sink(%c: i1, %x: i64) -> i64 {
    \\entry:
    \\  %k = const.i64 42
    \\  %shared = const.i64 9
    \\  brif %c, left, right
    \\left:
    \\  %a = add.i64 %x, %k
    \\  %b = add.i64 %a, %shared
    \\  ret %b
    \\right:
    \\  %r = sub.i64 %x, %shared
    \\  ret %r
    \\}
    \\
    \\func @chain_sink(%c: i1, %x: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 1
    \\  %b = mul.i64 %a, 2
    \\  %c2 = sub.i64 %b, 3
    \\  brif %c, left, right
    \\left:
    \\  %r = add.i64 %c2, %x
    \\  ret %r
    \\right:
    \\  ret %x
    \\}
    \\
    \\func @pinned_user(%c: i1, %x: i64) -> i64 {
    \\entry:
    \\  %k = add.i64 %x, 1
    \\  %slot = alloca.i64, align 8
    \\  brif %c, left, right
    \\left:
    \\  store.i64 %slot, %k, align 8
    \\  %v = load.i64 %slot, align 8
    \\  ret %v
    \\right:
    \\  ret %x
    \\}
    \\
    \\func @edge_args(%c: i1, %x: i64) -> i64 {
    \\entry:
    \\  %k = add.i64 %x, 11
    \\  brif %c, left(%k), right(%x)
    \\left(%l: i64):
    \\  %m = mul.i64 %l, 2
    \\  ret %m
    \\right(%r: i64):
    \\  %n = sub.i64 %r, 3
    \\  ret %n
    \\}
    \\
;

const loop_source =
    \\func @loop_hoist(%n: i64, %x: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.sgt.i64 %n, %z
    \\  brif %c, loop(%n, %z), exit(%z)
    \\loop(%i: i64, %acc: i64):
    \\  %inv = add.i64 %x, 7
    \\  %inv2 = mul.i64 %inv, 3
    \\  %var = add.i64 %i, %x
    \\  %acc2 = add.i64 %acc, %inv2
    \\  %acc3 = add.i64 %acc2, %var
    \\  %one = const.i64 1
    \\  %i2 = sub.i64 %i, %one
    \\  %more = icmp.sgt.i64 %i2, %z
    \\  brif %more, loop(%i2, %acc3), exit(%acc3)
    \\exit(%r: i64):
    \\  ret %r
    \\}
    \\
;

test "gcm sinks branch-only values and keeps shared values at the lca" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, branch_source);
    const func = module.findFunction("branch_sink").?;
    const entry = func.findBlock("entry").?;
    const left = func.findBlock("left").?;
    const only = findValue(func, "only").?;
    const shared = findValue(func, "shared").?;

    try std.testing.expectEqual(entry, only.block.?);
    try std.testing.expect(try runGcm(func));
    try std.testing.expectEqual(left, only.block.?);
    try std.testing.expectEqual(entry, shared.block.?);
    try std.testing.expect(!try runGcm(func));
}

test "gcm sinks constants near uses and preserves names and source locations" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModuleWithSource(alloc, &ctx, branch_source, "gcm_test.ig");
    const func = module.findFunction("const_sink").?;
    const entry = func.findBlock("entry").?;
    const left = func.findBlock("left").?;
    const k = findValue(func, "k").?;
    const shared = findValue(func, "shared").?;
    const original_loc = k.source_loc;
    const original_name = k.name.?;

    try std.testing.expect(original_loc != null);
    try std.testing.expectEqual(entry, k.block.?);
    try std.testing.expect(try runGcm(func));
    try std.testing.expectEqual(left, k.block.?);
    try std.testing.expectEqual(entry, shared.block.?);
    try std.testing.expectEqual(original_loc, k.source_loc);
    try std.testing.expectEqualStrings(original_name, k.name.?);
    try std.testing.expect(!try runGcm(func));
}

test "gcm orders floating chains and pinned users correctly" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, branch_source);
    const chain_func = module.findFunction("chain_sink").?;
    const chain_left = chain_func.findBlock("left").?;
    const a = findValue(chain_func, "a").?;
    const b = findValue(chain_func, "b").?;
    const c2 = findValue(chain_func, "c2").?;
    const r = findValue(chain_func, "r").?;

    try std.testing.expect(try runGcm(chain_func));
    try std.testing.expectEqual(chain_left, a.block.?);
    try std.testing.expectEqual(chain_left, b.block.?);
    try std.testing.expectEqual(chain_left, c2.block.?);
    try std.testing.expectEqual(chain_left, r.block.?);
    const pos_a = instructionPosition(chain_left, a).?;
    const pos_b = instructionPosition(chain_left, b).?;
    const pos_c = instructionPosition(chain_left, c2).?;
    const pos_r = instructionPosition(chain_left, r).?;
    try std.testing.expect(pos_a < pos_b);
    try std.testing.expect(pos_b < pos_c);
    try std.testing.expect(pos_c < pos_r);
    try std.testing.expect(!try runGcm(chain_func));

    const pinned_func = module.findFunction("pinned_user").?;
    const pinned_entry = pinned_func.findBlock("entry").?;
    const pinned_left = pinned_func.findBlock("left").?;
    const k = findValue(pinned_func, "k").?;
    const slot = findValue(pinned_func, "slot").?;

    try std.testing.expect(try runGcm(pinned_func));
    try std.testing.expectEqual(pinned_left, k.block.?);
    try std.testing.expectEqual(pinned_entry, slot.block.?);
    const store = blk: {
        var cur = pinned_left.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op == .store) break :blk value;
        }
        return error.MissingValue;
    };
    const pos_k = instructionPosition(pinned_left, k).?;
    const pos_store = instructionPosition(pinned_left, store).?;
    try std.testing.expect(pos_k < pos_store);
    try std.testing.expect(!try runGcm(pinned_func));
}

test "gcm keeps edge arguments and block params legal" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, branch_source);
    const func = module.findFunction("edge_args").?;
    const entry = func.findBlock("entry").?;
    const left = func.findBlock("left").?;
    const k = findValue(func, "k").?;
    const m = findValue(func, "m").?;
    const term = entry.last.?;

    try std.testing.expect(!try runGcm(func));
    try std.testing.expectEqual(entry, k.block.?);
    try std.testing.expectEqual(left, m.block.?);
    try std.testing.expectEqual(k, term.extra.brif.then_edge.args[0].?);
}

test "gcm hoists loop-invariant values and keeps loop-varying values" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, loop_source);
    const func = module.findFunction("loop_hoist").?;
    const entry = func.findBlock("entry").?;
    const loop_block = func.findBlock("loop").?;
    const inv = findValue(func, "inv").?;
    const inv2 = findValue(func, "inv2").?;
    const var_value = findValue(func, "var").?;
    const i2_value = findValue(func, "i2").?;

    try std.testing.expect(try runGcm(func));
    try std.testing.expectEqual(entry, inv.block.?);
    try std.testing.expectEqual(entry, inv2.block.?);
    try std.testing.expect(instructionPosition(entry, inv).? < instructionPosition(entry, inv2).?);
    try std.testing.expectEqual(loop_block, var_value.block.?);
    try std.testing.expectEqual(loop_block, i2_value.block.?);
    try std.testing.expect(!try runGcm(func));
}

test "gcm keeps pinned trapping flagged secret and frame-state values fixed" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const source =
        \\func @callee(%v: i64) -> i64 {
        \\entry:
        \\  ret %v
        \\}
        \\
        \\func @pinned_ops(%c: i1, %x: i64, %y: i64) -> i64 {
        \\entry:
        \\  %f = const.f64 1.5
        \\  %d = udiv.i64 %x, %y
        \\  %s = sdiv.i64 %x, %y
        \\  %r = urem.i64 %x, %y
        \\  %sr = srem.i64 %x, %y
        \\  %fi = fptosi.i64 %f
        \\  %fu = fptoui.i64 %f
        \\  %nsw = add.i64 %x, %y, nsw
        \\  %nuw = add.i64 %x, %y, nuw
        \\  %exact = lshr.i64 %x, %y, exact
        \\  %vol = add.i64 %x, %y, volatile
        \\  %frozen = freeze %x
        \\  %sec = secret add.i64 %x, %y
        \\  %fs = add.i64 %x, %y, frame_state(%x)
        \\  %slot = alloca.i64, align 8
        \\  %cv = call @callee(%x)
        \\  check.bounds %x, %y, trap 1
        \\  brif %c, left, right
        \\left:
        \\  %a = add.i64 %d, %s
        \\  %b = add.i64 %a, %r
        \\  %c2 = add.i64 %b, %sr
        \\  %e = add.i64 %c2, %fi
        \\  %g = add.i64 %e, %fu
        \\  %h = add.i64 %g, %nsw
        \\  %i = add.i64 %h, %nuw
        \\  %j = add.i64 %i, %exact
        \\  %k = add.i64 %j, %vol
        \\  %l = add.i64 %k, %frozen
        \\  %m = add.i64 %l, %sec
        \\  %n = add.i64 %m, %fs
        \\  %o = add.i64 %n, %cv
        \\  store.i64 %slot, %o, align 8
        \\  %v = load.i64 %slot, align 8
        \\  ret %v
        \\right:
        \\  ret %x
        \\}
    ;
    const module = try parseModule(&ctx, source);
    const func = module.findFunction("pinned_ops").?;
    const entry = func.findBlock("entry").?;
    const left = func.findBlock("left").?;
    const fixed_names = [_][]const u8{
        "d",
        "s",
        "r",
        "sr",
        "fi",
        "fu",
        "vol",
        "frozen",
        "sec",
        "fs",
        "slot",
        "cv",
    };

    const poisoning_names = [_][]const u8{ "nsw", "nuw", "exact" };

    _ = try runGcm(func);
    try std.testing.expect(!try runGcm(func));
    for (fixed_names) |name| {
        const value = findValue(func, name).?;
        try std.testing.expectEqual(entry, value.block.?);
    }
    // NOTE: a violated flag only makes poison, so these may run where their users do not.
    for (poisoning_names) |name| {
        const value = findValue(func, name).?;
        try std.testing.expectEqual(left, value.block.?);
    }
    const store = blk: {
        var cur = left.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op == .store) break :blk value;
        }
        return error.MissingValue;
    };
    try std.testing.expectEqual(left, store.block.?);
    try std.testing.expectEqual(@as(usize, 1), countOpInBlock(left, .load));
    try std.testing.expectEqual(@as(usize, 0), countOpInBlock(entry, .store));
    try std.testing.expectEqual(@as(usize, 1), countOpInBlock(entry, .call));
    try std.testing.expectEqual(@as(usize, 1), countOpInBlock(entry, .check_bounds));
}

test "gcm places pure vector operations without breaking verification" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const source =
        \\func @vector_branch(%c: i1, %a: v4xi32, %b: v4xi32) -> v4xi32 {
        \\entry:
        \\  %sum = add.v4xi32 %a, %b
        \\  brif %c, left, right
        \\left:
        \\  %x = mul.v4xi32 %sum, %a
        \\  ret %x
        \\right:
        \\  ret %a
        \\}
    ;
    const module = try parseModule(&ctx, source);
    const func = module.findFunction("vector_branch").?;
    const left = func.findBlock("left").?;
    const sum = findValue(func, "sum").?;

    try std.testing.expect(try runGcm(func));
    try std.testing.expectEqual(left, sum.block.?);
    try std.testing.expect(!try runGcm(func));
}

test "gcm handles unreachable blocks no-use values and block-null values safely" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const source =
        \\func @unreachable_blocks(%x: i64) -> i64 {
        \\entry:
        \\  %a = add.i64 %x, 1
        \\  %dead = mul.i64 %x, 9
        \\  ret %a
        \\dead:
        \\  %b = mul.i64 %x, 2
        \\  %c = add.i64 %b, %a
        \\  ret %c
        \\}
    ;
    const module = try parseModule(&ctx, source);
    const func = module.findFunction("unreachable_blocks").?;
    const entry = func.findBlock("entry").?;
    const dead_block = func.findBlock("dead").?;
    const a = findValue(func, "a").?;
    const dead = findValue(func, "dead").?;
    const b = findValue(func, "b").?;

    const i64_ty = try ctx.typeInt(64);
    const detached = try func.newValue(.add, i64_ty, &.{a}, .{}, .none);
    try std.testing.expect(detached.block == null);

    _ = try runGcm(func);
    try std.testing.expect(!try runGcm(func));
    try std.testing.expectEqual(entry, a.block.?);
    try std.testing.expectEqual(entry, dead.block.?);
    try std.testing.expectEqual(dead_block, b.block.?);
    try std.testing.expect(detached.block == null);

    try optimizeChecked(module, 1);
    try std.testing.expect(func.findBlock("dead") == null);
    try std.testing.expect(findValue(func, "dead") == null);
}

test "gcm sinks edge-argument uses into the predecessor block" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const source =
        \\func @edge_sink(%c: i1, %x: i64) -> i64 {
        \\entry:
        \\  %k = add.i64 %x, 5
        \\  brif %c, left, right
        \\left:
        \\  br target(%k)
        \\right:
        \\  br target(%x)
        \\target(%v: i64):
        \\  %r = add.i64 %v, 1
        \\  ret %r
        \\}
    ;
    const module = try parseModule(&ctx, source);
    const func = module.findFunction("edge_sink").?;
    const left = func.findBlock("left").?;
    const k = findValue(func, "k").?;

    try std.testing.expect(try runGcm(func));
    try std.testing.expectEqual(left, k.block.?);
    try std.testing.expect(k.operands[0].block == null);
    const term = left.last.?;
    try std.testing.expectEqual(k, term.extra.br.args[0].?);
    try std.testing.expect(instructionPosition(left, k).? < instructionPosition(left, term).?);
    try std.testing.expect(!try runGcm(func));
}

test "gcm optimizer integration places values at o1 and leaves o0 unchanged" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const source =
        \\func @sink(%c: i1, %x: i64, %y: i64) -> i64 {
        \\entry:
        \\  %only = sub.i64 %x, %y
        \\  %shared = sub.i64 %y, %x
        \\  brif %c, left, right
        \\left:
        \\  %a = add.i64 %only, %shared
        \\  ret %a
        \\right:
        \\  %b = sub.i64 %shared, %x
        \\  ret %b
        \\}
    ;
    const module = try parseModule(&ctx, source);
    const before = try text.printModule(alloc, module);
    defer alloc.free(before);

    try optimizeChecked(module, 0);
    const after_o0 = try text.printModule(alloc, module);
    defer alloc.free(after_o0);
    try std.testing.expectEqualStrings(before, after_o0);

    try optimizeChecked(module, 1);
    const func = module.findFunction("sink").?;
    const entry = func.findBlock("entry").?;
    const left = func.findBlock("left").?;
    const only = findValue(func, "only").?;
    const shared = findValue(func, "shared").?;
    try std.testing.expectEqual(left, only.block.?);
    try std.testing.expectEqual(entry, shared.block.?);
}

const differential_source =
    \\global @vec_arr: v8xi32 = {
    \\  1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0, 4, 0, 0, 0,
    \\  5, 0, 0, 0, 6, 0, 0, 0, 7, 0, 0, 0, 8, 0, 0, 0
    \\}
    \\
    \\func @helper(%a: i64, %b: i64) -> i64 {
    \\entry:
    \\  %t = add.i64 %a, %b
    \\  %u = mul.i64 %t, 3
    \\  ret %u
    \\}
    \\
    \\func @branches(%x: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.sgt.i64 %x, %z
    \\  %only = add.i64 %x, 7
    \\  %shared = mul.i64 %x, 5
    \\  brif %c, left, right
    \\left:
    \\  %a = add.i64 %only, %shared
    \\  ret %a
    \\right:
    \\  %b = sub.i64 %shared, %x
    \\  ret %b
    \\}
    \\
    \\func @loop_sum(%n: i64, %x: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.sgt.i64 %n, %z
    \\  brif %c, loop(%n, %z), exit(%z)
    \\loop(%i: i64, %acc: i64):
    \\  %inv = add.i64 %x, 7
    \\  %inv2 = mul.i64 %inv, 3
    \\  %var = sub.i64 %i, %x
    \\  %acc2 = add.i64 %acc, %inv2
    \\  %acc3 = add.i64 %acc2, %var
    \\  %one = const.i64 1
    \\  %i2 = sub.i64 %i, %one
    \\  %more = icmp.sgt.i64 %i2, %z
    \\  brif %more, loop(%i2, %acc3), exit(%acc3)
    \\exit(%r: i64):
    \\  ret %r
    \\}
    \\
    \\func @memory(%x: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i64, align 8
    \\  %k = add.i64 %x, 9
    \\  store.i64 %slot, %k, align 8
    \\  %v = load.i64 %slot, align 8
    \\  %r = mul.i64 %v, 2
    \\  ret %r
    \\}
    \\
    \\func @caller(%x: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %cond = icmp.sgt.i64 %x, %z
    \\  %a = add.i64 %x, 4
    \\  %b = mul.i64 %a, 2
    \\  brif %cond, left, right
    \\left:
    \\  %l = call @helper(%b, %x)
    \\  %l2 = add.i64 %l, 1
    \\  ret %l2
    \\right:
    \\  %r = call @helper(%x, %b)
    \\  ret %r
    \\}
    \\
    \\func @vec_sum(%n: i64) -> i32 {
    \\entry:
    \\  %base = global.addr @vec_arr
    \\  %zero = const.i64 0
    \\  %lane0 = const.i32 0
    \\  %acc0 = splat.v4xi32 %lane0
    \\  br loop(%zero, %acc0)
    \\loop(%i: i64, %acc: v4xi32):
    \\  %more = icmp.slt.i64 %i, %n
    \\  brif %more, body, exit(%acc)
    \\body:
    \\  %off = shl.i64 %i, 2
    \\  %p = ptradd %base, %off
    \\  %v = load.v4xi32 %p, align 4
    \\  %acc1 = add.v4xi32 %acc, %v
    \\  %four = const.i64 4
    \\  %next = add.i64 %i, %four
    \\  br loop(%next, %acc1)
    \\exit(%r: v4xi32):
    \\  %l0 = extract.0 %r
    \\  %l1 = extract.1 %r
    \\  %l2 = extract.2 %r
    \\  %l3 = extract.3 %r
    \\  %s0 = add.i32 %l0, %l1
    \\  %s1 = add.i32 %l2, %l3
    \\  %total = add.i32 %s0, %s1
    \\  ret %total
    \\}
    \\
;

test "gcm differential interpreter matches at o1 and o2" {
    for ([_]u8{ 1, 2 }) |level| {
        var orig_ctx = try ir.Context.init(alloc);
        defer orig_ctx.deinit();
        var opt_ctx = try ir.Context.init(alloc);
        defer opt_ctx.deinit();

        const orig = try parseModule(&orig_ctx, differential_source);
        const opt = try parseModule(&opt_ctx, differential_source);
        try optimizeChecked(opt, level);

        const branch_args = [_][]const i64{
            &.{-5},
            &.{0},
            &.{3},
            &.{12},
        };
        try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "branches", &branch_args);

        const loop_args = [_][]const i64{
            &.{ 0, 3 },
            &.{ 1, -2 },
            &.{ 5, 4 },
            &.{ 3, 0 },
        };
        try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "loop_sum", &loop_args);

        const memory_args = [_][]const i64{
            &.{-7},
            &.{0},
            &.{10},
        };
        try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "memory", &memory_args);

        const call_args = [_][]const i64{
            &.{-3},
            &.{0},
            &.{5},
        };
        try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "caller", &call_args);

        const vec_args = [_][]const i64{
            &.{0},
            &.{8},
        };
        try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "vec_sum", &vec_args);
    }
}

test "gcm optimizer converges and gcm is idempotent after optimization" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, differential_source);
    try optimizeChecked(module, 1);
    const once = try text.printModule(alloc, module);
    defer alloc.free(once);

    try optimizeChecked(module, 1);
    const twice = try text.printModule(alloc, module);
    defer alloc.free(twice);
    try std.testing.expectEqualStrings(once, twice);

    for (module.functions.items) |func| {
        try std.testing.expect(!try runGcm(func));
    }
}

const const_loop_source =
    \\func @const_loop(%n: i64) -> i64 {
    \\entry:
    \\  %zero = const.i64 0
    \\  br loop(%n, %zero)
    \\loop(%i: i64, %acc: i64):
    \\  %magic = const.i64 123456789012345
    \\  %term = mul.i64 %i, %magic
    \\  %next = add.i64 %acc, %term
    \\  %one = const.i64 1
    \\  %i2 = sub.i64 %i, %one
    \\  %more = icmp.sgt.i64 %i2, %zero
    \\  brif %more, loop(%i2, %next), exit(%next)
    \\exit(%result: i64):
    \\  ret %result
    \\}
    \\
;

test "gcm hoists loop constants into the preheader and stays idempotent" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, const_loop_source);
    const func = module.findFunction("const_loop").?;
    const entry = func.findBlock("entry").?;
    const loop_block = func.findBlock("loop").?;
    const magic = findValue(func, "magic").?;
    const one = findValue(func, "one").?;

    try std.testing.expectEqual(loop_block, magic.block.?);
    try std.testing.expectEqual(loop_block, one.block.?);
    try std.testing.expect(try runGcm(func));
    try std.testing.expectEqual(entry, magic.block.?);
    try std.testing.expectEqual(entry, one.block.?);
    try std.testing.expect(!try runGcm(func));
}
