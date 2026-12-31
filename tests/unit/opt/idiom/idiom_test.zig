const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");
const optimize = @import("../../../../src/opt/mod.zig");
const idiom = @import("../../../../src/opt/idiom/mod.zig");

const alloc = std.testing.allocator;

fn parseValid(ctx: *ir.Context, source: []const u8) !*ir.Module {
    const module = try text.parseModule(alloc, ctx, source);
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

fn expectSameResult(before: interp.Result, after: interp.Result) !void {
    try std.testing.expectEqual(before.poison, after.poison);
    try std.testing.expectEqual(before.bits, after.bits);
}

const fill_source =
    \\func @fill(%n: i64, %v: i64) -> i32 {
    \\entry:
    \\  %buf = alloca.i8 16, align 16
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%zero)
    \\loop(%i: i64):
    \\  %cond = icmp.ult.i64 %i, %n
    \\  brif %cond, body, exit
    \\body:
    \\  %vb = trunc.i8 %v
    \\  %addr = ptradd %buf, %i
    \\  store.i8 %addr, %vb, align 1
    \\  br latch
    \\latch:
    \\  %next = add.i64 %i, %one
    \\  br loop(%next)
    \\exit:
    \\  %res = load.i32 %buf, align 4
    \\  ret %res
    \\}
;

test "memory idiom rejects loops whose values escape" {
    const source =
        \\func @fill_and_return_index(%n: i64, %v: i64) -> i64 {
        \\entry:
        \\  %buf = alloca.i8 16, align 16
        \\  %zero = const.i64 0
        \\  %one = const.i64 1
        \\  br loop(%zero)
        \\loop(%i: i64):
        \\  %cond = icmp.ult.i64 %i, %n
        \\  brif %cond, body, exit
        \\body:
        \\  %vb = trunc.i8 %v
        \\  %addr = ptradd %buf, %i
        \\  store.i8 %addr, %vb, align 1
        \\  br latch
        \\latch:
        \\  %next = add.i64 %i, %one
        \\  br loop(%next)
        \\exit:
        \\  ret %i
        \\}
        \\
    ;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseValid(&ctx, source);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const func = module.findFunction("fill_and_return_index").?;
    try std.testing.expect(!try idiom.recognizeIdioms(arena.allocator(), func));
    try verifier.verifyModule(alloc, module);
    const result = try evalInt(&ctx, module, "fill_and_return_index", &.{ 8, 65 });
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(u128, 8), result.bits);
}

test "recognizes memset loop with direct call and preserves results" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseValid(&orig_ctx, fill_source);
    const opt = try parseValid(&opt_ctx, fill_source);
    try optimizeChecked(opt, 2);

    const printed = try text.printModule(alloc, opt);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "@memset") != null);

    const cases = [_][2]i64{ .{ 8, 65 }, .{ 0, 7 }, .{ 16, 90 } };
    for (cases) |case| {
        const before = try evalInt(&orig_ctx, orig, "fill", &case);
        defer before.deinit(alloc);
        const after = try evalInt(&opt_ctx, opt, "fill", &case);
        defer after.deinit(alloc);
        try expectSameResult(before, after);
    }

    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(opt, .{ .opt_level = 2 });
    const addr = jit.lookup("fill") orelse return error.MissingFunction;
    const compiled: *const fn (i64, i64) callconv(.c) i32 = @ptrCast(@alignCast(addr));
    try std.testing.expectEqual(@as(i32, 0x42424242), compiled(8, 66));
}

test "recognizes local memcpy loop with known disjoint roots" {
    const source =
        \\func @copy_local(%n: i64) -> i64 {
        \\entry:
        \\  %src = alloca.i64 1, align 8
        \\  %dst = alloca.i64 1, align 8
        \\  %init = const.i64 81985529216486895
        \\  store.i64 %src, %init, align 8
        \\  %zero = const.i64 0
        \\  %one = const.i64 1
        \\  br loop(%zero)
        \\loop(%i: i64):
        \\  %cond = icmp.ult.i64 %i, %n
        \\  brif %cond, body, exit
        \\body:
        \\  %p = ptradd %src, %i
        \\  %v = load.i8 %p, align 1
        \\  %q = ptradd %dst, %i
        \\  store.i8 %q, %v, align 1
        \\  br latch
        \\latch:
        \\  %next = add.i64 %i, %one
        \\  br loop(%next)
        \\exit:
        \\  %res = load.i64 %dst, align 8
        \\  ret %res
        \\}
    ;
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseValid(&orig_ctx, source);
    const opt = try parseValid(&opt_ctx, source);
    try optimizeChecked(opt, 2);

    const printed = try text.printModule(alloc, opt);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "@memcpy") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "icmp.ule.ptr") == null);

    const cases = [_][1]i64{ .{8}, .{0}, .{4} };
    for (cases) |case| {
        const before = try evalInt(&orig_ctx, orig, "copy_local", &case);
        defer before.deinit(alloc);
        const after = try evalInt(&opt_ctx, opt, "copy_local", &case);
        defer after.deinit(alloc);
        try expectSameResult(before, after);
    }
}

const copy_params_source =
    \\func @copy_params(%dst: ptr, %src: ptr, %n: i64) -> void {
    \\entry:
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%zero)
    \\loop(%i: i64):
    \\  %cond = icmp.ult.i64 %i, %n
    \\  brif %cond, body, exit
    \\body:
    \\  %p = ptradd %src, %i
    \\  %v = load.i8 %p, align 1
    \\  %q = ptradd %dst, %i
    \\  store.i8 %q, %v, align 1
    \\  br latch
    \\latch:
    \\  %next = add.i64 %i, %one
    \\  br loop(%next)
    \\exit:
    \\  ret
    \\}
