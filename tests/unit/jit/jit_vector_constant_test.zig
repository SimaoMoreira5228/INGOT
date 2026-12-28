const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const Jit = @import("../../../src/jit/mod.zig").Jit;

const gpa = std.testing.allocator;

// NOTE: one chain writes every lane, the other overwrites a lane and leaves the rest to its splat.
const source =
    \\func @fill(%out: ptr) -> void {
    \\entry:
    \\  %z = const.i32 0
    \\  %seed = const.i32 7
    \\  %a = const.i32 -1
    \\  %b = const.i32 305419896
    \\  %base = splat.v4xi32 %z
    \\  %v0 = insert.0.v4xi32 %base, %a
    \\  %v1 = insert.1.v4xi32 %v0, %b
    \\  %v2 = insert.2.v4xi32 %v1, %seed
    \\  %v3 = insert.3.v4xi32 %v2, %b
    \\  %rest = splat.v4xi32 %seed
    \\  %w0 = insert.2.v4xi32 %rest, %a
    \\  %w1 = insert.2.v4xi32 %w0, %b
    \\  store.v4xi32 %out, %v3, align 4
    \\  %sixteen = const.i64 16
    \\  %next = ptradd %out, %sixteen
    \\  store.v4xi32 %next, %w1, align 4
    \\  ret
    \\}
    \\
;

test "constant lane inserts give the same vectors at every optimization level" {
    const expected = [_]u32{ 0xffffffff, 305419896, 7, 305419896, 7, 7, 305419896, 7 };
    for ([_]u8{ 0, 2 }) |level| {
        var ctx = try ir.Context.init(gpa);
        defer ctx.deinit();
        const module = try text.parseModule(gpa, &ctx, source);
        var jit = Jit.init(gpa);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = level });
        const fill: *const fn (*[8]u32) callconv(.c) void = @ptrCast(@alignCast(jit.lookup("fill").?));
        var out: [8]u32 = undefined;
        fill(&out);
        try std.testing.expectEqualSlices(u32, &expected, &out);
    }
}
