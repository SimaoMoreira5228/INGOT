const std = @import("std");
const ir = @import("../../../src/ir/ir.zig");
const text = @import("../../../src/ir/text.zig");
const jit_mod = @import("../../../src/jit/jit.zig");

const alloc = std.testing.allocator;
const Jit = jit_mod.Jit;

fn hostStub() callconv(.c) void {}

test "jit binds a host symbol for lookup" {
    var jit = Jit.init(alloc);
    defer jit.deinit();
    try jit.addHostSymbol("ingot_gc_poll", @ptrCast(&hostStub));
    const raw = jit.lookup("ingot_gc_poll") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@intFromPtr(&hostStub), @intFromPtr(raw));
    try std.testing.expectError(
        error.DuplicateSymbol,
        jit.addHostSymbol("ingot_gc_poll", @ptrCast(&hostStub)),
    );
}

test "jit runs a gc function with a root and a poll counter" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const source =
        \\global @poll_count: i64 = 0
        \\func @ingot_gc_poll() -> void {
        \\entry:
        \\  %ptr = global.addr @poll_count
        \\  %value = load.i64 %ptr, align 8
        \\  %one = const.i64 1
        \\  %next = add.i64 %value, %one
        \\  store.i64 %ptr, %next, align 8
        \\  ret
        \\}
        \\func @sink(%p: ref, %x: i64) -> i64 {
        \\entry:
        \\  ret %x
        \\}
        \\func @run(%p: ref, %x: i64) -> i64 gc "toy" {
        \\entry:
        \\  safepoint.poll
        \\  %r = call.i64 @sink(%p, %x)
        \\  ret %r
        \\}
        \\
    ;
    const module = try text.parseModule(alloc, &ctx, source);

    var jit = Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = 1 });

    const raw = jit.lookup("run") orelse return error.TestUnexpectedResult;
    const run: *const fn (usize, i64) callconv(.c) i64 = @ptrCast(@alignCast(raw));
    try std.testing.expectEqual(@as(i64, 41), run(0, 41));

    const counter_raw = jit.lookup("poll_count") orelse return error.TestUnexpectedResult;
    const counter: *const i64 = @ptrCast(@alignCast(counter_raw));
    try std.testing.expectEqual(@as(i64, 1), counter.*);
}
