const std = @import("std");
const builtin = @import("builtin");
const ir = @import("../../src/ir/mod.zig");
const text = @import("../../src/ir/text/mod.zig");
const object = @import("../../src/emit/mod.zig");

const body_ir = @embedFile("../fixtures/frame_pointer/chain.ig");
const harness = @embedFile("../fixtures/frame_pointer/chain_harness.c");

const x86_64_conventions =
    \\callconv @wide on x86_64 {
    \\  args: rdi rsi
    \\  returns: rax
    \\  preserved: rbx r12
    \\  stack: align 64, no red zone
    \\}
    \\callconv @loose on x86_64 {
    \\  args: rdi rsi
    \\  returns: rax
    \\  preserved: none
    \\  stack: align 16, no red zone
    \\}
    \\
;

const aarch64_conventions =
    \\callconv @wide on aarch64 {
    \\  args: x0 x1
    \\  returns: x0
    \\  preserved: x19 x20
    \\  stack: align 64, no red zone
    \\}
    \\callconv @loose on aarch64 {
    \\  args: x0 x1
    \\  returns: x0
    \\  preserved: none
    \\  stack: align 16, no red zone
    \\}
    \\
;

const riscv64_conventions =
    \\callconv @wide on riscv64 {
    \\  args: a0 a1
    \\  returns: a0
    \\  preserved: s1 s2
    \\  stack: align 64, no red zone
    \\}
    \\callconv @loose on riscv64 {
    \\  args: a0 a1
    \\  returns: a0
    \\  preserved: none
    \\  stack: align 16, no red zone
    \\}
    \\
;

const dynamic_caller =
    \\func @fp_dyn_custom(%x: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i64 %x, align 8
    \\  store.i64 %buf, %x
    \\  %r = call.i64 callconv @wide @fp_wide(%x, %x)
    \\  %l = call.i64 callconv @loose @fp_loose(%r, %x)
    \\  %v = load.i64 %buf
    \\  %s = add.i64 %l, %v
    \\  ret %s
    \\}
    \\
;

// NOTE: AArch64 does not lower a dynamic frame in a function that calls a custom convention.
const fixed_caller =
    \\func @fp_dyn_custom(%x: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i64 4, align 8
    \\  store.i64 %buf, %x
    \\  %r = call.i64 callconv @wide @fp_wide(%x, %x)
    \\  %l = call.i64 callconv @loose @fp_loose(%r, %x)
    \\  %v = load.i64 %buf
    \\  %s = add.i64 %l, %v
    \\  ret %s
    \\}
    \\
;

const Target = struct {
    arch: object.Arch,
    conventions: []const u8,
    caller: []const u8 = dynamic_caller,
    triple: []const u8,
    emulator: ?[]const u8,
};

fn toolAvailable(io: std.Io, argv: []const []const u8) !bool {
    const result = std.process.run(std.testing.allocator, io, .{ .argv = argv }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    return result.term.success();
}

fn runChain(target: Target, opt_level: u8) !void {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    if (!try toolAvailable(io, &.{ "zig", "version" })) return error.SkipZigTest;
    if (target.emulator) |emulator| {
        if (!try toolAvailable(io, &.{ emulator, "--version" })) return error.SkipZigTest;
    }

    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const source = try std.mem.concat(alloc, u8, &.{ target.conventions, body_ir, target.caller });
    defer alloc.free(source);
    const module = try text.parseModule(alloc, &ctx, source);

    const object_bytes = try object.emitObjectBytesForArch(alloc, module, .{
        .opt_level = opt_level,
        .hardening = .{ .keep_frame_pointer = true },
    }, target.arch);
    defer alloc.free(object_bytes);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "case.o", .data = object_bytes });
    try tmp.dir.writeFile(io, .{ .sub_path = "harness.c", .data = harness });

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
            target.triple,
            "-static",
            "-O1",
            "-fno-omit-frame-pointer",
            "-fno-optimize-sibling-calls",
            harness_path,
            object_path,
            "-o",
            exe_path,
        },
    });
    defer alloc.free(link.stdout);
    defer alloc.free(link.stderr);
    if (!link.term.success()) {
        std.debug.print("link failed: {s}\n", .{link.stderr});
        return error.TestUnexpectedResult;
    }

    const argv: []const []const u8 = if (target.emulator) |emulator| &.{ emulator, exe_path } else &.{exe_path};
    const run = try std.process.run(alloc, io, .{ .argv = argv });
    defer alloc.free(run.stdout);
    defer alloc.free(run.stderr);
    if (!run.term.success()) {
        std.debug.print("run failed: stdout={s} stderr={s}\n", .{ run.stdout, run.stderr });
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualStrings("ok\n", run.stdout);
}

test "x86_64 kept frame pointers form a walkable chain" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag != .linux) return error.SkipZigTest;

    const target = Target{
        .arch = .x86_64,
        .conventions = x86_64_conventions,
        .triple = "x86_64-linux-musl",
        .emulator = null,
    };
    try runChain(target, 0);
    try runChain(target, 2);
}

test "aarch64 kept frame pointers form a walkable chain under qemu" {
    const target = Target{
        .arch = .aarch64,
        .conventions = aarch64_conventions,
        .caller = fixed_caller,
        .triple = "aarch64-linux-musl",
        .emulator = "qemu-aarch64",
    };
    try runChain(target, 0);
    try runChain(target, 2);
}

test "riscv64 kept frame pointers form a walkable chain under qemu" {
    const target = Target{
        .arch = .riscv64,
        .conventions = riscv64_conventions,
        .triple = "riscv64-linux-musl",
        .emulator = "qemu-riscv64",
    };
    try runChain(target, 0);
    try runChain(target, 2);
}