;

test "guarded memcpy preserves overlapping forward-copy semantics" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseValid(&ctx, copy_params_source);
    try optimizeChecked(module, 2);

    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "@memcpy") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "icmp.ule.ptr") != null);

    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = 2 });
    const addr = jit.lookup("copy_params") orelse return error.MissingFunction;
    const compiled: *const fn ([*]u8, [*]const u8, i64) callconv(.c) void = @ptrCast(@alignCast(addr));

    var disjoint_dst: [16]u8 = undefined;
    @memset(&disjoint_dst, 0);
    var src: [16]u8 = undefined;
    @memset(&src, 1);
    compiled(&disjoint_dst, &src, 16);
    for (disjoint_dst) |byte| {
        try std.testing.expectEqual(@as(u8, 1), byte);
    }

    var forward = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };
    var expected = forward;
    var k: usize = 0;
    while (k < 8) : (k += 1) {
        expected[2 + k] = expected[k];
    }
    compiled(forward[2..].ptr, &forward, 8);
    try std.testing.expectEqualSlices(u8, &expected, &forward);

    var untouched: [8]u8 = undefined;
    @memset(&untouched, 9);
    compiled(&untouched, &src, 0);
    for (untouched) |byte| {
        try std.testing.expectEqual(@as(u8, 9), byte);
    }
}

test "idiom recognition skips non-idioms at O1 and secret or volatile loops" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const opt = try parseValid(&ctx, fill_source);
    try optimizeChecked(opt, 1);
    const o1_text = try text.printModule(alloc, opt);
    defer alloc.free(o1_text);
    try std.testing.expect(std.mem.indexOf(u8, o1_text, "@memset") == null);

    const read_only =
        \\func @sum_loop(%n: i64) -> i64 {
        \\entry:
        \\  %buf = alloca.i64 8, align 8
        \\  %zero = const.i64 0
        \\  %one = const.i64 1
        \\  br loop(%zero, %zero)
        \\loop(%i: i64, %acc: i64):
        \\  %cond = icmp.ult.i64 %i, %n
        \\  brif %cond, body, exit(%acc)
        \\body:
        \\  %p = ptradd %buf, %i
        \\  %v = load.i8 %p, align 1
        \\  %acc2 = add.i64 %acc, %i
        \\  br latch
        \\latch:
        \\  %next = add.i64 %i, %one
        \\  br loop(%next, %acc2)
        \\exit(%r: i64):
        \\  ret %r
        \\}
    ;
    var ctx2 = try ir.Context.init(alloc);
    defer ctx2.deinit();
    const module = try parseValid(&ctx2, read_only);
    try optimizeChecked(module, 2);
    const out = try text.printModule(alloc, module);
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "@memset") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "@memcpy") == null);

    const volatile_source =
        \\func @fill_volatile(%n: i64, %v: i8) -> void {
        \\entry:
        \\  %buf = alloca.i8 16, align 16
        \\  %zero = const.i64 0
        \\  %one = const.i64 1
        \\  br loop(%zero)
        \\loop(%i: i64):
        \\  %cond = icmp.ult.i64 %i, %n
        \\  brif %cond, body, exit
        \\body:
        \\  %addr = ptradd %buf, %i
        \\  store.i8 %addr, %v, align 1, volatile
        \\  br latch
        \\latch:
        \\  %next = add.i64 %i, %one
        \\  br loop(%next)
        \\exit:
        \\  ret
        \\}
    ;
    var ctx3 = try ir.Context.init(alloc);
    defer ctx3.deinit();
    const module3 = try parseValid(&ctx3, volatile_source);
    try optimizeChecked(module3, 2);
    const out3 = try text.printModule(alloc, module3);
    defer alloc.free(out3);
    try std.testing.expect(std.mem.indexOf(u8, out3, "@memset") == null);
}

test "a multi-byte constant fill leaves no scalar loop behind" {
    const source =
        \\func @fill32(%n: i64) -> i32 {
        \\entry:
        \\  %buf = alloca.i32 4, align 16
        \\  %neg = const.i64 -1
        \\  store.i64 %buf, %neg, align 8
        \\  %zero = const.i64 0
        \\  %one = const.i64 1
        \\  br loop(%zero)
        \\loop(%i: i64):
        \\  %cond = icmp.ult.i64 %i, %n
        \\  brif %cond, body, exit
        \\body:
        \\  %off = shl.i64 %i, 2
        \\  %addr = ptradd %buf, %off
        \\  %z32 = const.i32 0
        \\  store.i32 %addr, %z32, align 4
        \\  br latch
        \\latch:
        \\  %next = add.i64 %i, %one
        \\  br loop(%next)
        \\exit:
        \\  %res = load.i32 %buf, align 4
        \\  ret %res
        \\}
    ;
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseValid(&orig_ctx, source);
    const opt = try parseValid(&opt_ctx, source);
    try optimizeChecked(opt, 2);

    const printed = try text.printModule(alloc, opt);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "@memset") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "store.i32") == null);

    for ([_][1]i64{ .{3}, .{0} }) |case| {
        const before = try evalInt(&orig_ctx, orig, "fill32", &case);
        defer before.deinit(alloc);
        const after = try evalInt(&opt_ctx, opt, "fill32", &case);
        defer after.deinit(alloc);
        try expectSameResult(before, after);
    }
}
