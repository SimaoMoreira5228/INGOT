const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const binary = @import("../../../../src/ir/binary/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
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
        if (try memory.optimizeMemory(temp, func)) changed = true;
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

const alias_source =
    \\alias @nodeA
    \\alias @nodeB
    \\alias @leafA: @nodeA
    \\alias @leafB: @nodeB
    \\
    \\global @pg: i64 = 11
    \\global @other: i64 = 5
    \\
    \\func @alias_disjoint(%p: ptr, %q: ptr, %x: i64) -> i64 {
    \\entry:
    \\  store.i64 %p, %x, align 8, class @leafA
    \\  %a = load.i64 %p, align 8, class @leafA
    \\  %ninety = const.i64 99
    \\  store.i64 %q, %ninety, align 8, class @leafB
    \\  %b = load.i64 %p, align 8, class @leafA
    \\  %r = add.i64 %a, %b
    \\  ret %r
    \\}
    \\
    \\func @alias_overlap(%p: ptr, %q: ptr, %x: i64) -> i64 {
    \\entry:
    \\  store.i64 %p, %x, align 8, class @nodeA
    \\  %a = load.i64 %p, align 8, class @nodeA
    \\  %ninety = const.i64 99
    \\  store.i64 %q, %ninety, align 8, class @leafA
    \\  %b = load.i64 %p, align 8, class @nodeA
    \\  %r = add.i64 %a, %b
    \\  ret %r
    \\}
    \\
    \\func @scope_disjoint(%p: ptr, %q: ptr, %x: i64) -> i64 {
    \\entry:
    \\  store.i64 %p, %x, align 8, noalias 7
    \\  %a = load.i64 %p, align 8, noalias 7
    \\  %ninety = const.i64 99
    \\  store.i64 %q, %ninety, align 8, scope 7
    \\  %b = load.i64 %p, align 8, noalias 7
    \\  %r = add.i64 %a, %b
    \\  ret %r
    \\}
    \\
    \\func @scope_overlap(%p: ptr, %q: ptr, %x: i64) -> i64 {
    \\entry:
    \\  store.i64 %p, %x, align 8, scope 7
    \\  %a = load.i64 %p, align 8, scope 7
    \\  %ninety = const.i64 99
    \\  store.i64 %q, %ninety, align 8, scope 7
    \\  %b = load.i64 %p, align 8, scope 7
    \\  %r = add.i64 %a, %b
    \\  ret %r
    \\}
    \\
    \\func @driver_disjoint(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %p = alloca.i64, align 8
    \\  %q = alloca.i64, align 8
    \\  store.i64 %p, %x, align 8
    \\  store.i64 %q, %y, align 8
    \\  %r = call.i64 @alias_disjoint(%p, %q, %x)
    \\  ret %r
    \\}
    \\
    \\func @driver_scope(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %p = alloca.i64, align 8
    \\  %q = alloca.i64, align 8
    \\  store.i64 %p, %x, align 8
    \\  store.i64 %q, %y, align 8
    \\  %r = call.i64 @scope_disjoint(%p, %q, %x)
    \\  ret %r
    \\}
    \\
    \\func @pre_disjoint_store(%c: i1, %q: ptr) -> i64 {
    \\entry:
    \\  %p = global.addr @pg
    \\  brif %c, left, right
    \\left:
    \\  %a = load.i64 %p, align 8, class @leafA
    \\  br join(%a)
    \\right:
    \\  %zero = const.i64 0
    \\  store.i64 %q, %zero, align 8, class @leafB
    \\  %b = load.i64 %p, align 8, class @leafA
    \\  br join(%b)
    \\join(%v: i64):
    \\  ret %v
    \\}
    \\
    \\func @pre_blocked_class(%c: i1, %q: ptr) -> i64 {
    \\entry:
    \\  %p = global.addr @pg
    \\  brif %c, left, right
    \\left:
    \\  %a = load.i64 %p, align 8, class @leafA
    \\  br join(%a)
    \\right:
    \\  %zero = const.i64 0
    \\  store.i64 %q, %zero, align 8, class @leafA
    \\  %b = load.i64 %p, align 8, class @leafA
    \\  br join(%b)
    \\join(%v: i64):
    \\  ret %v
    \\}
    \\
    \\func @driver_pre_disjoint(%c: i1) -> i64 {
    \\entry:
    \\  %q = global.addr @other
    \\  %r = call.i64 @pre_disjoint_store(%c, %q)
    \\  ret %r
    \\}
    \\
    \\func @driver_pre_blocked(%c: i1) -> i64 {
    \\entry:
    \\  %q = global.addr @other
    \\  %r = call.i64 @pre_blocked_class(%c, %q)
    \\  ret %r
    \\}
;

test "alias class tree and scopes drive disjoint memory forwarding" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, alias_source);
    const opt = try parseModule(&opt_ctx, alias_source);
    try std.testing.expect(try runMemoryPass(opt));

    try std.testing.expectEqual(@as(usize, 0), countOp(opt.findFunction("alias_disjoint").?, .load));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("alias_overlap").?, .load));
    try std.testing.expectEqual(@as(usize, 0), countOp(opt.findFunction("scope_disjoint").?, .load));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("scope_overlap").?, .load));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("pre_disjoint_store").?, .load));
    try std.testing.expectEqual(@as(usize, 2), countOp(opt.findFunction("pre_blocked_class").?, .load));

    const pair_args = [_][]const i64{
        &.{ 3, 5 },
        &.{ -2, 7 },
        &.{ 0, 0 },
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "driver_disjoint", &pair_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "driver_scope", &pair_args);
    const flag_args = [_][]const i64{
        &.{0},
        &.{1},
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "driver_pre_disjoint", &flag_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "driver_pre_blocked", &flag_args);
}

