const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const const_fold = @import("../../../../src/opt/passes/const_fold.zig");

const gpa = std.testing.allocator;

const source =
    \\local const global @table: i64 = 578437695752307201
    \\const global @shared: i64 = 1
    \\local global @mutable: i64 = 1
    \\func @f() -> i8 {
    \\entry:
    \\  %base = global.addr @table
    \\  %two = const.i64 2
    \\  %at = ptradd %base, %two
    \\  %v = load.i8 %at, align 1
    \\  ret %v
    \\}
    \\func @past() -> i32 {
    \\entry:
    \\  %base = global.addr @table
    \\  %six = const.i64 6
    \\  %at = ptradd %base, %six
    \\  %v = load.i32 %at, align 1
    \\  ret %v
    \\}
    \\func @exported() -> i64 {
    \\entry:
    \\  %base = global.addr @shared
    \\  %v = load.i64 %base, align 8
    \\  ret %v
    \\}
    \\func @written() -> i64 {
    \\entry:
    \\  %base = global.addr @mutable
    \\  %v = load.i64 %base, align 8
    \\  ret %v
    \\}
;

fn returned(module: *ir.Module, name: []const u8) !*const ir.Value {
    const func = module.findFunction(name).?;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    _ = try const_fold.foldConstants(arena.allocator(), func);
    return func.entry.?.last.?.operands[0];
}

test "a load from a local constant global at a known offset becomes its bytes" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try text.parseModule(gpa, &ctx, source);

    const folded = try returned(module, "f");
    try std.testing.expectEqual(.const_int, folded.op);
    try std.testing.expectEqual(3, ir.intConstToU64(folded.extra.int_const).?);

    for ([_][]const u8{ "past", "exported", "written" }) |name| {
        try std.testing.expectEqual(.load, (try returned(module, name)).op);
    }
}
