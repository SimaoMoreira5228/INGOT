const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const optimize = @import("../../../../src/opt/mod.zig");

const alloc = std.testing.allocator;

fn evalInt(ctx: *ir.Context, module: *ir.Module, x: i64) !u128 {
    const func = module.findFunction("f") orelse return error.MissingFunction;
    const inputs = [_]interp.Result{
        .{ .ty = try ctx.typeInt(32), .bits = @as(u32, @truncate(@as(u64, @bitCast(x)))) },
    };
    const result = try interp.evalFunction(alloc, func, &inputs);
    defer result.deinit(alloc);
    try std.testing.expect(!result.poison);
    return result.bits;
}

// NOTE: optimizes `@f`, checks it on every input near the tested constants and returns its text.
fn optimized(source: []const u8) ![]u8 {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try text.parseModule(alloc, &orig_ctx, source);
    const changed = try text.parseModule(alloc, &opt_ctx, source);
    try optimize.optimizeModule(alloc, changed, 2);
    try verifier.verifyModule(alloc, changed);

    var x: i64 = -200;
    while (x < 600) : (x += 1) {
        try std.testing.expectEqual(try evalInt(&orig_ctx, orig, x), try evalInt(&opt_ctx, changed, x));
    }
    return text.printModule(alloc, changed);
}

fn count(printed: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, printed, needle);
}

test "two branches that bound one value become one unsigned compare" {
    const printed = try optimized(
        \\func @f(%x: i32) -> i32 {
        \\entry:
        \\  %a = icmp.sge.i32 %x, 48
        \\  brif %a, upper, no
        \\upper:
        \\  %b = icmp.sle.i32 %x, 57
        \\  brif %b, yes, no
        \\yes:
        \\  %one = const.i32 1
        \\  ret %one
        \\no:
        \\  %zero = const.i32 0
        \\  ret %zero
        \\}
    );
    defer alloc.free(printed);
    try std.testing.expectEqual(@as(usize, 1), count(printed, "icmp."));
    try std.testing.expectEqual(@as(usize, 1), count(printed, "icmp.ule"));
}

test "a chain of equalities with one value becomes a bit test" {
    const printed = try optimized(
        \\func @f(%x: i32) -> i32 {
        \\entry:
        \\  %yes = const.i32 1
        \\  %a = icmp.eq.i32 %x, 32
        \\  brif %a, done(%yes), tab
        \\tab:
        \\  %b = icmp.eq.i32 %x, 9
        \\  brif %b, done(%yes), newline
        \\newline:
        \\  %c = icmp.eq.i32 %x, 10
        \\  brif %c, done(%yes), last
        \\last:
        \\  %d = icmp.eq.i32 %x, 13
        \\  %wide = zext.i32 %d
        \\  br done(%wide)
        \\done(%r: i32):
        \\  ret %r
        \\}
    );
    defer alloc.free(printed);
    try std.testing.expectEqual(@as(usize, 1), count(printed, "lshr."));
    try std.testing.expectEqual(@as(usize, 0), count(printed, "select"));
    try std.testing.expectEqual(@as(usize, 0), count(printed, "brif"));
}

test "a set wider than 32 values is tested in 64 bits" {
    const printed = try optimized(
        \\func @f(%x: i32) -> i32 {
        \\entry:
        \\  %a = icmp.eq.i32 %x, 100
        \\  brif %a, yes, second
        \\second:
        \\  %b = icmp.eq.i32 %x, 141
        \\  brif %b, yes, third
        \\third:
        \\  %c = icmp.eq.i32 %x, 163
        \\  brif %c, yes, no
        \\yes:
        \\  %one = const.i32 1
        \\  ret %one
        \\no:
        \\  %zero = const.i32 0
        \\  ret %zero
        \\}
    );
    defer alloc.free(printed);
    try std.testing.expectEqual(@as(usize, 1), count(printed, "lshr.i64"));
    try std.testing.expectEqual(@as(usize, 1), count(printed, "brif"));
}

test "tests of two fields of one word become one masked compare" {
    const printed = try optimized(
        \\func @f(%x: i32) -> i32 {
        \\entry:
        \\  %low = and.i32 %x, 7
        \\  %a = icmp.eq.i32 %low, 2
        \\  brif %a, second, no
        \\second:
        \\  %shifted = lshr.i32 %x, 3
        \\  %high = and.i32 %shifted, 31
        \\  %b = icmp.eq.i32 %high, 7
        \\  brif %b, yes, no
        \\yes:
        \\  %one = const.i32 1
        \\  ret %one
        \\no:
        \\  %zero = const.i32 0
        \\  ret %zero
        \\}
    );
    defer alloc.free(printed);
    try std.testing.expectEqual(@as(usize, 1), count(printed, "icmp."));
    try std.testing.expectEqual(@as(usize, 1), count(printed, "const.i32 255"));
    try std.testing.expectEqual(@as(usize, 1), count(printed, "const.i32 58"));
}

test "a disjunction with a side that always holds is not turned into a range" {
    const printed = try optimized(
        \\func @f(%x: i32) -> i32 {
        \\entry:
        \\  %a = icmp.sle.i32 %x, 2147483647
        \\  %b = icmp.sgt.i32 %x, 256
        \\  %c = icmp.sge.i32 %x, -2147483648
        \\  %d = icmp.slt.i32 %x, 7
        \\  %first = or.i1 %a, %b
        \\  %second = or.i1 %c, %d
        \\  %both = and.i1 %first, %second
        \\  %r = zext.i32 %both
        \\  ret %r
        \\}
    );
    defer alloc.free(printed);
}

test "an empty signed range is not read as an unsigned one" {
    const printed = try optimized(
        \\func @f(%x: i32) -> i32 {
        \\entry:
        \\  %a = icmp.sge.i32 %x, 5
        \\  %b = icmp.sle.i32 %x, -1
        \\  %empty = and.i1 %a, %b
        \\  %c = icmp.eq.i32 %x, 3
        \\  %d = or.i1 %empty, %c
        \\  %r = zext.i32 %d
        \\  ret %r
        \\}
    );
    defer alloc.free(printed);
}
