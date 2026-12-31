const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const optimize = @import("../../../../src/opt/mod.zig");
const inliner = @import("../../../../src/opt/passes/inline.zig");
const binary = @import("../../../../src/ir/binary/mod.zig");
const builder = @import("../../../../src/ir/builder.zig");

const alloc = std.testing.allocator;

fn parseModule(ctx: *ir.Context, source: []const u8) !*ir.Module {
    return text.parseModule(alloc, ctx, source);
}

fn optimizeAt(module: *ir.Module, level: u8) !void {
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
    for (args, 0..) |arg, i| {
        inputs[i] = .{
            .ty = i64_ty,
            .bits = @as(u128, @as(u64, @bitCast(arg))),
        };
    }
    return interp.evalFunction(alloc, func, inputs[0..args.len]);
}

fn expectSameIntCalls(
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

fn countCalls(func: *ir.Function) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |v| : (cur = v.next) {
            if (v.op == .call) count += 1;
        }
    }
    return count;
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

fn appendFormat(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
    const line = try std.fmt.allocPrint(gpa, fmt, args);
    defer gpa.free(line);
    try buf.appendSlice(gpa, line);
}

fn buildLargeSource(gpa: std.mem.Allocator, ops: usize) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);

    try buf.appendSlice(gpa, "func @big(%x: i64) -> i64 {\nentry:\n");
    try buf.appendSlice(gpa, "  %v0 = add.i64 %x, 1\n");
    var i: usize = 1;
    while (i < ops) : (i += 1) {
        try appendFormat(&buf, gpa, "  %v{d} = add.i64 %v{d}, 1\n", .{ i, i - 1 });
    }
    try appendFormat(&buf, gpa, "  ret %v{d}\n", .{ops - 1});
    try buf.appendSlice(gpa, "}\n");
    try buf.appendSlice(gpa, "func @caller(%x: i64) -> i64 {\nentry:\n");
    try buf.appendSlice(gpa, "  %r = call.i64 @big(%x)\n");
    try buf.appendSlice(gpa, "  ret %r\n");
    try buf.appendSlice(gpa, "}\n");
    return try buf.toOwnedSlice(gpa);
}

fn buildGrowthSource(gpa: std.mem.Allocator, calls: usize) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);

    try buf.appendSlice(gpa, "func @small(%x: i64) -> i64 {\nentry:\n");
    try buf.appendSlice(gpa, "  %v0 = add.i64 %x, 1\n");
    for (1..5) |i| {
        try appendFormat(&buf, gpa, "  %v{d} = add.i64 %v{d}, 2\n", .{ i, i - 1 });
    }
    try buf.appendSlice(gpa, "  ret %v4\n");
    try buf.appendSlice(gpa, "}\n");
    try buf.appendSlice(gpa, "func @caller(%x: i64) -> i64 {\nentry:\n");
    for (0..calls) |i| {
        try appendFormat(&buf, gpa, "  %r{d} = call.i64 @small(%x)\n", .{i});
    }
    try appendFormat(&buf, gpa, "  ret %r{d}\n", .{calls - 1});
    try buf.appendSlice(gpa, "}\n");
    return try buf.toOwnedSlice(gpa);
}

fn buildWideSource(gpa: std.mem.Allocator, chain_blocks: usize) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);

    try buf.appendSlice(gpa, "func @wide(%x: i64) -> i64 {\nentry:\n");
    try buf.appendSlice(gpa, "  br b0\n");
    var i: usize = 0;
    while (i < chain_blocks) : (i += 1) {
        try appendFormat(&buf, gpa, "b{d}:\n", .{i});
        if (i + 1 < chain_blocks) {
            try appendFormat(&buf, gpa, "  br b{d}\n", .{i + 1});
        } else {
            try buf.appendSlice(gpa, "  ret %x\n");
        }
    }
    try buf.appendSlice(gpa, "}\n");
    try buf.appendSlice(gpa, "func @caller(%x: i64) -> i64 {\nentry:\n");
    try buf.appendSlice(gpa, "  %r = call.i64 @wide(%x)\n");
    try buf.appendSlice(gpa, "  ret %r\n");
    try buf.appendSlice(gpa, "}\n");
    return try buf.toOwnedSlice(gpa);
}

const simple_source =
    \\func @helper(%x: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 1
    \\  %b = mul.i64 %a, 3
    \\  ret %b
    \\}
    \\func @caller(%x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 @helper(%x)
    \\  %s = add.i64 %r, 5
    \\  ret %s
    \\}
;

