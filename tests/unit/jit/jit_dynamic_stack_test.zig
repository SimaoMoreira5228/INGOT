const std = @import("std");
const builtin = @import("builtin");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const Jit = @import("../../../src/jit/mod.zig").Jit;

const alloc = std.testing.allocator;

test "arrays sized at run time are filled, passed on and freed in a loop" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx,
        \\func @last(%p: ptr, %n: i64, %a: i64, %b: i64, %c: i64, %d: i64, %e: i64, %f: i64) -> i64 {
        \\entry:
        \\  %one = const.i64 1
        \\  %index = sub.i64 %n, %one
        \\  %three = const.i64 3
        \\  %bytes = shl.i64 %index, %three
        \\  %at = ptradd %p, %bytes
        \\  %x = load.i64 %at
        \\  %s = add.i64 %x, %f
        \\  ret %s
        \\}
        \\func @f(%n: i64) -> i64 {
        \\entry:
        \\  %zero = const.i64 0
        \\  br loop(%n, %zero)
        \\loop(%left: i64, %sum: i64):
        \\  %more = icmp.ne.i64 %left, %zero
        \\  brif %more, body, done
        \\body:
        \\  %saved = stack_save.ptr
        \\  %buf = alloca.i64 %left, align 16
        \\  %one = const.i64 1
        \\  %index = sub.i64 %left, %one
        \\  %three = const.i64 3
        \\  %bytes = shl.i64 %index, %three
        \\  %at = ptradd %buf, %bytes
        \\  store.i64 %at, %left
        \\  %got = call.i64 @last(%buf, %left, %zero, %zero, %zero, %zero, %zero, %one)
        \\  %next = add.i64 %sum, %got
        \\  stack_restore %saved
        \\  br loop(%index, %next)
        \\done:
        \\  ret %sum
        \\}
        \\
    );

    for ([_]u8{ 0, 2 }) |optimization| {
        var jit = Jit.init(alloc);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = optimization });
        const F = *const fn (i64) callconv(.c) i64;
        const f: F = @ptrCast(@alignCast(jit.lookup("f") orelse return error.TestUnexpectedResult));
        try std.testing.expectEqual(@as(i64, 4000 * 4001 / 2 + 4000), f(4000));
    }
}

test "win64 functions handle dynamic frames, calls and stack arguments" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .windows) return error.SkipZigTest;

    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx,
        \\func win64 @sum4(%a: i64, %b: i64, %c: i64, %d: i64) -> i64 {
        \\entry:
        \\  %ab = add.i64 %a, %b
        \\  %cd = add.i64 %c, %d
        \\  %r = add.i64 %ab, %cd
        \\  ret %r
        \\}
        \\func win64 @f(%n: i64, %a: i64, %b: i64, %c: i64, %d: i64, %e: i64, %f: i64) -> i64 {
        \\entry:
        \\  %buf = alloca.i64 %n, align 16
        \\  %eight = const.i64 8
        \\  %at = ptradd %buf, %eight
        \\  store.i64 %at, %a
        \\  %x = load.i64 %at
        \\  %r = call.i64 win64 @sum4(%x, %b, %c, %d)
        \\  %s = add.i64 %r, %e
        \\  %t = add.i64 %s, %f
        \\  ret %t
        \\}
        \\
    );

    for ([_]u8{ 0, 2 }) |optimization| {
        var jit = Jit.init(alloc);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = optimization });
        const F = *const fn (i64, i64, i64, i64, i64, i64, i64) callconv(.{ .x86_64_win = .{} }) i64;
        const f: F = @ptrCast(@alignCast(jit.lookup("f") orelse return error.TestUnexpectedResult));
        try std.testing.expectEqual(@as(i64, 21), f(3, 1, 2, 3, 4, 5, 6));
    }
}

test "a run time sized frame survives a callee that tail calls with arguments in its base register" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;

    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx,
        \\callconv @plain on x86_64 {
        \\  args: r12 r13
        \\  returns: rax
        \\  preserved: none
        \\  stack: align 16, no red zone
        \\}
        \\callconv @high on x86_64 {
        \\  args: r15
        \\  returns: rax
        \\  preserved: none
        \\  stack: align 16, no red zone
        \\}
        \\func callconv @high @leaf(%a: i64) -> i64 {
        \\entry:
        \\  ret %a
        \\}
        \\func callconv @plain @hop(%a: i64, %b: i64) -> i64 {
        \\entry:
        \\  %r = call.i64 callconv @high tail @leaf(%b)
        \\  ret %r
        \\}
        \\func @f(%n: i64) -> i64 {
        \\entry:
        \\  %buf = alloca.i64 %n, align 16
        \\  store.i64 %buf, %n
        \\  %r = call.i64 callconv @plain @hop(%n, %n)
        \\  %x = load.i64 %buf
        \\  %sum = add.i64 %r, %x
        \\  ret %sum
        \\}
        \\
    );

    for ([_]u8{ 0, 2 }) |optimization| {
        var jit = Jit.init(alloc);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = optimization });
        const F = *const fn (i64) callconv(.c) i64;
        const f: F = @ptrCast(@alignCast(jit.lookup("f") orelse return error.TestUnexpectedResult));
        try std.testing.expectEqual(@as(i64, 6), f(3));
    }
}
