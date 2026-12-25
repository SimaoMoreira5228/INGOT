const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const constant_time = @import("../../../src/analysis/constant_time.zig");

const alloc = std.testing.allocator;

fn expectRules(source: []const u8, expected: []const constant_time.Rule) !void {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    try verifier.verifyModule(alloc, module);

    var violations: std.ArrayList(constant_time.Violation) = .empty;
    defer violations.deinit(alloc);
    try constant_time.check(alloc, module, &violations);

    try std.testing.expectEqual(expected.len, violations.items.len);
    for (expected, violations.items) |rule, violation| try std.testing.expectEqual(rule, violation.rule);
}

test "a secret may be selected on and computed with" {
    try expectRules(
        \\func @f(%a: i64, %b: i64, %k: secret i64) -> i64 {
        \\entry:
        \\  %x = xor.i64 %a, %k
        \\  %c = icmp.ult.i64 %x, %b
        \\  %r = select %c, %a, %b
        \\  ret %r
        \\}
    , &.{});
}

test "a secret may not decide a branch, an address, a division or a trap" {
    try expectRules(
        \\func @f(%p: ptr, %n: i64, %k: secret i64) -> void {
        \\entry:
        \\  %q = ptradd %p, %k
        \\  %v = load.i64 %q
        \\  %d = udiv.i64 %n, %k
        \\  check.bounds %k, %n, trap 1
        \\  %c = icmp.eq.i64 %k, %n
        \\  brif %c, yes, no
        \\yes:
        \\  ret
        \\no:
        \\  ret
        \\}
    , &.{ .address, .division, .trap, .branch });
}

test "secrecy follows block arguments, stack buffers and returns" {
    try expectRules(
        \\func @load_key(%k: secret i64) -> i64 {
        \\entry:
        \\  %buf = alloca.i64 1, align 8
        \\  store.i64 %buf, %k
        \\  %v = load.i64 %buf
        \\  br done(%v)
        \\done(%x: i64):
        \\  ret %x
        \\}
        \\func @use(%k: secret i64) -> void {
        \\entry:
        \\  %v = call.i64 @load_key(%k)
        \\  %z = const.i64 0
        \\  %c = icmp.eq.i64 %v, %z
        \\  brif %c, a, b
        \\a:
        \\  ret
        \\b:
        \\  ret
        \\}
    , &.{.branch});
}

test "a secret argument needs a secret parameter" {
    try expectRules(
        \\func @open(%x: i64) -> void {
        \\entry:
        \\  ret
        \\}
        \\func @f(%k: secret i64) -> void {
        \\entry:
        \\  call @open(%k)
        \\  ret
        \\}
    , &.{.argument});
}

test "a secret parameter keeps its mark through text" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx,
        \\func @f(%k: secret i64) -> void {
        \\entry:
        \\  ret
        \\}
    );
    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, ": secret i64") != null);
}
