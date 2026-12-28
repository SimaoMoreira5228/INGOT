const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const branch_split = @import("../../../../src/opt/passes/branch_split.zig");

const alloc = std.testing.allocator;

const source =
    \\func @all(%a: i64, %b: i64, %c: i64) -> i64 {
    \\entry:
    \\  %x = icmp.slt.i64 %a, %b
    \\  %y = icmp.slt.i64 %b, %c
    \\  %z = icmp.ne.i64 %a, %c
    \\  %xy = and.i1 %x, %y
    \\  %t = and.i1 %xy, %z
    \\  brif %t, yes(%a), no(%b)
    \\yes(%p: i64):
    \\  ret %p
    \\no(%q: i64):
    \\  %r = add.i64 %q, %c
    \\  ret %r
    \\}
    \\
    \\func @any(%a: i64, %b: i64, %c: i64) -> i64 {
    \\entry:
    \\  %x = icmp.slt.i64 %a, %b
    \\  %y = icmp.slt.i64 %b, %c
    \\  %t = or.i1 %x, %y
    \\  brif %t, yes(%a), no(%b)
    \\yes(%p: i64):
    \\  ret %p
    \\no(%q: i64):
    \\  %r = add.i64 %q, %c
    \\  ret %r
    \\}
    \\
    \\func @reused(%a: i64, %b: i64) -> i64 {
    \\entry:
    \\  %x = icmp.slt.i64 %a, %b
    \\  %zero = const.i64 0
    \\  %y = icmp.ne.i64 %a, %zero
    \\  %t = and.i1 %x, %y
    \\  brif %t, yes, no
    \\yes:
    \\  %w = zext.i64 %t
    \\  ret %w
    \\no:
    \\  ret %b
    \\}
    \\
;

fn call(ctx: *ir.Context, module: *ir.Module, name: []const u8, args: [3]i64) !u128 {
    const i64_ty = try ctx.typeInt(64);
    var inputs: [3]interp.Result = undefined;
    for (args, 0..) |arg, i| inputs[i] = .{ .ty = i64_ty, .bits = @as(u64, @bitCast(arg)) };
    const result = try interp.evalFunction(alloc, module.findFunction(name).?, &inputs);
    defer result.deinit(alloc);
    return result.bits;
}

test "splitBranches turns joined compares into a chain of branches" {
    var before_ctx = try ir.Context.init(alloc);
    defer before_ctx.deinit();
    var after_ctx = try ir.Context.init(alloc);
    defer after_ctx.deinit();
    const before = try text.parseModule(alloc, &before_ctx, source);
    const after = try text.parseModule(alloc, &after_ctx, source);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    for (after.functions.items) |func| {
        const split = try branch_split.splitBranches(arena.allocator(), func);
        try std.testing.expectEqual(!std.mem.eql(u8, func.name, "reused"), split);
    }
    try verifier.verifyModule(alloc, after);
    try std.testing.expectEqual(@as(usize, 5), after.findFunction("all").?.blocks.items.len);
    try std.testing.expectEqual(@as(usize, 4), after.findFunction("any").?.blocks.items.len);

    const values = [_]i64{ -1, 0, 1, 2 };
    for (values) |a| {
        for (values) |b| {
            for (values) |c| {
                for ([_][]const u8{ "all", "any" }) |name| {
                    try std.testing.expectEqual(
                        try call(&before_ctx, before, name, .{ a, b, c }),
                        try call(&after_ctx, after, name, .{ a, b, c }),
                    );
                }
            }
        }
    }
}
