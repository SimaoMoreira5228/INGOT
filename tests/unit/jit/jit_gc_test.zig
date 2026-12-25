const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const jit_mod = @import("../../../src/jit/mod.zig");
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
        \\gcstrategy "toy" {
        \\  poll: @ingot_gc_poll
        \\  load: @ingot_gc_load_barrier when @ingot_gc_load_barrier_active
        \\  store: @ingot_gc_store_barrier when @ingot_gc_store_barrier_active
        \\}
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

test "jit gc barriers switch between inline fast path and runtime slow path" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const source =
        \\gcstrategy "toy" {
        \\  poll: @ingot_gc_poll
        \\  load: @ingot_gc_load_barrier when @ingot_gc_load_barrier_active
        \\  store: @ingot_gc_store_barrier when @ingot_gc_store_barrier_active
        \\}
        \\global @slot: i64 = 0
        \\global @ingot_gc_load_barrier_active: i64 = 0
        \\global @ingot_gc_store_barrier_active: i64 = 0
        \\global @load_calls: i64 = 0
        \\global @store_calls: i64 = 0
        \\func @ingot_gc_poll() -> void {
        \\entry:
        \\  ret
        \\}
        \\func @ingot_gc_load_barrier(%ptr: ptr) -> ref {
        \\entry:
        \\  %counter = global.addr @load_calls
        \\  %count = load.i64 %counter, align 8
        \\  %one = const.i64 1
        \\  %next = add.i64 %count, %one
        \\  store.i64 %counter, %next, align 8
        \\  %r = load.ref %ptr, align 8
        \\  ret %r
        \\}
        \\func @ingot_gc_store_barrier(%ptr: ptr, %value: ref) -> void {
        \\entry:
        \\  %counter = global.addr @store_calls
        \\  %count = load.i64 %counter, align 8
        \\  %one = const.i64 1
        \\  %next = add.i64 %count, %one
        \\  store.i64 %counter, %next, align 8
        \\  store.ref %ptr, %value, align 8
        \\  ret
        \\}
        \\func @barrier_roundtrip(%p: ref) -> ref gc "toy" {
        \\entry:
        \\  %slot = global.addr @slot
        \\  gc.store_ref %slot, %p
        \\  %loaded = gc.load_ref %slot
        \\  %off = const.i64 8
        \\  %derived = ref.derive %loaded, %off
        \\  safepoint.poll
        \\  ret %derived
        \\}
        \\
    ;
    const module = try text.parseModule(alloc, &ctx, source);

    var jit = Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = 1 });

    const raw = jit.lookup("barrier_roundtrip") orelse return error.TestUnexpectedResult;
    const call: *const fn (usize) callconv(.c) usize = @ptrCast(@alignCast(raw));
    const slot_raw = jit.lookup("slot") orelse return error.TestUnexpectedResult;
    const slot: *i64 = @ptrCast(@alignCast(slot_raw));
    const load_active_raw = jit.lookup("ingot_gc_load_barrier_active") orelse return error.TestUnexpectedResult;
    const load_active: *i64 = @ptrCast(@alignCast(load_active_raw));
    const store_active_raw = jit.lookup("ingot_gc_store_barrier_active") orelse return error.TestUnexpectedResult;
    const store_active: *i64 = @ptrCast(@alignCast(store_active_raw));
    const load_calls_raw = jit.lookup("load_calls") orelse return error.TestUnexpectedResult;
    const load_calls: *i64 = @ptrCast(@alignCast(load_calls_raw));
    const store_calls_raw = jit.lookup("store_calls") orelse return error.TestUnexpectedResult;
    const store_calls: *i64 = @ptrCast(@alignCast(store_calls_raw));

    try std.testing.expectEqual(@as(usize, 0x1008), call(0x1000));
    try std.testing.expectEqual(@as(i64, 0x1000), slot.*);
    try std.testing.expectEqual(@as(i64, 0), load_calls.*);
    try std.testing.expectEqual(@as(i64, 0), store_calls.*);

    load_active.* = 1;
    store_active.* = 1;
    try std.testing.expectEqual(@as(usize, 0x2008), call(0x2000));
    try std.testing.expectEqual(@as(i64, 0x2000), slot.*);
    try std.testing.expectEqual(@as(i64, 1), load_calls.*);
    try std.testing.expectEqual(@as(i64, 1), store_calls.*);

    load_active.* = 0;
    store_active.* = 0;
    try std.testing.expectEqual(@as(usize, 0x3008), call(0x3000));
    try std.testing.expectEqual(@as(i64, 0x3000), slot.*);
    try std.testing.expectEqual(@as(i64, 1), load_calls.*);
    try std.testing.expectEqual(@as(i64, 1), store_calls.*);
}