test "inliner removes simple helper calls in O1 and O2 but not O0" {
    const arg_sets = [_][]const i64{
        &.{0},
        &.{7},
        &.{-4},
    };
    inline for (.{ 1, 2 }) |level| {
        var orig_ctx = try ir.Context.init(alloc);
        defer orig_ctx.deinit();
        var opt_ctx = try ir.Context.init(alloc);
        defer opt_ctx.deinit();

        const orig = try parseModule(&orig_ctx, simple_source);
        const opt = try parseModule(&opt_ctx, simple_source);
        try optimizeAt(opt, level);

        const caller = opt.findFunction("caller").?;
        try std.testing.expectEqual(@as(usize, 0), countCalls(caller));
        try std.testing.expect(countOp(caller, .add) >= 1);
        try std.testing.expect(countOp(caller, .mul) >= 1);
        try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "caller", &arg_sets);
    }

    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, simple_source);
    const opt = try parseModule(&opt_ctx, simple_source);
    try optimizeAt(opt, 0);
    try std.testing.expectEqual(@as(usize, 1), countCalls(opt.findFunction("caller").?));
    try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "caller", &arg_sets);
}

test "inliner clones multi-level call chains bottom-up" {
    const source =
        \\func @leaf(%x: i64) -> i64 {
        \\entry:
        \\  %a = add.i64 %x, 2
        \\  ret %a
        \\}
        \\func @mid(%x: i64) -> i64 {
        \\entry:
        \\  %a = mul.i64 %x, 3
        \\  %b = call.i64 @leaf(%a)
        \\  ret %b
        \\}
        \\func @top(%x: i64) -> i64 {
        \\entry:
        \\  %a = sub.i64 %x, 1
        \\  %b = call.i64 @mid(%a)
        \\  ret %b
        \\}
    ;
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, source);
    const opt = try parseModule(&opt_ctx, source);
    try optimizeAt(opt, 2);

    const top = opt.findFunction("top").?;
    const mid = opt.findFunction("mid").?;
    const leaf = opt.findFunction("leaf").?;
    try std.testing.expectEqual(@as(usize, 0), countCalls(top));
    try std.testing.expectEqual(@as(usize, 0), countCalls(mid));
    try std.testing.expectEqual(@as(usize, 0), countCalls(leaf));
    try std.testing.expect(countOp(top, .add) >= 1);
    try std.testing.expect(countOp(top, .mul) >= 1);
    try std.testing.expect(countOp(top, .sub) >= 1);

    const arg_sets = [_][]const i64{
        &.{0},
        &.{5},
        &.{-3},
        &.{100},
    };
    try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "top", &arg_sets);
}

test "inliner skips self and mutual recursion" {
    const source =
        \\func @fact(%n: i64) -> i64 {
        \\entry:
        \\  %one = const.i64 1
        \\  %base = icmp.sle.i64 %n, %one
        \\  brif %base, done(%one), step(%n)
        \\step(%x: i64):
        \\  %m = sub.i64 %x, %one
        \\  %r = call.i64 @fact(%m)
        \\  %v = sub.i64 %x, %r
        \\  br done(%v)
        \\done(%r2: i64):
        \\  ret %r2
        \\}
        \\func @even(%n: i64) -> i64 {
        \\entry:
        \\  %z = const.i64 0
        \\  %c = icmp.sle.i64 %n, %z
        \\  brif %c, yes, no
        \\yes:
        \\  %one = const.i64 1
        \\  ret %one
        \\no:
        \\  %one2 = const.i64 1
        \\  %m = sub.i64 %n, %one2
        \\  %r = call.i64 @odd(%m)
        \\  ret %r
        \\}
        \\func @odd(%n: i64) -> i64 {
        \\entry:
        \\  %z = const.i64 0
        \\  %c = icmp.sle.i64 %n, %z
        \\  brif %c, yes, no
        \\yes:
        \\  %z2 = const.i64 0
        \\  ret %z2
        \\no:
        \\  %one = const.i64 1
        \\  %m = sub.i64 %n, %one
        \\  %r = call.i64 @even(%m)
        \\  ret %r
        \\}
        \\func @wrap(%n: i64) -> i64 {
        \\entry:
        \\  %r = call.i64 @fact(%n)
        \\  ret %r
        \\}
    ;
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();

    const orig = try parseModule(&orig_ctx, source);
    const opt = try parseModule(&opt_ctx, source);
    try optimizeAt(opt, 2);

    try std.testing.expect(countCalls(opt.findFunction("fact").?) >= 1);
    try std.testing.expect(countCalls(opt.findFunction("even").?) >= 1);
    try std.testing.expect(countCalls(opt.findFunction("odd").?) >= 1);
    try std.testing.expectEqual(@as(usize, 1), countCalls(opt.findFunction("wrap").?));

    const fact_args = [_][]const i64{ &.{0}, &.{1}, &.{5}, &.{10} };
    const parity_args = [_][]const i64{ &.{0}, &.{1}, &.{7}, &.{10} };
    try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "fact", &fact_args);
    try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "even", &parity_args);
    try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "odd", &parity_args);
    try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "wrap", &fact_args);
}

