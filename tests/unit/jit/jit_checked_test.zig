const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const jit_mod = @import("../../../src/jit/mod.zig");
const codegen = @import("../../../src/backend/x86_64/mod.zig");

const Jit = jit_mod.Jit;

test "jit lowers safe division checks and traps" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const source =
        \\func @udiv_safe(%a: i64, %b: i64) -> i64 {
        \\  entry:
        \\    %r = udiv.safe.i64 %a, %b
        \\    ret %r
        \\}
        \\func @sdiv_safe(%a: i64, %b: i64) -> i64 {
        \\  entry:
        \\    %r = sdiv.safe.i64 %a, %b
        \\    ret %r
        \\}
        \\func @urem_safe(%a: i64, %b: i64) -> i64 {
        \\  entry:
        \\    %r = urem.safe.i64 %a, %b
        \\    ret %r
        \\}
        \\func @srem_safe(%a: i64, %b: i64) -> i64 {
        \\  entry:
        \\    %r = srem.safe.i64 %a, %b
        \\    ret %r
        \\}
        \\func @bounds(%i: i64, %len: i64) -> i64 {
        \\  entry:
        \\    check.bounds %i, %len, trap 1
        \\    ret %i
        \\}
        \\func @nonnull(%p: ptr) -> i64 {
        \\  entry:
        \\    check.null %p, trap 2
        \\    %z = const.i64 5
        \\    ret %z
        \\}
        \\func @trapfn() -> void {
        \\  entry:
        \\    trap 3
        \\}
    ;
    const module = try text.parseModule(std.testing.allocator, &ctx, source);

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(module, .{});

    const BinFn = *const fn (i64, i64) callconv(.c) i64;
    const udiv_safe: BinFn = @ptrCast(@alignCast(jit.lookup("udiv_safe").?));
    const sdiv_safe: BinFn = @ptrCast(@alignCast(jit.lookup("sdiv_safe").?));
    const urem_safe: BinFn = @ptrCast(@alignCast(jit.lookup("urem_safe").?));
    const srem_safe: BinFn = @ptrCast(@alignCast(jit.lookup("srem_safe").?));
    const bounds: BinFn = @ptrCast(@alignCast(jit.lookup("bounds").?));
    const nonnull: *const fn (u64) callconv(.c) i64 = @ptrCast(@alignCast(jit.lookup("nonnull").?));

    try std.testing.expectEqual(@as(i64, 0), udiv_safe(7, 0));
    try std.testing.expectEqual(@as(i64, 3), udiv_safe(7, 2));
    try std.testing.expectEqual(@as(i64, 0), urem_safe(7, 0));
    try std.testing.expectEqual(@as(i64, 1), urem_safe(7, 2));
    try std.testing.expectEqual(@as(i64, 0), sdiv_safe(-7, 0));
    try std.testing.expectEqual(@as(i64, -3), sdiv_safe(-7, 2));
    try std.testing.expectEqual(@as(i64, 0), sdiv_safe(std.math.minInt(i64), -1));
    try std.testing.expectEqual(@as(i64, 0), srem_safe(std.math.minInt(i64), -1));
    try std.testing.expectEqual(@as(i64, 0), srem_safe(-7, 0));
    try std.testing.expectEqual(@as(i64, -1), srem_safe(-7, 2));

    try std.testing.expectEqual(@as(i64, 2), bounds(2, 5));
    try std.testing.expectEqual(@as(i64, 0), bounds(0, 1));

    var local: u8 = 1;
    try std.testing.expectEqual(@as(i64, 5), nonnull(@intFromPtr(&local)));
}

test "codegen accepts tuple returns and rejects bf16 values" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const tuple_source =
        \\func @pair() -> (i64, i64) {
        \\  entry:
        \\    %a = const.i64 1
        \\    %b = const.i64 2
        \\    ret %a, %b
        \\}
    ;
    const tuple_module = try text.parseModule(std.testing.allocator, &ctx, tuple_source);
    const compiled = try codegen.compileModule(std.testing.allocator, tuple_module, .{});
    defer {
        std.testing.allocator.free(compiled.text);
        std.testing.allocator.free(compiled.functions);
        std.testing.allocator.free(compiled.relocs);
        std.testing.allocator.free(compiled.data);
        std.testing.allocator.free(compiled.globals);
        std.testing.allocator.free(compiled.traps);
    }
    try std.testing.expect(compiled.text.len > 0);

    const bf16_source =
        \\func @bf() -> bf16 {
        \\  entry:
        \\    %x = const.bf16 1.5
        \\    ret %x
        \\}
    ;
    const bf16_module = try text.parseModule(std.testing.allocator, &ctx, bf16_source);
    try std.testing.expectError(error.Unsupported, codegen.compileModule(std.testing.allocator, bf16_module, .{}));
}
