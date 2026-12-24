const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const optimize = @import("../../../../src/opt/mod.zig");
const select_form = @import("../../../../src/opt/passes/select.zig");
const object = @import("../../../../src/emit/mod.zig");

const alloc = std.testing.allocator;

fn parseModule(ctx: *ir.Context, input: []const u8) !*ir.Module {
    return text.parseModule(alloc, ctx, input);
}

fn optimizeChecked(module: *ir.Module, opt_level: u8) !void {
    try verifier.verifyModule(alloc, module);
    try optimize.optimizeModule(alloc, module, opt_level);
    try verifier.verifyModule(alloc, module);
}

fn evalInt(
    ctx: *ir.Context,
    module: *ir.Module,
    name: []const u8,
    args: []const i64,
) !interp.Result {
    _ = ctx;
    const func = module.findFunction(name) orelse return error.MissingFunction;
    var inputs: [4]interp.Result = undefined;
    if (args.len > inputs.len or args.len != func.params.items.len) return error.ArgumentCountMismatch;
    for (func.params.items, args, 0..) |param, arg, i| {
        if (!param.ty.isInt()) return error.UnsupportedType;
        const raw: u128 = @as(u64, @bitCast(arg));
        const bits = if (param.ty.bits >= 64) raw else raw & ((@as(u128, 1) << @intCast(param.ty.bits)) - 1);
        inputs[i] = .{ .ty = param.ty, .bits = bits };
    }
    return interp.evalFunction(alloc, func, inputs[0..args.len]);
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

fn expectIntSame(orig_ctx: *ir.Context, orig: *ir.Module, opt_ctx: *ir.Context, opt: *ir.Module, name: []const u8, args: []const i64) !void {
    const before = try evalInt(orig_ctx, orig, name, args);
    defer before.deinit(alloc);
    const after = try evalInt(opt_ctx, opt, name, args);
    defer after.deinit(alloc);
    try std.testing.expectEqual(before.poison, after.poison);
    try std.testing.expectEqual(before.bits, after.bits);
}

const diamond_source =
    \\func @simple(%x: i64, %y: i64, %c: i1) -> i64 {
    \\entry:
    \\  brif %c, left, right
    \\left:
    \\  br join(%x)
    \\right:
    \\  br join(%y)
    \\join(%v: i64):
    \\  ret %v
    \\}
    \\
    \\func @arms(%x: i64, %y: i64, %c: i1) -> i64 {
    \\entry:
    \\  brif %c, left(%x), right(%y)
    \\left(%a: i64):
    \\  %three = const.i64 3
    \\  %five = const.i64 5
    \\  %t = add.i64 %a, %three
    \\  %u = mul.i64 %t, %five
    \\  br join(%u)
    \\right(%b: i64):
    \\  %two = const.i64 2
    \\  %s = sub.i64 %b, %two
    \\  br join(%s)
    \\join(%v: i64):
    \\  ret %v
    \\}
    \\
    \\func @pairs(%x: i64, %y: i64, %c: i1) -> i64 {
    \\entry:
    \\  %one = const.i64 1
    \\  brif %c, left(%x), right(%y)
    \\left(%a: i64):
    \\  %a1 = add.i64 %a, %one
    \\  br join(%a1, %a)
    \\right(%b: i64):
    \\  %b1 = sub.i64 %b, %one
    \\  br join(%b1, %b1)
    \\join(%p: i64, %q: i64):
    \\  %r = add.i64 %p, %q
    \\  ret %r
    \\}
    \\
    \\func @loop(%n: i64, %flag: i1) -> i64 {
    \\entry:
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  br head(%zero, %zero)
    \\head(%i: i64, %acc: i64):
    \\  %more = icmp.slt.i64 %i, %n
    \\  brif %more, body, exit(%acc)
    \\body:
    \\  %next = add.i64 %i, %one
    \\  %twice = add.i64 %acc, %acc
    \\  brif %flag, a(%acc), b(%twice)
    \\a(%av: i64):
    \\  %a1 = add.i64 %av, %one
    \\  br join(%a1)
    \\b(%bv: i64):
    \\  br join(%bv)
    \\join(%v: i64):
    \\  br head(%next, %v)
    \\exit(%res: i64):
    \\  ret %res
    \\}
    \\
    \\global @g: i64 = 0
    \\func @side_effect(%c: i1) -> i64 {
    \\entry:
    \\  brif %c, left, right
    \\left:
    \\  %p = global.addr @g
    \\  %one = const.i64 1
    \\  store.i64 %p, %one, align 8
    \\  br join(%one)
    \\right:
    \\  %two = const.i64 2
    \\  br join(%two)
    \\join(%v: i64):
    \\  ret %v
    \\}
    \\
    \\func @float_select(%x: f64, %y: f64, %c: i1) -> f64 {
    \\entry:
    \\  brif %c, left, right
    \\left:
    \\  br join(%x)
    \\right:
    \\  br join(%y)
    \\join(%v: f64):
    \\  ret %v
    \\}
;

test "select formation converts pure diamond arms and preserves semantics" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    const orig = try parseModule(&orig_ctx, diamond_source);

    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const opt = try parseModule(&opt_ctx, diamond_source);
    try optimizeChecked(opt, 2);

    const simple = opt.findFunction("simple").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(simple, .select));
    try std.testing.expectEqual(@as(usize, 0), countOp(simple, .brif));
    try std.testing.expectEqual(@as(usize, 2), simple.blocks.items.len);

    const arms = opt.findFunction("arms").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(arms, .select));
    try std.testing.expectEqual(@as(usize, 0), countOp(arms, .brif));

    const pairs = opt.findFunction("pairs").?;
    try std.testing.expectEqual(@as(usize, 2), countOp(pairs, .select));

    const loop = opt.findFunction("loop").?;
    try std.testing.expect(countOp(loop, .select) >= 1);

    const side = opt.findFunction("side_effect").?;
    try std.testing.expectEqual(@as(usize, 0), countOp(side, .select));
    try std.testing.expect(countOp(side, .brif) >= 1);

    for ([_]i64{ -5, 0, 7 }) |x| {
        for ([_]i64{ -3, 0, 11 }) |y| {
            for ([_]i64{ 0, 1 }) |flag| {
                try expectIntSame(&orig_ctx, orig, &opt_ctx, opt, "simple", &.{ x, y, flag });
                try expectIntSame(&orig_ctx, orig, &opt_ctx, opt, "arms", &.{ x, y, flag });
                try expectIntSame(&orig_ctx, orig, &opt_ctx, opt, "pairs", &.{ x, y, flag });
            }
        }
    }
    for ([_]i64{ -2, 0, 1, 6 }) |n| {
        for ([_]i64{ 0, 1 }) |flag| {
            try expectIntSame(&orig_ctx, orig, &opt_ctx, opt, "loop", &.{ n, flag });
        }
    }
}

test "select formation pass is idempotent and compiles float selects for every target" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, diamond_source);
    try verifier.verifyModule(alloc, module);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var changed = false;
    for (module.functions.items) |func| {
        if (try select_form.formSelects(arena.allocator(), func)) changed = true;
    }
    try std.testing.expect(changed);
    try verifier.verifyModule(alloc, module);
    for (module.functions.items) |func| {
        try std.testing.expect(!try select_form.formSelects(arena.allocator(), func));
    }
    try optimizeChecked(module, 2);
    try std.testing.expectEqual(@as(usize, 1), countOp(module.findFunction("float_select").?, .select));

    for ([_]object.Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        var arch_ctx = try ir.Context.init(alloc);
        defer arch_ctx.deinit();
        const arch_module = try parseModule(&arch_ctx, diamond_source);
        try optimizeChecked(arch_module, 2);
        const bytes = try object.emitObjectBytesForArch(alloc, arch_module, .{ .opt_level = 2 }, arch);
        defer alloc.free(bytes);
        try std.testing.expect(bytes.len > 0);
    }
}