test "inliner clones branches loops block params allocas and multiple returns" {
    const source =
        \\func @work(%x: i64, %y: i64) -> i64 {
        \\entry:
        \\  %buf = alloca.i64, align 8
        \\  %c = icmp.sgt.i64 %x, %y
        \\  brif %c, high(%x, %y), low(%y)
        \\high(%a: i64, %b: i64):
        \\  store.i64 %buf, %a, align 8
        \\  br loop(%b, %a)
        \\low(%v: i64):
        \\  store.i64 %buf, %v, align 8
        \\  %z = const.i64 0
        \\  br loop(%z, %v)
        \\loop(%i: i64, %acc: i64):
        \\  %pos = icmp.sgt.i64 %i, 0
        \\  brif %pos, body(%i, %acc), done(%acc)
        \\body(%i2: i64, %a2: i64):
        \\  %ld = load.i64 %buf, align 8
        \\  %s = add.i64 %a2, %ld
        \\  %one = const.i64 1
        \\  %i3 = sub.i64 %i2, %one
        \\  br loop(%i3, %s)
        \\done(%r: i64):
        \\  %zero = const.i64 0
        \\  %neg = icmp.slt.i64 %r, %zero
        \\  brif %neg, ret_neg, ret_pos
        \\ret_neg:
        \\  %nr = sub.i64 %zero, %r
        \\  ret %nr
        \\ret_pos:
        \\  ret %r
        \\}
        \\func @caller(%x: i64, %y: i64) -> i64 {
        \\entry:
        \\  %a = call.i64 @work(%x, %y)
        \\  %b = call.i64 @work(%y, %x)
        \\  %c = add.i64 %a, %b
        \\  %three = const.i64 3
        \\  %d = call.i64 @work(%x, %three)
        \\  %e = add.i64 %c, %d
        \\  ret %e
        \\}
    ;
    const arg_sets = [_][]const i64{
        &.{ 3, 1 },
        &.{ 1, 3 },
        &.{ 0, 0 },
        &.{ -2, 5 },
    };

    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, source);
    const opt = try parseModule(&opt_ctx, source);
    try optimizeAt(opt, 2);

    try std.testing.expectEqual(@as(usize, 0), countCalls(opt.findFunction("caller").?));
    try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "caller", &arg_sets);
}

test "inliner handles void callees unused results shared uses and calls in loops" {
    const source =
        \\func @helper(%x: i64) -> i64 {
        \\entry:
        \\  %a = add.i64 %x, 10
        \\  %b = mul.i64 %a, 2
        \\  ret %b
        \\}
        \\func @bump(%p: ptr, %v: i64) -> void {
        \\entry:
        \\  %old = load.i64 %p, align 8
        \\  %sum = add.i64 %old, %v
        \\  store.i64 %p, %sum, align 8
        \\  ret
        \\}
        \\func @unused(%x: i64) -> i64 {
        \\entry:
        \\  %r = call.i64 @helper(%x)
        \\  %s = add.i64 %x, 3
        \\  ret %s
        \\}
        \\func @shared(%x: i64) -> i64 {
        \\entry:
        \\  %r = call.i64 @helper(%x)
        \\  %a = add.i64 %r, 1
        \\  %b = mul.i64 %r, 2
        \\  %c = xor.i64 %a, %b
        \\  ret %c
        \\}
        \\func @mix(%n: i64) -> i64 {
        \\entry:
        \\  %buf = alloca.i64, align 8
        \\  %z = const.i64 0
        \\  %one = const.i64 1
        \\  store.i64 %buf, %z, align 8
        \\  %c = icmp.sgt.i64 %n, %z
        \\  brif %c, loop(%z), exit
        \\loop(%i: i64):
        \\  %v = call.i64 @helper(%i)
        \\  %old = load.i64 %buf, align 8
        \\  %new = add.i64 %old, %v
        \\  store.i64 %buf, %new, align 8
        \\  %i2 = add.i64 %i, %one
        \\  %more = icmp.slt.i64 %i2, %n
        \\  brif %more, loop(%i2), exit
        \\exit:
        \\  %slot = alloca.i64, align 8
        \\  store.i64 %slot, %z, align 8
        \\  call.void @bump(%slot, %one)
        \\  %fv = load.i64 %slot, align 8
        \\  %res = load.i64 %buf, align 8
        \\  %out = add.i64 %res, %fv
        \\  ret %out
        \\}
        \\func @branches(%flag: i64, %x: i64) -> i64 {
        \\entry:
        \\  %z = const.i64 0
        \\  %c = icmp.ne.i64 %flag, %z
        \\  brif %c, yes, no
        \\yes:
        \\  %v1 = call.i64 @helper(%x)
        \\  br done(%v1)
        \\no:
        \\  %v2 = mul.i64 %x, 2
        \\  br done(%v2)
        \\done(%r: i64):
        \\  ret %r
        \\}
    ;
    const arg_sets = [_][]const i64{ &.{0}, &.{5}, &.{-2} };
    const mix_args = [_][]const i64{ &.{0}, &.{1}, &.{4}, &.{7} };
    const branch_args = [_][]const i64{ &.{ 1, 9 }, &.{ 0, 9 }, &.{ -1, -6 } };

    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, source);
    const opt = try parseModule(&opt_ctx, source);
    try optimizeAt(opt, 2);

    try std.testing.expectEqual(@as(usize, 0), countCalls(opt.findFunction("unused").?));
    try std.testing.expectEqual(@as(usize, 0), countCalls(opt.findFunction("shared").?));
    try std.testing.expectEqual(@as(usize, 0), countCalls(opt.findFunction("mix").?));
    try std.testing.expectEqual(@as(usize, 0), countCalls(opt.findFunction("branches").?));
    try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "unused", &arg_sets);
    try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "shared", &arg_sets);
    try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "mix", &mix_args);
    try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "branches", &branch_args);
}