test "alias class tree round-trips text and binary formats" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, alias_source);
    try verifier.verifyModule(alloc, module);

    try std.testing.expectEqualStrings("nodeA", module.alias_names.items[1]);
    try std.testing.expectEqualStrings("nodeB", module.alias_names.items[2]);
    try std.testing.expectEqualStrings("leafA", module.alias_names.items[3]);
    const leaf_a = module.aliasClass("leafA") catch unreachable;
    const node_a = module.aliasClass("nodeA") catch unreachable;
    const leaf_b = module.aliasClass("leafB") catch unreachable;
    try std.testing.expectEqual(node_a, module.alias_parents.items[leaf_a]);
    try std.testing.expectEqual(@as(u32, 0), module.alias_parents.items[node_a]);
    const node_b = module.aliasClass("nodeB") catch unreachable;
    try std.testing.expectEqual(node_b, module.alias_parents.items[leaf_b]);

    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "alias @leafA: @nodeA") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "noalias 7") != null);

    var reparse_ctx = try ir.Context.init(alloc);
    defer reparse_ctx.deinit();
    const reparsed = try parseModule(&reparse_ctx, printed);
    try verifier.verifyModule(alloc, reparsed);
    try std.testing.expectEqualStrings("nodeA", reparsed.alias_names.items[1]);
    try std.testing.expectEqual(reparsed.aliasClass("nodeA") catch unreachable, reparsed.alias_parents.items[reparsed.aliasClass("leafA") catch unreachable]);

    const bytes = try binary.encodeModule(alloc, module);
    defer alloc.free(bytes);
    const decoded = try binary.decodeModule(alloc, &ctx, bytes);
    try std.testing.expectEqual(module.alias_names.items.len, decoded.alias_names.items.len);
    try std.testing.expectEqualSlices(u32, module.alias_parents.items, decoded.alias_parents.items);
    try std.testing.expectEqualStrings("leafA", decoded.alias_names.items[decoded.aliasClass("leafA") catch unreachable]);
}

const pre_source =
    \\global @pg: i64 = 11
    \\
    \\func @pre_diamond(%c: i1) -> i64 {
    \\entry:
    \\  %p = global.addr @pg
    \\  brif %c, left, right
    \\left:
    \\  %a = load.i64 %p, align 8
    \\  br join(%a)
    \\right:
    \\  %b = load.i64 %p, align 8
    \\  br join(%b)
    \\join(%v: i64):
    \\  ret %v
    \\}
    \\
    \\func @forward_join(%c: i1) -> i64 {
    \\entry:
    \\  %p = global.addr @pg
    \\  %a = load.i64 %p, align 8
    \\  brif %c, left, right
    \\left:
    \\  br join
    \\right:
    \\  br join
    \\join:
    \\  %b = load.i64 %p, align 8
    \\  %r = add.i64 %a, %b
    \\  ret %r
    \\}
    \\
    \\func @pre_clobber(%c: i1) -> i64 {
    \\entry:
    \\  %p = global.addr @pg
    \\  brif %c, left, right
    \\left:
    \\  %a = load.i64 %p, align 8
    \\  br join(%a)
    \\right:
    \\  %nine = const.i64 9
    \\  store.i64 %p, %nine, align 8
    \\  %b = load.i64 %p, align 8
    \\  br join(%b)
    \\join(%v: i64):
    \\  ret %v
    \\}
    \\
    \\func @pre_unsafe(%p: ptr, %c: i1) -> i64 {
    \\entry:
    \\  brif %c, left, right
    \\left:
    \\  %a = load.i64 %p, align 8
    \\  br join(%a)
    \\right:
    \\  %b = load.i64 %p, align 8
    \\  br join(%b)
    \\join(%v: i64):
    \\  ret %v
    \\}
    \\
    \\func @loop_load(%n: i64) -> i64 {
    \\entry:
    \\  %p = global.addr @pg
    \\  %a = load.i64 %p, align 8
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  br head(%zero, %zero)
    \\head(%i: i64, %acc: i64):
    \\  %more = icmp.slt.i64 %i, %n
    \\  brif %more, body, exit(%acc)
    \\body:
    \\  %b = load.i64 %p, align 8
    \\  %s = add.i64 %acc, %b
    \\  %i2 = add.i64 %i, %one
    \\  br head(%i2, %s)
    \\exit(%r: i64):
    \\  ret %r
    \\}
    \\
;

test "load PRE hoists safe loads and forwards across joins and loops" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, pre_source);
    const opt = try parseModule(&opt_ctx, pre_source);
    try std.testing.expect(try runMemoryPass(opt));

    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("pre_diamond").?, .load));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("forward_join").?, .load));
    const pre_clobber = opt.findFunction("pre_clobber").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(pre_clobber, .load));
    const left_block = pre_clobber.findBlock("left").?;
    var left_loads: usize = 0;
    var left_cur = left_block.first;
    while (left_cur) |value| : (left_cur = value.next) {
        if (value.op == .load) left_loads += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), left_loads);
    try std.testing.expectEqual(@as(usize, 2), countOp(opt.findFunction("pre_unsafe").?, .load));
    try std.testing.expectEqual(@as(usize, 1), countOp(opt.findFunction("loop_load").?, .load));

    const flag_args = [_][]const i64{
        &.{0},
        &.{1},
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "pre_diamond", &flag_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "forward_join", &flag_args);
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "pre_clobber", &flag_args);
    const loop_args = [_][]const i64{
        &.{-2},
        &.{0},
        &.{1},
        &.{5},
    };
    try expectSameCalls(&orig_ctx, orig, &opt_ctx, opt, "loop_load", &loop_args);
}
