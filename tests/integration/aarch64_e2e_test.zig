const std = @import("std");
const ir = @import("../../src/ir/mod.zig");
const text = @import("../../src/ir/text/mod.zig");
const object = @import("../../src/emit/mod.zig");

const int_ir = @embedFile("../fixtures/aarch64_e2e/int.ig");
const int_harness = @embedFile("../fixtures/aarch64_e2e/int_harness.c");
const float_ir = @embedFile("../fixtures/aarch64_e2e/float.ig");
const float_harness = @embedFile("../fixtures/aarch64_e2e/float_harness.c");
const callconv_ir = @embedFile("../fixtures/aarch64_e2e/callconv.ig");
const callconv_harness = @embedFile("../fixtures/aarch64_e2e/callconv_harness.c");
const tail_ir = @embedFile("../fixtures/aarch64_e2e/tail.ig");
const tail_harness = @embedFile("../fixtures/aarch64_e2e/tail_harness.c");
const mir_ir = @embedFile("../fixtures/aarch64_e2e/mir.ig");
const mir_harness = @embedFile("../fixtures/aarch64_e2e/mir_harness.c");
const gc_barrier_ir = @embedFile("../fixtures/aarch64_e2e/gc_barrier.ig");
const gc_barrier_harness = @embedFile("../fixtures/aarch64_e2e/gc_barrier_harness.c");
const hardening_ir = @embedFile("../fixtures/aarch64_e2e/hardening.ig");
const hardening_harness = @embedFile("../fixtures/aarch64_e2e/hardening_harness.c");

const legalize_ir = @embedFile("../fixtures/aarch64_e2e/legalize.ig");
const legalize_harness = @embedFile("../fixtures/aarch64_e2e/legalize_harness.c");
const atomics_ir = @embedFile("../fixtures/atomics/atomics.ig");
const atomics_harness = @embedFile("../fixtures/atomics/atomics_harness.c");
const idiom_ir = @embedFile("../fixtures/idioms/idiom.ig");
const idiom_harness = @embedFile("../fixtures/idioms/idiom_harness.c");

fn toolAvailable(io: std.Io, argv: []const []const u8) !bool {
    const result = std.process.run(std.testing.allocator, io, .{ .argv = argv }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    return result.term.success();
}

fn runAarch64Case(ir_source: []const u8, harness_source: []const u8) !void {
    return runAarch64CaseOptions(ir_source, harness_source, .{});
}

fn runAarch64CaseOptions(
    ir_source: []const u8,
    harness_source: []const u8,
    options: object.CompileOptions,
) !void {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    if (!try toolAvailable(io, &.{ "zig", "version" })) return error.SkipZigTest;
    if (!try toolAvailable(io, &.{ "qemu-aarch64", "--version" })) return error.SkipZigTest;

    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, ir_source);

    const object_bytes = try object.emitObjectBytesForArch(alloc, module, options, .aarch64);
    defer alloc.free(object_bytes);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "case.o", .data = object_bytes });
    try tmp.dir.writeFile(io, .{ .sub_path = "harness.c", .data = harness_source });

    const object_path = try tmp.dir.realPathFileAlloc(io, "case.o", alloc);
    defer alloc.free(object_path);
    const harness_path = try tmp.dir.realPathFileAlloc(io, "harness.c", alloc);
    defer alloc.free(harness_path);
    const exe_path = try std.fmt.allocPrint(alloc, "{s}.exe", .{object_path});
    defer alloc.free(exe_path);

    const link = try std.process.run(alloc, io, .{
        .argv = &.{
            "zig",
            "cc",
            "-target",
            "aarch64-linux-musl",
            "-static",
            harness_path,
            object_path,
            "-o",
            exe_path,
        },
    });
    defer alloc.free(link.stdout);
    defer alloc.free(link.stderr);
    if (!link.term.success()) {
        std.debug.print("aarch64 link failed: {s}\n", .{link.stderr});
        return error.TestUnexpectedResult;
    }

    const run = try std.process.run(alloc, io, .{
        .argv = &.{ "qemu-aarch64", exe_path },
    });
    defer alloc.free(run.stdout);
    defer alloc.free(run.stderr);
    if (!run.term.success()) {
        std.debug.print("aarch64 run failed: stdout={s} stderr={s}\n", .{ run.stdout, run.stderr });
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualStrings("ok\n", run.stdout);
}

test "aarch64 integer, memory, call, and control-flow cases run under qemu" {
    try runAarch64Case(int_ir, int_harness);
}

test "aarch64 float, comparison, conversion, and mixed-argument cases run under qemu" {
    try runAarch64Case(float_ir, float_harness);
}

test "aarch64 custom conventions, preserved registers, and indirect calls run under qemu" {
    try runAarch64Case(callconv_ir, callconv_harness);
}

test "aarch64 guaranteed tail calls run under qemu" {
    try runAarch64Case(tail_ir, tail_harness);
}

test "aarch64 MIR pressure, memory, globals, indirect calls, and narrow widths run under qemu" {
    try runAarch64Case(mir_ir, mir_harness);
}

test "aarch64 gc barriers and derived root maps run under qemu" {
    try runAarch64Case(gc_barrier_ir, gc_barrier_harness);
}