test "inliner tier cost limits and caller growth cap" {
    const large60 = try buildLargeSource(alloc, 60);
    defer alloc.free(large60);

    {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const module = try parseModule(&ctx, large60);
        try verifier.verifyModule(alloc, module);
        try std.testing.expect(!try inliner.inlineModule(alloc, module, 1));
        try verifier.verifyModule(alloc, module);
        try std.testing.expectEqual(@as(usize, 1), countCalls(module.findFunction("caller").?));
    }
    inline for (.{ 2, 3 }) |level| {
        var orig_ctx = try ir.Context.init(alloc);
        defer orig_ctx.deinit();
        var opt_ctx = try ir.Context.init(alloc);
        defer opt_ctx.deinit();
        const orig = try parseModule(&orig_ctx, large60);
        const opt = try parseModule(&opt_ctx, large60);
        try verifier.verifyModule(alloc, opt);
        try std.testing.expect(try inliner.inlineModule(alloc, opt, level));
        try verifier.verifyModule(alloc, opt);
        try std.testing.expectEqual(@as(usize, 0), countCalls(opt.findFunction("caller").?));
        const arg_sets = [_][]const i64{ &.{0}, &.{5}, &.{-7} };
        try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "caller", &arg_sets);
    }

    const large300 = try buildLargeSource(alloc, 300);
    defer alloc.free(large300);
    {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const module = try parseModule(&ctx, large300);
        try verifier.verifyModule(alloc, module);
        try std.testing.expect(!try inliner.inlineModule(alloc, module, 2));
        try std.testing.expect(try inliner.inlineModule(alloc, module, 3));
        try verifier.verifyModule(alloc, module);
        try std.testing.expectEqual(@as(usize, 0), countCalls(module.findFunction("caller").?));
    }

    const growth_source = try buildGrowthSource(alloc, 30);
    defer alloc.free(growth_source);
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, growth_source);
    const opt = try parseModule(&opt_ctx, growth_source);
    try verifier.verifyModule(alloc, opt);
    try std.testing.expect(try inliner.inlineModule(alloc, opt, 1));
    try verifier.verifyModule(alloc, opt);
    const caller = opt.findFunction("caller").?;
    try std.testing.expectEqual(@as(usize, 9), countCalls(caller));
    try std.testing.expectEqual(@as(usize, 43), caller.blocks.items.len);
    const growth_args = [_][]const i64{ &.{5}, &.{-3} };
    try expectSameIntCalls(&orig_ctx, orig, &opt_ctx, opt, "caller", &growth_args);

    const wide_source = try buildWideSource(alloc, 129);
    defer alloc.free(wide_source);
    {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const module = try parseModule(&ctx, wide_source);
        try verifier.verifyModule(alloc, module);
        try std.testing.expect(!try inliner.inlineModule(alloc, module, 3));
        try verifier.verifyModule(alloc, module);
        try std.testing.expectEqual(@as(usize, 1), countCalls(module.findFunction("caller").?));
    }
}

