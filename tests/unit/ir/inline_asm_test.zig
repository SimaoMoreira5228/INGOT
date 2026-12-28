const std = @import("std");
const builtin = @import("builtin");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const binary = @import("../../../src/ir/binary/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const Jit = @import("../../../src/jit/mod.zig").Jit;
const check = @import("../../../src/emit/mod.zig").inline_asm_check.check;

const alloc = std.testing.allocator;

const source =
    \\module @m {
    \\func @add(%x: i32, %y: i32) -> i32 {
    \\entry:
    \\  %r = asm "# copy; hlt\n\tmovl %1, %0 # not a statement; hlt\n\tnop" out("=r" i32) in("r" %y)
    \\  %s = add.i32 %r, %x
    \\  ret %s
    \\}
    \\func @pick(%i: i32, %limit: i32, %a: i64, %b: i64) -> i64 {
    \\entry:
    \\  %r = asm "cmp %1, %2\ncmova %3, %0" out("=r" i64) in("r" %i, "r" %limit, "r" %b, "0" %a)
    \\  ret %r
    \\}
    \\func @vendor() -> i32 {
    \\entry:
    \\  %zero = const.i32 0
    \\  %r = asm "cpuid" out("=a" i32, "=b" i32, "=c" i32, "=d" i32) in("0" %zero, "2" %zero)
    \\  %b = extract.1 %r
    \\  %c = extract.2 %r
    \\  %d = extract.3 %r
    \\  %bc = xor.i32 %b, %c
    \\  %v = xor.i32 %bc, %d
    \\  ret %v
    \\}
    \\func @saved_vendor() -> i32 {
    \\entry:
    \\  %zero = const.i32 0
    \\  %r = asm "pushq %%rbx\ncpuid\nmovq %%rbx, %%rsi\npopq %%rbx" out("=S" i32) in("a" %zero, "c" %zero) clobber("rax", "rcx", "rdx")
    \\  ret %r
    \\}
    \\func @enabled_states() -> i32 {
    \\entry:
    \\  %zero = const.i32 0
    \\  %r = asm ".byte 0x0f, 0x01, 208" out("=a" i32, "=d" i32) in("c" %zero)
    \\  %low = extract.0 %r
    \\  ret %low
    \\}
    \\func @kept(%a: i64, %b: i64, %c: i64, %d: i64, %e: i64, %f: i64) -> i64 {
    \\entry:
    \\  %p = add.i64 %a, %b
    \\  %q = add.i64 %c, %d
    \\  %s = add.i64 %e, %f
    \\  %m = asm "movq %1, %0\npause" out("=r" i64) in("0" %p) clobber("rbx", "rcx", "rdx", "rsi", "rdi", "r8", "r12", "cc", "memory")
    \\  asm ".p2align 4"
    \\  %t = mul.i64 %a, %c
    \\  %u = add.i64 %m, %q
    \\  %v = add.i64 %u, %s
    \\  %w = add.i64 %v, %t
    \\  %z = add.i64 %w, %f
    \\  ret %z
    \\}
    \\func @hidden(%x: i64) -> i64 {
    \\entry:
    \\  %k = const.i64 5
    \\  %r = asm "" out("=r" i64, "=r" i64) in("0" %x, "1" %k)
    \\  %a = extract.0 %r
    \\  %b = extract.1 %r
    \\  %s = add.i64 %a, %b
    \\  ret %s
    \\}
    \\func @memory(%p: ptr, %v: i64) -> i64 {
    \\entry:
    \\  %old = asm "movq (%1), %0; addq %2, (%1); lock; addq $1, (%1); incq (%1)" out("=&r" i64) in("r" %p, "r" %v)
    \\  %k = const.i64 3
    \\  %r = asm "lock; xaddq %0, %1; bswapq %0; bswap %0; shl %%cl, %0; lea -2(%0,%0,2), %0; sete %b0" out("=r" i64) in("m" %p, "c" %k, "0" %v)
    \\  %s = add.i64 %old, %r
    \\  ret %s
    \\}
    \\}
;

fn countOp(func: *ir.Function, op: ir.Op) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            if (value.op == op) count += 1;
        }
    }
    return count;
}