test "aarch64 zero locals and call-clobbered clearing run under qemu" {
    try runAarch64CaseOptions(hardening_ir, hardening_harness, .{ .hardening = .{
        .init_locals_zero = true,
        .clear_call_clobbered = true,
    } });
}

const rotate_ir =
    \\func @rot64(%x: i64) -> i64 {
    \\entry:
    \\  %l = const.i64 27
    \\  %r = const.i64 37
    \\  %left = shl.i64 %x, %l
    \\  %right = lshr.i64 %x, %r
    \\  %res = or.i64 %left, %right
    \\  ret %res
    \\}
    \\func @rot32(%x: i32) -> i32 {
    \\entry:
    \\  %l = const.i32 7
    \\  %r = const.i32 25
    \\  %left = shl.i32 %x, %l
    \\  %right = lshr.i32 %x, %r
    \\  %res = or.i32 %left, %right
    \\  ret %res
    \\}
    \\
;

const rotate_harness =
    \\#include <stdint.h>
    \\#include <stdio.h>
    \\extern uint64_t rot64(uint64_t x);
    \\extern uint32_t rot32(uint32_t x);
    \\int main(void) {
    \\    uint64_t a = 0x0123456789abcdefULL;
    \\    uint64_t ea = (a << 27) | (a >> 37);
    \\    if (rot64(a) != ea) return 1;
    \\    uint32_t b = 0x89abcdefu;
    \\    uint32_t eb = (b << 7) | (b >> 25);
    \\    if (rot32(b) != eb) return 2;
    \\    puts("ok");
    \\    return 0;
    \\}
    \\
;

test "aarch64 rotate lowering runs under qemu" {
    try runAarch64CaseOptions(rotate_ir, rotate_harness, .{ .opt_level = 2 });
}

test "aarch64 legalization, wide returns, checked traps and conversions run under qemu" {
    try runAarch64Case(legalize_ir, legalize_harness);
    try runAarch64CaseOptions(legalize_ir, legalize_harness, .{ .opt_level = 2 });
}

test "aarch64 atomic operations run under qemu" {
    try runAarch64Case(atomics_ir, atomics_harness);
    try runAarch64CaseOptions(atomics_ir, atomics_harness, .{ .opt_level = 2 });
}

test "aarch64 memory and bit idioms run under qemu" {
    try runAarch64CaseOptions(idiom_ir, idiom_harness, .{ .opt_level = 2 });
}

test "aarch64 byte and halfword lanes compute like scalars under qemu" {
    const source =
        \\func @bytes(%a: ptr, %b: ptr, %o: ptr) -> void {
        \\entry:
        \\  %x = load.v16xi8 %a, align 16
        \\  %y = load.v16xi8 %b, align 16
        \\  %m = mul.v16xi8 %x, %y
        \\  %lane = extract.15 %y
        \\  %s = splat.v16xi8 %lane
        \\  %d = sub.v16xi8 %m, %s
        \\  %mask = splat.v16xi8 7
        \\  %amount = and.v16xi8 %y, %mask
        \\  %r = ashr.v16xi8 %d, %amount
        \\  store.v16xi8 %o, %r, align 16
        \\  ret
        \\}
        \\func @halves(%a: ptr, %b: ptr, %o: ptr) -> void {
        \\entry:
        \\  %x = load.v8xi16 %a, align 16
        \\  %y = load.v8xi16 %b, align 16
        \\  %p = shuffle.v8xi16 %x, %y, [1, 8, 3, 10, 5, 12, 7, 14]
        \\  %q = insert.6.v8xi16 %p, 999
        \\  %r = mul.v8xi16 %q, %y
        \\  store.v8xi16 %o, %r, align 16
        \\  ret
        \\}
        \\
    ;
    const harness =
        \\#include <stdint.h>
        \\#include <stdio.h>
        \\void bytes(void *, void *, void *);
        \\void halves(void *, void *, void *);
        \\int main(void) {
        \\    _Alignas(16) uint8_t a[16], b[16], o[16];
        \\    _Alignas(16) uint16_t c[8], d[8], e[8];
        \\    const int picks[8] = {1, 8, 3, 10, 5, 12, 7, 14};
        \\    int bad = 0;
        \\    for (int seed = 0; seed < 64; seed++) {
        \\        for (int i = 0; i < 16; i++) a[i] = seed * 31 + i * 17, b[i] = seed * 13 + i * 29;
        \\        for (int i = 0; i < 8; i++) c[i] = seed * 3001 + i * 911, d[i] = seed * 77 + i * 12345;
        \\        bytes(a, b, o);
        \\        halves(c, d, e);
        \\        for (int i = 0; i < 16; i++) {
        \\            int8_t difference = (int8_t)(uint8_t)(a[i] * b[i] - b[15]);
        \\            if (o[i] != (uint8_t)(difference >> (b[i] & 7))) bad = 1;
        \\        }
        \\        for (int i = 0; i < 8; i++) {
        \\            uint16_t picked = picks[i] < 8 ? c[picks[i]] : d[picks[i] - 8];
        \\            if (i == 6) picked = 999;
        \\            if (e[i] != (uint16_t)((uint32_t)picked * d[i])) bad = 1;
        \\        }
        \\    }
        \\    puts(bad ? "wrong" : "ok");
        \\    return 0;
        \\}
        \\
    ;
    try runAarch64Case(source, harness);
}