test "inliner skips tail custom callconv secret frame_state indirect and symbol calls" {
    const source =
        \\extern @ext: i64
        \\callconv @weird on x86_64 {
        \\  args: rdi
        \\  returns: rax
        \\}
        \\func @target(%x: i64) -> i64 {
        \\entry:
        \\  %a = add.i64 %x, 1
        \\  ret %a
        \\}
        \\func @tail_site(%x: i64) -> i64 {
        \\entry:
        \\  %r = call.i64 tail @target(%x)
        \\  ret %r
        \\}
        \\func @callee_with_tail(%x: i64) -> i64 {
        \\entry:
        \\  %r = call.i64 tail @target(%x)
        \\  ret %r
        \\}
        \\func @tail_wrapper(%x: i64) -> i64 {
        \\entry:
        \\  %r = call.i64 @callee_with_tail(%x)
        \\  ret %r
        \\}
        \\func callconv @weird @custom_callee(%x: i64) -> i64 {
        \\entry:
        \\  %a = add.i64 %x, 1
        \\  ret %a
        \\}
        \\func @custom_caller(%x: i64) -> i64 {
        \\entry:
        \\  %r = call.i64 callconv @weird @custom_callee(%x)
        \\  ret %r
        \\}
        \\func @pair(%x: i64, %y: i64) -> (i64, i64) {
        \\entry:
        \\  %a = add.i64 %x, %y
        \\  ret %a, %y
        \\}
        \\func @tuple_caller(%x: i64) -> i64 {
        \\entry:
        \\  %q, %r = call @pair(%x, %x)
        \\  %s = add.i64 %q, %r
        \\  ret %s
        \\}
        \\func @secret_callee(%x: i64) -> i64 {
        \\entry:
        \\  %a = secret add.i64 %x, 1
        \\  ret %a
        \\}
        \\func @secret_caller(%x: i64) -> i64 {
        \\entry:
        \\  %r = call.i64 @secret_callee(%x)
        \\  ret %r
        \\}
        \\func @secret_site_caller(%x: i64) -> i64 {
        \\entry:
        \\  secret %r = call.i64 @target(%x)
        \\  ret %r
        \\}
        \\func @frame_callee(%x: i64) -> i64 {
        \\entry:
        \\  %a = add.i64 %x, %x, frame_state(%x)
        \\  ret %a
        \\}
        \\func @frame_caller(%x: i64) -> i64 {
        \\entry:
        \\  %r = call.i64 @frame_callee(%x)
        \\  ret %r
        \\}
        \\func @indirect_caller(%fp: ptr, %x: i64) -> i64 {
        \\entry:
        \\  %r = call.i64 %fp(%x)
        \\  ret %r
        \\}
        \\func @symbol_caller(%x: i64) -> i64 {
        \\entry:
        \\  %r = call.i64 @ext(%x)
        \\  ret %r
        \\}
    ;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, source);
    try optimizeAt(module, 2);

    const skipped_callers = [_][]const u8{
        "tail_site",
        "tail_wrapper",
        "custom_caller",
        "secret_caller",
        "secret_site_caller",
        "frame_caller",
        "indirect_caller",
        "symbol_caller",
    };
    for (skipped_callers) |name| {
        try std.testing.expectEqual(@as(usize, 1), countCalls(module.findFunction(name).?));
    }
    try std.testing.expectEqual(@as(usize, 1), countCalls(module.findFunction("callee_with_tail").?));
}

test "inliner hands each field of a tuple return to its reader" {
    const source =
        \\func @ordered(%x: i64, %y: i64) -> (i64, i64) {
        \\entry:
        \\  %c = icmp.slt.i64 %x, %y
        \\  brif %c, low, high
        \\low:
        \\  ret %x, %y
        \\high:
        \\  ret %y, %x
        \\}
        \\func @caller(%x: i64, %y: i64) -> i64 {
        \\entry:
        \\  %low, %high = call @ordered(%x, %y)
        \\  %back_low, %back_high = call @ordered(%high, %low)
        \\  %a = sub.i64 %back_high, %back_low
        \\  %r = mul.i64 %a, %high
        \\  ret %r
        \\}
    ;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, source);
    try optimizeAt(module, 2);
    try std.testing.expectEqual(@as(usize, 0), countCalls(module.findFunction("caller").?));
    for ([_][2]i64{ .{ 3, 10 }, .{ 10, 3 }, .{ 5, 5 } }) |pair| {
        const result = try evalInt(&ctx, module, "caller", &pair);
        defer result.deinit(alloc);
        const low = @min(pair[0], pair[1]);
        const high = @max(pair[0], pair[1]);
        try std.testing.expectEqual(@as(u128, @intCast((high - low) * high)), result.bits);
    }
}

test "inliner handles callees without return paths" {
    const source =
        \\func @die(%x: i64) -> i64 {
        \\entry:
        \\  %a = add.i64 %x, 1
        \\  trap 7
        \\}
        \\func @gone(%x: i64) -> i64 {
        \\entry:
        \\  unreachable
        \\}
        \\func @caller_die(%x: i64) -> i64 {
        \\entry:
        \\  %r = call.i64 @die(%x)
        \\  %s = add.i64 %r, 1
        \\  ret %s
        \\}
        \\func @caller_gone(%x: i64) -> i64 {
        \\entry:
        \\  %r = call.i64 @gone(%x)
        \\  ret %r
        \\}
    ;
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseModule(&orig_ctx, source);
    const opt = try parseModule(&opt_ctx, source);
    try optimizeAt(opt, 2);

    try std.testing.expectEqual(@as(usize, 0), countCalls(opt.findFunction("caller_die").?));
    try std.testing.expectEqual(@as(usize, 0), countCalls(opt.findFunction("caller_gone").?));
    try std.testing.expectError(error.Trapped, evalInt(&orig_ctx, orig, "caller_die", &.{5}));
    try std.testing.expectError(error.Trapped, evalInt(&opt_ctx, opt, "caller_die", &.{5}));
    try std.testing.expectError(error.Unreachable, evalInt(&orig_ctx, orig, "caller_gone", &.{5}));
    try std.testing.expectError(error.Unreachable, evalInt(&opt_ctx, opt, "caller_gone", &.{5}));
}

