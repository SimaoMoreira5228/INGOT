const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const tail_position = @import("../../../../src/opt/passes/tail_position.zig");

const alloc = std.testing.allocator;

const source =
    \\func @callee(%x: i64) -> i64 {
    \\entry:
    \\  ret %x
    \\}
    \\func @direct(%x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 @callee(%x)
    \\  ret %r
    \\}
    \\func @joined(%x: i64) -> i64 {
    \\entry:
    \\  %c = icmp.eq.i64 %x, 0
    \\  brif %c, zero, other
    \\zero:
    \\  br out(%x)
    \\other:
    \\  %r = call.i64 @callee(%x)
    \\  br out(%r)
    \\out(%v: i64):
    \\  ret %v
    \\}
    \\func @changes_result(%x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 @callee(%x)
    \\  %s = add.i64 %r, 1
    \\  ret %s
    \\}
    \\func @owns_stack(%x: i64) -> i64 {
    \\entry:
    \\  %eight = const.i64 8
    \\  %slot = alloca.i8 %eight, align 8
    \\  store.i64 %slot, %x, align 8
    \\  %address = load.i64 %slot, align 8
    \\  %r = call.i64 @callee(%address)
    \\  ret %r
    \\}
    \\
;

fn hasTailCall(module: *ir.Module, name: []const u8) bool {
    for (module.findFunction(name).?.values.items) |value| {
        if (value.block == null or value.extra != .call) continue;
        if (value.extra.call.tail) return true;
    }
    return false;
}

test "marks calls whose result is returned at once by a function that keeps nothing on the stack" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);

    try tail_position.markSiblingCalls(module);
    try verifier.verifyModule(alloc, module);

    try std.testing.expect(hasTailCall(module, "direct"));
    try std.testing.expect(hasTailCall(module, "joined"));
    try std.testing.expect(!hasTailCall(module, "changes_result"));
    try std.testing.expect(!hasTailCall(module, "owns_stack"));
}