test "inline assembly survives the text and binary formats" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    try verifier.verifyModule(alloc, module);
    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);

    const bytes = try binary.encodeModule(alloc, module);
    defer alloc.free(bytes);
    var other = try ir.Context.init(alloc);
    defer other.deinit();
    const decoded = try binary.decodeModule(alloc, &other, bytes);
    const reprinted = try text.printModule(alloc, decoded);
    defer alloc.free(reprinted);
    try std.testing.expectEqualStrings(printed, reprinted);
}

test "inline assembly gets its registers and leaves live values alone" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;

    for (0..3) |level| {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        var jit = Jit.init(alloc);
        defer jit.deinit();
        try jit.addModule(try text.parseModule(alloc, &ctx, source), .{ .opt_level = @intCast(level) });

        const add: *const fn (i32, i32) callconv(.c) i32 = @ptrCast(@alignCast(jit.lookup("add").?));
        try std.testing.expectEqual(@as(i32, 12), add(5, 7));

        const Pick = *const fn (i32, i32, i64, i64) callconv(.c) i64;
        const pick: Pick = @ptrCast(@alignCast(jit.lookup("pick").?));
        try std.testing.expectEqual(@as(i64, 10), pick(5, 3, 10, 20));
        try std.testing.expectEqual(@as(i64, 20), pick(3, 5, 10, 20));

        const vendor: *const fn () callconv(.c) i32 = @ptrCast(@alignCast(jit.lookup("vendor").?));
        try std.testing.expect(vendor() != 0);
        const saved: *const fn () callconv(.c) i32 = @ptrCast(@alignCast(jit.lookup("saved_vendor").?));
        try std.testing.expect(saved() != 0);

        const states: *const fn () callconv(.c) i32 = @ptrCast(@alignCast(jit.lookup("enabled_states").?));
        try std.testing.expectEqual(@as(i32, 1), states() & 1);

        const Kept = *const fn (i64, i64, i64, i64, i64, i64) callconv(.c) i64;
        const kept: Kept = @ptrCast(@alignCast(jit.lookup("kept").?));
        try std.testing.expectEqual(@as(i64, 30), kept(1, 2, 3, 4, 5, 6) - 0);

        const hidden: *const fn (i64) callconv(.c) i64 = @ptrCast(@alignCast(jit.lookup("hidden").?));
        try std.testing.expectEqual(@as(i64, 8), hidden(3));

        var cell: i64 = 40;
        const memory: *const fn (*i64, i64) callconv(.c) i64 = @ptrCast(@alignCast(jit.lookup("memory").?));
        const result = memory(&cell, 5);
        try std.testing.expectEqual(@as(i64, 52), cell);
        // NOTE: `xaddq` leaves 47, which is shifted by 3 and tripled less 2, then `sete` clears the low byte.
        try std.testing.expectEqual(@as(i64, 40 + ((47 << 3) * 3 - 2 & ~@as(i64, 0xff))), result);
    }
}

test "a blank template keeps the optimizer from seeing through it" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    try @import("../../../src/opt/mod.zig").optimizeModule(alloc, module, 3);
    try verifier.verifyModule(alloc, module);
    const hidden = module.findFunction("hidden").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(hidden, .asm_));
    try std.testing.expectEqual(@as(usize, 1), countOp(hidden, .add));
}

test "a statement the backend cannot assemble is named before compiling" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    try std.testing.expectEqual(null, try check(alloc, module, .x86_64));

    var refused_ctx = try ir.Context.init(alloc);
    defer refused_ctx.deinit();
    const unlocked = try text.parseModule(alloc, &refused_ctx,
        \\module @m {
        \\func @f(%p: ptr, %v: i32) -> i32 {
        \\entry:
        \\  %r = asm "xaddl %0, %1" out("=r" i32) in("m" %p, "0" %v)
        \\  ret %r
        \\}
        \\}
    );
    const unknown = (try check(alloc, unlocked, .x86_64)).?;
    try std.testing.expect(std.mem.indexOf(u8, unknown.message(), "xaddl %0, %1") != null);

    const problem = (try check(alloc, module, .aarch64)).?;
    try std.testing.expectEqualStrings("add", problem.function);
    try std.testing.expect(std.mem.indexOf(u8, problem.message(), "only supported on x86-64") != null);
}