test "inliner is idempotent once calls are gone and optimizer converges" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, simple_source);
    try optimizeAt(module, 2);
    try std.testing.expectEqual(@as(usize, 0), countCalls(module.findFunction("caller").?));
    try std.testing.expect(!try inliner.inlineModule(alloc, module, 2));

    const first = try text.printModule(alloc, module);
    defer alloc.free(first);
    try optimizeAt(module, 2);
    const second = try text.printModule(alloc, module);
    defer alloc.free(second);
    try std.testing.expectEqualStrings(first, second);
}

test "inline(always) lifts the limits and inline(never) keeps the call, through text and binary" {
    var source: std.Io.Writer.Allocating = .init(alloc);
    defer source.deinit();
    const w = &source.writer;
    try w.writeAll("module @m {\n");
    inline for (.{ .{ "big", " inline(always)" }, .{ "plain", "" }, .{ "kept", " inline(never)" } }) |entry| {
        try w.print("local func @{s}(%a0: i64) -> i64{s} {{\nentry:\n", .{ entry[0], entry[1] });
        const length: usize = if (std.mem.eql(u8, entry[0], "kept")) 1 else 200;
        for (0..length) |i| try w.print("  %a{d} = add.i64 %a{d}, %a0\n", .{ i + 1, i });
        try w.print("  ret %a{d}\n}}\n", .{length});
    }
    try w.writeAll(
        \\func @main(%x: i64) -> i64 {
        \\entry:
        \\  %a = call.i64 @big(%x)
        \\  %b = call.i64 @big(%a)
        \\  %c = call.i64 @plain(%b)
        \\  %d = call.i64 @plain(%c)
        \\  %e = call.i64 @kept(%d)
        \\  ret %e
        \\}
        \\}
        \\
    );

    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const parsed = try parseModule(&ctx, source.written());
    const bytes = try binary.encodeModule(alloc, parsed);
    defer alloc.free(bytes);
    var other = try ir.Context.init(alloc);
    defer other.deinit();
    const module = try binary.decodeModule(alloc, &other, bytes);
    try std.testing.expectEqual(ir.Inlining.always, module.findFunction("big").?.inlining);
    try std.testing.expectEqual(ir.Inlining.never, module.findFunction("kept").?.inlining);

    _ = try inliner.inlineModule(alloc, module, 2);
    try verifier.verifyModule(alloc, module);
    try std.testing.expectEqual(@as(usize, 3), countCalls(module.findFunction("main").?));
}

test "a callee no bigger than its call is inlined into a caller past the growth limit" {
    var source: std.Io.Writer.Allocating = .init(alloc);
    defer source.deinit();
    const w = &source.writer;
    try w.writeAll(
        \\module @m {
        \\local func @tiny(%a: i64) -> i64 {
        \\entry:
        \\  %r = add.i64 %a, %a
        \\  ret %r
        \\}
        \\func @main(%a0: i64) -> i64 {
        \\entry:
        \\
    );
    for (0..1500) |i| try w.print("  %a{d} = add.i64 %a{d}, %a0\n", .{ i + 1, i });
    try w.writeAll("  %r = call.i64 @tiny(%a1500)\n  ret %r\n}\n}\n");

    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, source.written());
    _ = try inliner.inlineModule(alloc, module, 2);
    try verifier.verifyModule(alloc, module);
    try std.testing.expectEqual(@as(usize, 0), countCalls(module.findFunction("main").?));
}

test "a call by name to a function defined later is inlined" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try ctx.createModule("later");
    const i64_ty = try ctx.typeInt(64);
    const caller = try module.createFunction("caller", .c, &.{i64_ty}, i64_ty);
    var first = try builder.FunctionBuilder.init(caller);
    const called = try first.call(.{ .symbol = "twice" }, &.{caller.params.items[0]}, i64_ty, .c);
    _ = try first.ret(called);
    try first.finish();

    const twice = try module.createFunction("twice", .c, &.{i64_ty}, i64_ty);
    var second = try builder.FunctionBuilder.init(twice);
    _ = try second.ret(twice.params.items[0]);
    try second.finish();

    try verifier.verifyModule(alloc, module);
    try std.testing.expect(try inliner.inlineModule(alloc, module, 2));
    try verifier.verifyModule(alloc, module);
    try std.testing.expectEqual(@as(usize, 0), countCalls(caller));
}

