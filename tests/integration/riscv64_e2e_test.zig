const std = @import("std");
const ir = @import("../../src/ir/mod.zig");
const text = @import("../../src/ir/text/mod.zig");
const object = @import("../../src/emit/mod.zig");

const abi_ir = @embedFile("../fixtures/riscv64_e2e/abi.ig");
const abi_harness = @embedFile("../fixtures/riscv64_e2e/abi_harness.c");
const int_ir = @embedFile("../fixtures/riscv64_e2e/int.ig");
const int_harness = @embedFile("../fixtures/riscv64_e2e/int_harness.c");
const float_ir = @embedFile("../fixtures/riscv64_e2e/float.ig");
const float_harness = @embedFile("../fixtures/riscv64_e2e/float_harness.c");
const mir_ir = @embedFile("../fixtures/riscv64_e2e/mir.ig");
const mir_harness = @embedFile("../fixtures/riscv64_e2e/mir_harness.c");
const gc_barrier_ir = @embedFile("../fixtures/riscv64_e2e/gc_barrier.ig");
const gc_barrier_harness = @embedFile("../fixtures/riscv64_e2e/gc_barrier_harness.c");
const hardening_ir = @embedFile("../fixtures/riscv64_e2e/hardening.ig");
const hardening_harness = @embedFile("../fixtures/riscv64_e2e/hardening_harness.c");

const legalize_ir = @embedFile("../fixtures/riscv64_e2e/legalize.ig");
const legalize_harness = @embedFile("../fixtures/riscv64_e2e/legalize_harness.c");
const atomics_ir = @embedFile("../fixtures/atomics/atomics.ig");
const atomics_harness = @embedFile("../fixtures/atomics/atomics_harness.c");
const idiom_ir = @embedFile("../fixtures/idioms/idiom.ig");
const idiom_harness = @embedFile("../fixtures/idioms/idiom_harness.c");
const callconv_ir = @embedFile("../fixtures/riscv64_e2e/callconv.ig");
const callconv_harness = @embedFile("../fixtures/riscv64_e2e/callconv_harness.c");
const tail_ir = @embedFile("../fixtures/riscv64_e2e/tail.ig");
const tail_harness = @embedFile("../fixtures/riscv64_e2e/tail_harness.c");

fn toolAvailable(io: std.Io, argv: []const []const u8) !bool {
    const result = std.process.run(std.testing.allocator, io, .{ .argv = argv }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    return result.term.success();
}

fn runRiscv64Case(ir_source: []const u8, harness_source: []const u8, opt_level: u8) !void {
    return runRiscv64CaseOptions(ir_source, harness_source, .{ .opt_level = opt_level });
}

fn runRiscv64CaseOptions(
    ir_source: []const u8,
    harness_source: []const u8,
    options: object.CompileOptions,
) !void {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    if (!try toolAvailable(io, &.{ "zig", "version" })) return error.SkipZigTest;
    if (!try toolAvailable(io, &.{ "qemu-riscv64", "--version" })) return error.SkipZigTest;

    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, ir_source);

    const object_bytes = try object.emitObjectBytesForArch(alloc, module, options, .riscv64);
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
            "riscv64-linux-musl",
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
        std.debug.print("riscv64 link failed: {s}\n", .{link.stderr});
        return error.TestUnexpectedResult;
    }

    const run = try std.process.run(alloc, io, .{
        .argv = &.{ "qemu-riscv64", exe_path },
    });
    defer alloc.free(run.stdout);
    defer alloc.free(run.stderr);
    if (!run.term.success()) {
        std.debug.print("riscv64 run failed: stdout={s} stderr={s}\n", .{ run.stdout, run.stderr });
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualStrings("ok\n", run.stdout);
}

test "riscv64 integer, memory, calls, globals, and control flow run under qemu" {
    try runRiscv64Case(int_ir, int_harness, 0);
}

test "riscv64 float arithmetic, NaN comparisons, conversions, and mixed args run under qemu" {
    try runRiscv64Case(float_ir, float_harness, 0);
}

test "riscv64 register pressure, callee-saved registers, indirect calls, and narrow widths run under qemu" {
    try runRiscv64Case(mir_ir, mir_harness, 0);
}

test "riscv64 optimized integer and float cases run under qemu" {
    try runRiscv64Case(int_ir, int_harness, 1);
    try runRiscv64Case(float_ir, float_harness, 1);
}

test "riscv64 gc barriers and derived root maps run under qemu" {
    try runRiscv64Case(gc_barrier_ir, gc_barrier_harness, 0);
}

test "riscv64 zero locals and call-clobbered clearing run under qemu" {
    try runRiscv64CaseOptions(hardening_ir, hardening_harness, .{ .hardening = .{
        .init_locals_zero = true,
        .clear_call_clobbered = true,
    } });
}

test "riscv64 C calls extend 32-bit arguments and pass pointer structs in integer registers under qemu" {
    try runRiscv64Case(abi_ir, abi_harness, 0);
    try runRiscv64Case(abi_ir, abi_harness, 2);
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

test "riscv64 rotate lowering runs under qemu" {
    try runRiscv64CaseOptions(rotate_ir, rotate_harness, .{ .opt_level = 2 });
}

test "riscv64 legalization, wide returns, checked traps and conversions run under qemu" {
    try runRiscv64Case(legalize_ir, legalize_harness, 0);
    try runRiscv64Case(legalize_ir, legalize_harness, 2);
}

test "riscv64 atomic operations run under qemu" {
    try runRiscv64Case(atomics_ir, atomics_harness, 0);
    try runRiscv64Case(atomics_ir, atomics_harness, 2);
}

test "riscv64 memory and bit idioms run under qemu" {
    try runRiscv64Case(idiom_ir, idiom_harness, 2);
}

test "riscv64 custom conventions and tail calls run under qemu" {
    try runRiscv64Case(callconv_ir, callconv_harness, 0);
    try runRiscv64Case(callconv_ir, callconv_harness, 2);
    try runRiscv64Case(tail_ir, tail_harness, 0);
    try runRiscv64Case(tail_ir, tail_harness, 2);
}

fn farSpillSource(alloc: std.mem.Allocator, count: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    try out.appendSlice(alloc,
        \\func @opaque(%x: i64) -> i64 {
        \\entry:
        \\  ret %x
        \\}
        \\func @far(%a: i64) -> i64 {
        \\entry:
        \\
    );
    for (0..count) |index| {
        try out.print(alloc, "  %k{d} = const.i64 {d}\n", .{ index, index + 1 });
        try out.print(alloc, "  %v{d} = add.i64 %a, %k{d}\n", .{ index, index });
    }
    try out.appendSlice(alloc, "  %s0 = call.i64 @opaque(%a)\n");
    for (0..count) |index| {
        try out.print(alloc, "  check.bounds %a, %v{d}, trap 1\n", .{index});
        try out.print(alloc, "  %s{d} = add.i64 %s{d}, %v{d}\n", .{ index + 1, index, index });
    }
    try out.print(alloc, "  ret %s{d}\n}}\n", .{count});
    return out.toOwnedSlice(alloc);
}

test "riscv64 spills far from the stack pointer keep other operands intact under qemu" {
    const source = try farSpillSource(std.testing.allocator, 330);
    defer std.testing.allocator.free(source);
    const harness =
        \\#include <stdio.h>
        \\long far(long);
        \\int main(void) {
        \\    volatile long a = 5;
        \\    puts(far(a) == 56270 ? "ok" : "wrong");
        \\    return 0;
        \\}
        \\
    ;
    try runRiscv64Case(source, harness, 0);
}
