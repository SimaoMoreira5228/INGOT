const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const binary = @import("../../../src/ir/binary/mod.zig");
const Jit = @import("../../../src/jit/mod.zig").Jit;
const host_cpu = @import("../../../src/jit/host_cpu.zig");

const gpa = std.testing.allocator;

// NOTE: the same 256-bit sum in a baseline function and in one that may use AVX2.
const source =
    \\func @plain(%a: ptr, %b: ptr, %out: ptr) -> void {
    \\entry:
    \\  %x = load.v8xi32 %a, align 1
    \\  %y = load.v8xi32 %b, align 1
    \\  %r = add.v8xi32 %x, %y
    \\  store.v8xi32 %out, %r, align 1
    \\  ret
    \\}
    \\func @wide(%a: ptr, %b: ptr, %out: ptr) -> void target(avx2) {
    \\entry:
    \\  %x = load.v8xi32 %a, align 1
    \\  %y = load.v8xi32 %b, align 1
    \\  %r = add.v8xi32 %x, %y
    \\  store.v8xi32 %out, %r, align 1
    \\  ret
    \\}
    \\local func @add(%x: v8xi32, %y: v8xi32) -> v8xi32 inline(never) target(avx2) {
    \\entry:
    \\  %r = add.v8xi32 %x, %y
    \\  ret %r
    \\}
    \\func @private(%a: ptr, %b: ptr, %out: ptr) -> void target(avx2) {
    \\entry:
    \\  %x = load.v8xi32 %a, align 1
    \\  %y = load.v8xi32 %b, align 1
    \\  %r = call.v8xi32 @add(%x, %y)
    \\  store.v8xi32 %out, %r, align 1
    \\  ret
    \\}
    \\local func @add_shared(%x: v8xi32, %y: v8xi32) -> v8xi32 inline(never) target(avx2) {
    \\entry:
    \\  %r = add.v8xi32 %x, %y
    \\  ret %r
    \\}
    \\func @from_baseline(%a: ptr, %b: ptr, %out: ptr) -> void {
    \\entry:
    \\  %x = load.v8xi32 %a, align 1
    \\  %y = load.v8xi32 %b, align 1
    \\  %r = call.v8xi32 @add_shared(%x, %y)
    \\  store.v8xi32 %out, %r, align 1
    \\  ret
    \\}
    \\func @caller(%a: ptr, %b: ptr, %out: ptr) -> void {
    \\entry:
    \\  call.void @wide(%a, %b, %out)
    \\  ret
    \\}
;

const Sum = *const fn (*const [8]u32, *const [8]u32, *[8]u32) callconv(.c) void;

// NOTE: `vpaddd` on `ymm` registers, in its two-byte VEX form.
fn usesAvx2(code: []const u8) bool {
    for (0..code.len -| 2) |i| {
        if (code[i] == 0xc5 and code[i + 1] & 0x07 == 0x05 and code[i + 2] == 0xfe) return true;
    }
    return false;
}

test "a function gets the features it asks for and its callers keep their own" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try text.parseModule(gpa, &ctx, source);

    const bytes = try binary.encodeModule(gpa, module);
    defer gpa.free(bytes);
    var other = try ir.Context.init(gpa);
    defer other.deinit();
    const decoded = try binary.decodeModule(gpa, &other, bytes);
    try std.testing.expect(decoded.findFunction("wide").?.features.avx2);
    try std.testing.expect(!decoded.findFunction("plain").?.features.avx2);

    var jit = Jit.init(gpa);
    defer jit.deinit();
    try jit.addModule(decoded, .{ .opt_level = 2 });
    try std.testing.expectEqual(.call, decoded.findFunction("caller").?.entry.?.last.?.prev.?.op);

    const plain: [*]const u8 = @ptrCast(jit.lookup("plain").?);
    const wide: [*]const u8 = @ptrCast(jit.lookup("wide").?);
    try std.testing.expect(!usesAvx2(plain[0..32]));
    try std.testing.expect(usesAvx2(wide[0..32]));

    var a: [8]u32 = undefined;
    var b: [8]u32 = undefined;
    for (&a, &b, 0..) |*x, *y, i| {
        x.* = @intCast(i);
        y.* = @intCast(i * 100);
    }
    var out: [8]u32 = undefined;
    const run: Sum = @ptrCast(@alignCast(jit.lookup("plain").?));
    run(&a, &b, &out);
    try std.testing.expectEqual(7 * 101, out[7]);

    if (!host_cpu.hasAvx2()) return;
    out = @splat(0);
    const through: Sum = @ptrCast(@alignCast(jit.lookup("caller").?));
    through(&a, &b, &out);
    try std.testing.expectEqual(7 * 101, out[7]);

    out = @splat(0);
    const direct: Sum = @ptrCast(@alignCast(jit.lookup("private").?));
    direct(&a, &b, &out);
    try std.testing.expectEqual(7 * 101, out[7]);
    try std.testing.expect(decoded.findFunction("add").?.params.items[0].ty.isVector());

    out = @splat(0);
    const mixed: Sum = @ptrCast(@alignCast(jit.lookup("from_baseline").?));
    mixed(&a, &b, &out);
    try std.testing.expectEqual(7 * 101, out[7]);
    try std.testing.expect(decoded.findFunction("add_shared").?.params.items[0].ty.isPointer());
}

test "functions get inlined into callers that have their features from the module" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    if (!host_cpu.hasAvx2()) return error.SkipZigTest;
    var jit = Jit.init(gpa);
    defer jit.deinit();
    const helpers = try text.parseModule(gpa, &ctx,
        \\func @f(%x: i64) -> i64 {
        \\entry:
        \\  %r = call.i64 @wide(%x)
        \\  ret %r
        \\}
        \\local func @wide(%x: i64) -> i64 inline(always) target(avx2) {
        \\entry:
        \\  %r = add.i64 %x, %x
        \\  ret %r
        \\}
    );
    try jit.addModule(helpers, .{ .opt_level = 2, .features = .{ .avx2 = true } });
    try std.testing.expectEqual(null, helpers.findFunction("wide"));
}