const unreferenced_source =
    \\local func @helper(%x: i64) -> i64 {
    \\entry:
    \\  %r = add.i64 %x, 1
    \\  ret %r
    \\}
    \\local func @kept(%x: i64) -> i64 used {
    \\entry:
    \\  ret %x
    \\}
    \\local func @orphan(%x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 @orphan(%x)
    \\  ret %r
    \\}
    \\func @caller(%x: i64) -> i64 {
    \\entry:
    \\  %v = call.i64 @helper(%x)
    \\  ret %v
    \\}
;

test "a local function that nothing reaches is dropped unless it is marked used" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, unreferenced_source);
    try optimizeAt(module, 2);
    try std.testing.expect(module.findFunction("helper") == null);
    try std.testing.expect(module.findFunction("orphan") == null);
    try std.testing.expect(module.findFunction("kept") != null);
    try std.testing.expect(module.findFunction("caller") != null);
}

test "a function pointer passed into inlined code is called directly and inlined" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx,
        \\module @m {
        \\local func @apply(%f: ptr, %a: i64) -> i64 inline(always) {
        \\entry:
        \\  %eight = const.i64 8
        \\  %slot = alloca.i8 %eight, align 8
        \\  store.ptr %slot, %f, align 8
        \\  %g = load.ptr %slot, align 8
        \\  %r = call.i64 %g(%a)
        \\  ret %r
        \\}
        \\func @main(%x: i64) -> i64 {
        \\entry:
        \\  %f = global.addr @triple
        \\  %r = call.i64 @apply(%f, %x)
        \\  ret %r
        \\}
        \\local func @scale(%a: i64, %b: i64) -> i64 inline(always) {
        \\entry:
        \\  %r = call.i64 @product(%a, %b)
        \\  ret %r
        \\}
        \\local func @triple(%a: i64) -> i64 inline(always) {
        \\entry:
        \\  %three = const.i64 3
        \\  %r = call.i64 @scale(%a, %three)
        \\  ret %r
        \\}
        \\extern @triple: i8
        \\local func @product(%a: i64, %b: i64) -> i64 inline(always) {
        \\entry:
        \\  %r = mul.i64 %a, %b
        \\  ret %r
        \\}
        \\}
    );
    try optimizeAt(module, 2);
    try std.testing.expectEqual(@as(usize, 0), countCalls(module.findFunction("main").?));
    const result = try evalInt(&ctx, module, "main", &.{7});
    try std.testing.expectEqual(21, result.bits);
}

test "a forced callee is inlined although it recurses through an ordinary function" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx,
        \\func @wrapper(%n: i64) -> i64 {
        \\entry:
        \\  %deep = const.i64 1
        \\  %r = call.i64 @generic(%n, %deep)
        \\  ret %r
        \\}
        \\func @generic(%n: i64, %mode: i64) -> i64 inline(always) {
        \\entry:
        \\  %zero = const.i64 0
        \\  %again = icmp.eq.i64 %mode, %zero
        \\  brif %again, recurse, stop
        \\recurse:
        \\  %r = call.i64 @wrapper(%n)
        \\  ret %r
        \\stop:
        \\  ret %n
        \\}
        \\func @top(%n: i64) -> i64 {
        \\entry:
        \\  %deep = const.i64 0
        \\  %r = call.i64 @generic(%n, %deep)
        \\  ret %r
        \\}
        \\
    );

    try std.testing.expect(try inliner.inlineModule(alloc, module, 2));
    for (module.functions.items) |func| {
        for (func.values.items) |v| {
            if (v.block == null or v.op != .call) continue;
            try std.testing.expect(!std.mem.eql(u8, v.extra.call.callee.function.name, "generic"));
        }
    }
}

