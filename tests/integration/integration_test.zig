const std = @import("std");
const ir = @import("../../src/ir/mod.zig");
const text = @import("../../src/ir/text/mod.zig");
const interp = @import("../../src/interp/mod.zig");

const loop_source =
    \\func @sum(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.sgt.i64 %n, %z
    \\  brif %c, head(%n, %z), done(%z)
    \\head(%i: i64, %acc: i64):
    \\  %acc2 = add.i64 %acc, %i
    \\  %one = const.i64 1
    \\  %i2 = sub.i64 %i, %one
    \\  %more = icmp.sgt.i64 %i2, %z
    \\  brif %more, head(%i2, %acc2), done(%acc2)
    \\done(%r: i64):
    \\  ret %r
    \\}
;

test "parse, print, and interpret a loop" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();

    const module = try text.parseModule(std.testing.allocator, &ctx, loop_source);
    const func = module.findFunction("sum") orelse return error.MissingFunction;
    const i64_ty = try ctx.typeInt(64);

    const result = try interp.evalFunction(std.testing.allocator, func, &.{
        .{ .ty = i64_ty, .bits = 5 },
    });
    try std.testing.expectEqual(@as(u128, 15), result.bits);

    const printed = try text.printModule(std.testing.allocator, module);
    defer std.testing.allocator.free(printed);

    var ctx2 = try ir.Context.init(std.testing.allocator);
    defer ctx2.deinit();
    const reparsed = try text.parseModule(std.testing.allocator, &ctx2, printed);
    const func2 = reparsed.findFunction("sum") orelse return error.MissingFunction;
    const i64_ty2 = try ctx2.typeInt(64);
    const result2 = try interp.evalFunction(std.testing.allocator, func2, &.{
        .{ .ty = i64_ty2, .bits = 9 },
    });
    try std.testing.expectEqual(@as(u128, 45), result2.bits);
}

const global_source =
    \\global @counter: i64 = 7
    \\func @get() -> i64 {
    \\entry:
    \\  %p = global.addr @counter
    \\  %v = load.i64 %p, align 8
    \\  ret %v
    \\}
    \\func @add(%x: i64) -> i64 {
    \\entry:
    \\  %p = global.addr @counter
    \\  %old = load.i64 %p, align 8
    \\  %new = add.i64 %old, %x
    \\  store.i64 %p, %new, align 8
    \\  ret %new
    \\}
;

test "global address round-trips and interprets" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();

    const module = try text.parseModule(std.testing.allocator, &ctx, global_source);
    const get_func = module.findFunction("get") orelse return error.MissingFunction;
    const add_func = module.findFunction("add") orelse return error.MissingFunction;
    const i64_ty = try ctx.typeInt(64);

    const initial = try interp.evalFunction(std.testing.allocator, get_func, &.{});
    try std.testing.expectEqual(@as(u128, 7), initial.bits);

    const added = try interp.evalFunction(std.testing.allocator, add_func, &.{
        .{ .ty = i64_ty, .bits = 5 },
    });
    try std.testing.expectEqual(@as(u128, 12), added.bits);

    const printed = try text.printModule(std.testing.allocator, module);
    defer std.testing.allocator.free(printed);

    var ctx2 = try ir.Context.init(std.testing.allocator);
    defer ctx2.deinit();
    const reparsed = try text.parseModule(std.testing.allocator, &ctx2, printed);
    try std.testing.expectEqual(@as(usize, 1), reparsed.globals.items.len);
    const global = reparsed.globals.items[0];
    try std.testing.expect(global.init != null);
    const raw = global.init.?;
    try std.testing.expectEqual(@as(usize, 8), raw.len);
    try std.testing.expectEqual(@as(u8, 7), raw[0]);
}

test "jit shares global data across functions" {
    const jit_mod = @import("../../src/jit/mod.zig");

    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();

    const module = try text.parseModule(std.testing.allocator, &ctx, global_source);
    var jit = jit_mod.Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(module, .{});

    const get_addr = jit.lookup("get") orelse return error.MissingFunction;
    const add_addr = jit.lookup("add") orelse return error.MissingFunction;
    const get_fn: *const fn () callconv(.c) i64 = @ptrCast(@alignCast(get_addr));
    const add_fn: *const fn (i64) callconv(.c) i64 = @ptrCast(@alignCast(add_addr));

    try std.testing.expectEqual(@as(i64, 7), get_fn());
    try std.testing.expectEqual(@as(i64, 12), add_fn(5));
    try std.testing.expectEqual(@as(i64, 12), get_fn());
}