const padded_source =
    \\func @spilled(%x: i64) -> i64 {
    \\entry:
    \\  %size = const.i64 8
    \\  %slot = alloca.i8 %size, align 8
    \\  store.i64 %slot, %x, align 8
    \\  %d0 = add.i64 %x, %x
    \\  %d1 = add.i64 %x, %x
    \\  %d2 = add.i64 %x, %x
    \\  %d3 = add.i64 %x, %x
    \\  %d4 = add.i64 %x, %x
    \\  %d5 = add.i64 %x, %x
    \\  %d6 = add.i64 %x, %x
    \\  %d7 = add.i64 %x, %x
    \\  %d8 = add.i64 %x, %x
    \\  %d9 = add.i64 %x, %x
    \\  %d10 = add.i64 %x, %x
    \\  %d11 = add.i64 %x, %x
    \\  %d12 = add.i64 %x, %x
    \\  %d13 = add.i64 %x, %x
    \\  %d14 = add.i64 %x, %x
    \\  %d15 = add.i64 %x, %x
    \\  %d16 = add.i64 %x, %x
    \\  %d17 = add.i64 %x, %x
    \\  %d18 = add.i64 %x, %x
    \\  %d19 = add.i64 %x, %x
    \\  %d20 = add.i64 %x, %x
    \\  %d21 = add.i64 %x, %x
    \\  %d22 = add.i64 %x, %x
    \\  %d23 = add.i64 %x, %x
    \\  %d24 = add.i64 %x, %x
    \\  %d25 = add.i64 %x, %x
    \\  %d26 = add.i64 %x, %x
    \\  %d27 = add.i64 %x, %x
    \\  %d28 = add.i64 %x, %x
    \\  %d29 = add.i64 %x, %x
    \\  %d30 = add.i64 %x, %x
    \\  %d31 = add.i64 %x, %x
    \\  %d32 = add.i64 %x, %x
    \\  %d33 = add.i64 %x, %x
    \\  %d34 = add.i64 %x, %x
    \\  %d35 = add.i64 %x, %x
    \\  %d36 = add.i64 %x, %x
    \\  %d37 = add.i64 %x, %x
    \\  %d38 = add.i64 %x, %x
    \\  %d39 = add.i64 %x, %x
    \\  %d40 = add.i64 %x, %x
    \\  %d41 = add.i64 %x, %x
    \\  %d42 = add.i64 %x, %x
    \\  %d43 = add.i64 %x, %x
    \\  %d44 = add.i64 %x, %x
    \\  %d45 = add.i64 %x, %x
    \\  %d46 = add.i64 %x, %x
    \\  %d47 = add.i64 %x, %x
    \\  %d48 = add.i64 %x, %x
    \\  %d49 = add.i64 %x, %x
    \\  %d50 = add.i64 %x, %x
    \\  %d51 = add.i64 %x, %x
    \\  %d52 = add.i64 %x, %x
    \\  %d53 = add.i64 %x, %x
    \\  %d54 = add.i64 %x, %x
    \\  %d55 = add.i64 %x, %x
    \\  %d56 = add.i64 %x, %x
    \\  %d57 = add.i64 %x, %x
    \\  %d58 = add.i64 %x, %x
    \\  %d59 = add.i64 %x, %x
    \\  %d60 = add.i64 %x, %x
    \\  %d61 = add.i64 %x, %x
    \\  %d62 = add.i64 %x, %x
    \\  %d63 = add.i64 %x, %x
    \\  %d64 = add.i64 %x, %x
    \\  %d65 = add.i64 %x, %x
    \\  %d66 = add.i64 %x, %x
    \\  %d67 = add.i64 %x, %x
    \\  %d68 = add.i64 %x, %x
    \\  %d69 = add.i64 %x, %x
    \\  %d70 = add.i64 %x, %x
    \\  %d71 = add.i64 %x, %x
    \\  %d72 = add.i64 %x, %x
    \\  %d73 = add.i64 %x, %x
    \\  %d74 = add.i64 %x, %x
    \\  %d75 = add.i64 %x, %x
    \\  %d76 = add.i64 %x, %x
    \\  %d77 = add.i64 %x, %x
    \\  %d78 = add.i64 %x, %x
    \\  %d79 = add.i64 %x, %x
    \\  %d80 = add.i64 %x, %x
    \\  %d81 = add.i64 %x, %x
    \\  %d82 = add.i64 %x, %x
    \\  %d83 = add.i64 %x, %x
    \\  %d84 = add.i64 %x, %x
    \\  %d85 = add.i64 %x, %x
    \\  %d86 = add.i64 %x, %x
    \\  %d87 = add.i64 %x, %x
    \\  %d88 = add.i64 %x, %x
    \\  %d89 = add.i64 %x, %x
    \\  %d90 = add.i64 %x, %x
    \\  %d91 = add.i64 %x, %x
    \\  %d92 = add.i64 %x, %x
    \\  %d93 = add.i64 %x, %x
    \\  %d94 = add.i64 %x, %x
    \\  %d95 = add.i64 %x, %x
    \\  %d96 = add.i64 %x, %x
    \\  %d97 = add.i64 %x, %x
    \\  %d98 = add.i64 %x, %x
    \\  %d99 = add.i64 %x, %x
    \\  %back = load.i64 %slot, align 8
    \\  ret %back
    \\}
    \\
    \\func @caller(%x: i64) -> i64 {
    \\entry:
    \\  %a = call.i64 @spilled(%x)
    \\  %b = call.i64 @spilled(%a)
    \\  ret %b
    \\}
;

test "a callee is priced after its locals and dead code are gone" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, padded_source);
    try verifier.verifyModule(alloc, module);
    try std.testing.expect(try inliner.inlineModule(alloc, module, 1));
    try verifier.verifyModule(alloc, module);
    try std.testing.expectEqual(@as(usize, 0), countCalls(module.findFunction("caller").?));
}
