const std = @import("std");
const builtin = @import("builtin");
const ir = @import("../../../src/ir/mod.zig");
const types = @import("../../../src/ir/types.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const text = @import("../../../src/ir/text/mod.zig");
const codegen = @import("../../../src/backend/x86_64/mod.zig");
const elf = @import("../../../src/emit/elf/mod.zig");
const jit_mod = @import("../../../src/jit/mod.zig");

const Jit = jit_mod.Jit;
const alloc = std.testing.allocator;

fn lookupFunction(comptime Fn: type, jit: *Jit, name: []const u8) !Fn {
    const raw = jit.lookup(name) orelse return error.TestUnexpectedResult;
    return @ptrCast(@alignCast(raw));
}

const integer_source =
    \\callconv @vm on x86_64 {
    \\  args: r12 r13 r14 r15 rbx
    \\  fp_args: xmm0 xmm1
    \\  returns: rax rdx
    \\  preserved: none
    \\  stack: align 16, no red zone
    \\}
    \\callconv @vm_rdx on x86_64 {
    \\  args: r12 r13 r14 r15 rbx
    \\  returns: rdx rax
    \\  preserved: none
    \\  stack: align 16, no red zone
    \\}
    \\callconv @vm_fp on x86_64 {
    \\  args: r12 r13 r14 r15 rbx
    \\  fp_args: xmm2 xmm3
    \\  returns: xmm1 xmm0
    \\  preserved: none
    \\  stack: align 16, red zone
    \\}
    \\func callconv @vm @vm_add(%a: i64, %b: i64) -> i64 {
    \\  entry:
    \\    %r = add.i64 %a, %b
    \\    ret %r
    \\}
    \\func callconv @vm_rdx @vm_sub_rdx(%a: i64, %b: i64) -> i64 {
    \\  entry:
    \\    %r = sub.i64 %a, %b
    \\    ret %r
    \\}
    \\func callconv @vm @vm_compose(%a: i64, %b: i64) -> i64 {
    \\  entry:
    \\    %x = call.i64 callconv @vm @vm_add(%a, %b)
    \\    %r = call.i64 callconv @vm_rdx @vm_sub_rdx(%x, %a)
    \\    ret %r
    \\}
    \\func callconv @vm_fp @vm_fscale(%x: f64, %scale: f64) -> f64 {
    \\  entry:
    \\    %r = fmul.f64 %x, %scale
    \\    ret %r
    \\}
    \\func callconv @vm_fp @vm_fmix(%x: f64, %y: f64, %k: i64) -> f64 {
    \\  entry:
    \\    %sum = fadd.f64 %x, %y
    \\    %kf = sitofp.f64 %k
    \\    %adj = fadd.f64 %sum, %kf
    \\    %r = call.f64 callconv @vm_fp @vm_fscale(%adj, %x)
    \\    ret %r
    \\}
    \\func @call_vm(%a: i64, %b: i64) -> i64 {
    \\  entry:
    \\    %r = call.i64 callconv @vm @vm_add(%a, %b)
    \\    ret %r
    \\}
    \\func @call_vm_rdx(%a: i64, %b: i64) -> i64 {
    \\  entry:
    \\    %d = add.i64 %a, %b
    \\    %r = call.i64 callconv @vm_rdx @vm_sub_rdx(%a, %b)
    \\    ret %r
    \\}
    \\func @call_vm_compose(%a: i64, %b: i64) -> i64 {
    \\  entry:
    \\    %r = call.i64 callconv @vm @vm_compose(%a, %b)
    \\    ret %r
    \\}
    \\func @call_vm_fp(%x: f64) -> f64 {
    \\  entry:
    \\    %r = call.f64 callconv @vm_fp @vm_fscale(%x, %x)
    \\    ret %r
    \\}
    \\func @call_fmix(%x: f64, %y: f64, %k: i64) -> f64 {
    \\  entry:
    \\    %r = call.f64 callconv @vm_fp @vm_fmix(%x, %y, %k)
    \\    ret %r
    \\}
;

test "jit custom convention arguments and returns" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, integer_source);
    try verifier.verifyModule(alloc, module);

    var jit = Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{});

    const call_vm = try lookupFunction(*const fn (i64, i64) callconv(.c) i64, &jit, "call_vm");
    try std.testing.expectEqual(@as(i64, 42), call_vm(20, 22));
    try std.testing.expectEqual(@as(i64, -13), call_vm(-20, 7));

    const call_vm_rdx = try lookupFunction(*const fn (i64, i64) callconv(.c) i64, &jit, "call_vm_rdx");
    try std.testing.expectEqual(@as(i64, -13), call_vm_rdx(20, 33));

    const call_vm_compose = try lookupFunction(*const fn (i64, i64) callconv(.c) i64, &jit, "call_vm_compose");
    try std.testing.expectEqual(@as(i64, 77), call_vm_compose(11, 77));

    const call_vm_fp = try lookupFunction(*const fn (f64) callconv(.c) f64, &jit, "call_vm_fp");
    try std.testing.expectEqual(@as(f64, 6.25), call_vm_fp(2.5));

    const call_fmix = try lookupFunction(*const fn (f64, f64, i64) callconv(.c) f64, &jit, "call_fmix");
    try std.testing.expectEqual(@as(f64, 12.0), call_fmix(1.5, 2.5, 4));
}

const indirect_source =
    \\callconv @vm on x86_64 {
    \\  args: r12 r13 r14 r15 rbx
    \\  returns: rax
    \\  preserved: none
    \\  stack: align 16, no red zone
    \\}
    \\func callconv @vm @vm_add(%a: i64, %b: i64) -> i64 {
    \\  entry:
    \\    %r = add.i64 %a, %b
    \\    ret %r
    \\}
    \\func callconv @vm @vm_apply(%fn: ptr, %a: i64, %b: i64) -> i64 {
    \\  entry:
    \\    %r = call.i64 callconv @vm %fn(%a, %b)
    \\    ret %r
    \\}
    \\func @call_vm_indirect(%fn: ptr, %a: i64, %b: i64) -> i64 {
    \\  entry:
    \\    %r = call.i64 callconv @vm @vm_apply(%fn, %a, %b)
    \\    ret %r
    \\}
;

test "jit indirect custom convention calls" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, indirect_source);

    var jit = Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{});

    const raw_add = jit.lookup("vm_add") orelse return error.TestUnexpectedResult;
    const caller = try lookupFunction(
        *const fn (?*anyopaque, i64, i64) callconv(.c) i64,
        &jit,
        "call_vm_indirect",
    );
    try std.testing.expectEqual(@as(i64, 42), caller(raw_add, 19, 23));
}

const tail_source =
    \\callconv @vm on x86_64 {
    \\  args: r12 r13 r14 r15 rbx
    \\  returns: rax rdx
    \\  preserved: none
    \\  stack: align 16, no red zone
    \\}
    \\func callconv @vm @vm_sum_tail(%n: i64, %acc: i64) -> i64 {
    \\  entry:
    \\    %zero = const.i64 0
    \\    %done = icmp.sle.i64 %n, %zero
    \\    brif %done, base, step
    \\  base:
    \\    ret %acc
    \\  step:
    \\    %one = const.i64 1
    \\    %n1 = sub.i64 %n, %one
    \\    %acc1 = add.i64 %acc, %n
    \\    %r = call.i64 callconv @vm tail @vm_sum_tail(%n1, %acc1)
    \\    ret %r
    \\}
    \\func callconv @vm @vm_sum_indirect(%self: ptr, %n: i64, %acc: i64) -> i64 {
    \\  entry:
    \\    %zero = const.i64 0
    \\    %done = icmp.sle.i64 %n, %zero
    \\    brif %done, base, step
    \\  base:
    \\    ret %acc
    \\  step:
    \\    %one = const.i64 1
    \\    %n1 = sub.i64 %n, %one
    \\    %acc1 = add.i64 %acc, %n
    \\    %r = call.i64 callconv @vm tail %self(%self, %n1, %acc1)
    \\    ret %r
    \\}
    \\func @call_vm_sum_tail(%n: i64) -> i64 {
    \\  entry:
    \\    %zero = const.i64 0
    \\    %r = call.i64 callconv @vm @vm_sum_tail(%n, %zero)
    \\    ret %r
    \\}
    \\func @call_vm_sum_indirect(%self: ptr, %n: i64) -> i64 {
    \\  entry:
    \\    %zero = const.i64 0
    \\    %r = call.i64 callconv @vm @vm_sum_indirect(%self, %n, %zero)
    \\    ret %r
    \\}
;

test "jit custom convention direct and indirect tail calls" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, tail_source);

    var jit = Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{});

    const sum_tail = try lookupFunction(*const fn (i64) callconv(.c) i64, &jit, "call_vm_sum_tail");
    try std.testing.expectEqual(@as(i64, 0), sum_tail(0));
    try std.testing.expectEqual(@as(i64, 15), sum_tail(5));
    try std.testing.expectEqual(@as(i64, 500000500000), sum_tail(1_000_000));

    const raw = jit.lookup("vm_sum_indirect") orelse return error.TestUnexpectedResult;
    const sum_indirect = try lookupFunction(
        *const fn (?*anyopaque, i64) callconv(.c) i64,
        &jit,
        "call_vm_sum_indirect",
    );
    try std.testing.expectEqual(@as(i64, 500000500000), sum_indirect(raw, 1_000_000));
}

const preserved_source =
    \\callconv @clobber on x86_64 {
    \\  returns: r12
    \\  preserved: none
    \\}
    \\callconv @pres on x86_64 {
    \\  args: r12
    \\  returns: rax
    \\  preserved: rbx r12 r14 r15 xmm8 xmm10
    \\  stack: align 32, no red zone
    \\}
    \\callconv @probe on x86_64 {
    \\  args: r12
    \\  returns: rax
    \\  preserved: none
    \\}
    \\callconv @observe on x86_64 {
    \\  args: r12 r13
    \\  returns: rax
    \\  preserved: none
    \\}
    \\func callconv @clobber @clobber_fn() -> i64 {
    \\  entry:
    \\    %c = const.i64 1337
    \\    ret %c
    \\}
    \\func callconv @pres @pres_compute(%x: i64) -> i64 {
    \\  entry:
    \\    %c = call.i64 callconv @clobber @clobber_fn()
    \\    ret %x
    \\}
    \\func callconv @probe @probe_r12(%x: i64) -> i64 {
    \\  entry:
    \\    ret %x
    \\}
    \\func callconv @observe @observe_r12(%probe: ptr, %value: i64) -> i64 {
    \\  entry:
    \\    %x = call.i64 callconv @pres @pres_compute(%value)
    \\    %seen = call.i64 callconv @probe %probe()
    \\    ret %seen
    \\}
    \\func @call_observe(%probe: ptr, %value: i64) -> i64 {
    \\  entry:
    \\    %r = call.i64 callconv @observe @observe_r12(%probe, %value)
    \\    ret %r
    \\}
    \\func @call_pres(%value: i64) -> i64 {
    \\  entry:
    \\    %r = call.i64 callconv @pres @pres_compute(%value)
    \\    ret %r
    \\}
;

const cross_tail_source =
    \\callconv @vm_c on x86_64 {
    \\  args: rdi
    \\  returns: rax
    \\  preserved: none
    \\}
    \\callconv @vm_cargs on x86_64 {
    \\  args: rax rcx
    \\  returns: rax
    \\  preserved: none
    \\}
    \\func callconv @vm_c @vm_abs_tail(%x: i32) -> i32 {
    \\  entry:
    \\    %r = call.i32 tail @abs(%x)
    \\    ret %r
    \\}
    \\func callconv @vm_cargs @vm_cadd(%a: i64, %b: i64) -> i64 {
    \\  entry:
    \\    %r = add.i64 %a, %b
    \\    ret %r
    \\}
    \\func @call_vm_abs(%x: i32) -> i32 {
    \\  entry:
    \\    %r = call.i32 callconv @vm_c @vm_abs_tail(%x)
    \\    ret %r
    \\}
    \\func @call_tail_custom(%a: i64, %b: i64) -> i64 {
    \\  entry:
    \\    %r = call.i64 callconv @vm_cargs tail @vm_cadd(%a, %b)
    \\    ret %r
    \\}
;

test "jit custom tails across C and custom conventions" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, cross_tail_source);

    var jit = Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{});

    const call_vm_abs = try lookupFunction(*const fn (i32) callconv(.c) i32, &jit, "call_vm_abs");
    try std.testing.expectEqual(@as(i32, 7), call_vm_abs(-7));
    try std.testing.expectEqual(@as(i32, 12), call_vm_abs(12));

    const call_tail_custom = try lookupFunction(*const fn (i64, i64) callconv(.c) i64, &jit, "call_tail_custom");
    try std.testing.expectEqual(@as(i64, 42), call_tail_custom(20, 22));
}

test "jit custom convention preserved registers and stack alignment" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, preserved_source);

    var jit = Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{});

    const call_pres = try lookupFunction(*const fn (i64) callconv(.c) i64, &jit, "call_pres");
    try std.testing.expectEqual(@as(i64, 42), call_pres(42));

    const raw_probe = jit.lookup("probe_r12") orelse return error.TestUnexpectedResult;
    const call_observe = try lookupFunction(
        *const fn (?*anyopaque, i64) callconv(.c) i64,
        &jit,
        "call_observe",
    );
    try std.testing.expectEqual(@as(i64, 42), call_observe(raw_probe, 42));
    try std.testing.expectEqual(@as(i64, -7), call_observe(raw_probe, -7));
}

test "jit rejects missing target convention and preserved tail conflicts" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();

    const arm_only =
        \\callconv @arm_only on aarch64 {
        \\  args: x19 x20
        \\  returns: x0
        \\}
        \\func callconv @arm_only @f(%x: i64) -> i64 {
        \\  entry:
        \\    ret %x
        \\}
    ;
    const mod = try text.parseModule(alloc, &ctx, arm_only);
    try verifier.verifyModule(alloc, mod);
    try std.testing.expectError(error.Unsupported, codegen.compileModule(alloc, mod, .{}));

    var jit = Jit.init(alloc);
    defer jit.deinit();
    try std.testing.expectError(error.Unsupported, jit.addModule(mod, .{}));

    const bad_tail =
        \\callconv @vm_tail on x86_64 {
        \\  args: r12
        \\  returns: rax
        \\  preserved: r12
        \\}
        \\func callconv @vm_tail @loop(%x: i64) -> i64 {
        \\  entry:
        \\    %r = call.i64 callconv @vm_tail tail @loop(%x)
        \\    ret %r
        \\}
    ;
    const tail_mod = try text.parseModule(alloc, &ctx, bad_tail);
    try verifier.verifyModule(alloc, tail_mod);
    try std.testing.expectError(error.Unsupported, codegen.compileModule(alloc, tail_mod, .{}));

    const too_many =
        \\callconv @one on x86_64 {
        \\  args: r12
        \\  returns: rax
        \\}
        \\func callconv @one @f(%a: i64, %b: i64) -> i64 {
        \\  entry:
        \\    %r = add.i64 %a, %b
        \\    ret %r
        \\}
    ;
    const many_mod = try text.parseModule(alloc, &ctx, too_many);
    try verifier.verifyModule(alloc, many_mod);
    try std.testing.expectError(error.Unsupported, codegen.compileModule(alloc, many_mod, .{}));
}

test "ELF custom convention calls link and run with a C harness" {
    if (builtin.os.tag != .linux or builtin.cpu.arch != .x86_64) return error.SkipZigTest;

    const source =
        \\callconv @vm on x86_64 {
        \\  args: r12 r13
        \\  returns: rax
        \\  preserved: none
        \\}
        \\func callconv @vm @vm_add(%a: i64, %b: i64) -> i64 {
        \\  entry:
        \\    %r = add.i64 %a, %b
        \\    ret %r
        \\}
        \\func callconv @vm @vm_inc_tail(%x: i64) -> i64 {
        \\  entry:
        \\    %one = const.i64 1
        \\    %r = call.i64 callconv @vm tail @vm_add(%x, %one)
        \\    ret %r
        \\}
        \\func @call_vm(%a: i64, %b: i64) -> i64 {
        \\  entry:
        \\    %r = call.i64 callconv @vm @vm_add(%a, %b)
        \\    ret %r
        \\}
        \\func @call_inc(%x: i64) -> i64 {
        \\  entry:
        \\    %r = call.i64 callconv @vm @vm_inc_tail(%x)
        \\    ret %r
        \\}
    ;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    const compiled = try codegen.compileModule(alloc, module, .{});
    defer {
        alloc.free(compiled.text);
        alloc.free(compiled.functions);
        alloc.free(compiled.relocs);
        alloc.free(compiled.data);
        alloc.free(compiled.globals);
        alloc.free(compiled.traps);
    }

    try std.testing.expectEqual(@as(usize, 3), compiled.relocs.len);
    var saw_call = false;
    var saw_jump = false;
    for (compiled.relocs) |reloc| {
        switch (reloc.kind) {
            .call32 => saw_call = true,
            .jump32 => saw_jump = true,
            else => {},
        }
    }
    try std.testing.expect(saw_call);
    try std.testing.expect(saw_jump);

    const object_bytes = try elf.emitElf64(
        alloc,
        compiled.text,
        compiled.functions,
        compiled.relocs,
        compiled.data,
        compiled.globals,
        compiled.traps,
    );
    defer alloc.free(object_bytes);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "callconv.o", .data = object_bytes });
    const object_path = try tmp.dir.realPathFileAlloc(io, "callconv.o", alloc);
    defer alloc.free(object_path);

    const harness =
        \\#include <stdlib.h>
        \\long call_vm(long, long);
        \\long call_inc(long);
        \\int main(void) {
        \\    if (call_vm(20, 22) != 42) return 1;
        \\    if (call_inc(41) != 42) return 2;
        \\    return 0;
        \\}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "harness.c", .data = harness });
    const harness_path = try tmp.dir.realPathFileAlloc(io, "harness.c", alloc);
    defer alloc.free(harness_path);
    const exe_path = try std.fmt.allocPrint(alloc, "{s}.exe", .{object_path});
    defer alloc.free(exe_path);

    const link = try std.process.run(alloc, io, .{
        .argv = &.{ "gcc", "-no-pie", "-Wl,-z,noexecstack", object_path, harness_path, "-o", exe_path },
    });
    defer alloc.free(link.stdout);
    defer alloc.free(link.stderr);
    if (!link.term.success()) {
        std.debug.print("gcc failed: {s}\n", .{link.stderr});
        return error.TestUnexpectedResult;
    }

    const run = try std.process.run(alloc, io, .{ .argv = &.{exe_path} });
    defer alloc.free(run.stdout);
    defer alloc.free(run.stderr);
    if (!run.term.success()) {
        std.debug.print("harness failed: {s}\n", .{run.stderr});
        return error.TestUnexpectedResult;
    }
}

const pressure_source =
    \\callconv @hop on x86_64 {
    \\  args: rbx r12 r11 r13
    \\  returns: r14
    \\  preserved: r15 rsi
    \\  stack: align 16, no red zone
    \\}
    \\func callconv @hop @hop_even(%n: i64, %acc: i64, %next: ptr, %self: ptr) -> i64 {
    \\  entry:
    \\    %zero = const.i64 0
    \\    %done = icmp.sle.i64 %n, %zero
    \\    brif %done, base, step
    \\  base:
    \\    ret %acc
    \\  step:
    \\    %one = const.i64 1
    \\    %n1 = sub.i64 %n, %one
    \\    %acc1 = add.i64 %acc, %n
    \\    %r = call.i64 callconv @hop tail %next(%n1, %acc1, %self, %next)
    \\    ret %r
    \\}
    \\func @hop_sum(%n: i64, %a: ptr, %b: ptr) -> i64 {
    \\  entry:
    \\    %zero = const.i64 0
    \\    %x = add.i64 %n, %n
    \\    %y = mul.i64 %n, %n
    \\    %r = call.i64 callconv @hop %a(%n, %zero, %b, %a)
    \\    %s = add.i64 %r, %x
    \\    %t = add.i64 %s, %y
    \\    ret %t
    \\}
;

test "jit mutual indirect custom tail calls keep live values" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, pressure_source);

    var jit = Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = 2 });

    const even = jit.lookup("hop_even") orelse return error.TestUnexpectedResult;
    const sum = try lookupFunction(
        *const fn (i64, ?*anyopaque, ?*anyopaque) callconv(.c) i64,
        &jit,
        "hop_sum",
    );

    const n: i64 = 1_000_000;
    try std.testing.expectEqual(@divExact(n * (n + 1), 2) + 2 * n + n * n, sum(n, even, even));
}

test "jit calls pass the arguments that do not fit in registers on the stack" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;

    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const source =
        \\func @sum(%a: i64, %b: i64, %c: i64, %d: i64, %e: i64, %f: i64, %g: i64, %h: i32) -> i64 {
        \\entry:
        \\  %k = const.i64 10
        \\  %wide = sext.i64 %h
        \\  %hi = mul.i64 %g, %k
        \\  %r = add.i64 %hi, %wide
        \\  ret %r
        \\}
        \\func @call_sum(%x: i64) -> i64 {
        \\entry:
        \\  %seven = const.i64 7
        \\  %last = const.i32 -3
        \\  %r = call.i64 @sum(%x, %x, %x, %x, %x, %x, %seven, %last)
        \\  %s = add.i64 %r, %x
        \\  ret %s
        \\}
    ;
    const module = try text.parseModule(std.testing.allocator, &ctx, source);
    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = 2 });
    const entry: *const fn (i64) callconv(.c) i64 = @ptrCast(@alignCast(jit.lookup("call_sum").?));
    try std.testing.expectEqual(@as(i64, 167), entry(100));
}

test "jit returns integers and floats together in their own registers" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;

    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const source =
        \\func @make(%a: f64, %b: i64) -> (f64, i64) {
        \\entry:
        \\  ret %a, %b
        \\}
        \\func @forward(%a: f64, %b: i64) -> (f64, i64) {
        \\entry:
        \\  %x, %y = call.(f64, i64) @make(%a, %b)
        \\  ret %x, %y
        \\}
    ;
    const module = try text.parseModule(std.testing.allocator, &ctx, source);
    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = 2, .hardening = .{ .clear_call_clobbered = true } });
    const Pair = extern struct { a: f64, b: i64 };
    const entry: *const fn (f64, i64) callconv(.c) Pair = @ptrCast(@alignCast(jit.lookup("forward").?));
    const pair = entry(2.5, 41);
    try std.testing.expectEqual(@as(f64, 2.5), pair.a);
    try std.testing.expectEqual(@as(i64, 41), pair.b);
}

test "jit returns two float pairs in the two vector registers" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;

    const source =
        \\func @make(%a: v2xf32, %b: v2xf32) -> (v2xf32, v2xf32) {
        \\entry:
        \\  ret %a, %b
        \\}
        \\func @swap(%a: v2xf32, %b: v2xf32) -> (v2xf32, v2xf32) {
        \\entry:
        \\  %x, %y = call.(v2xf32, v2xf32) @make(%a, %b)
        \\  ret %y, %x
        \\}
    ;
    const Pair = extern struct { a: f64, b: f64 };
    for ([_]u8{ 0, 2 }) |level| {
        var ctx = try ir.Context.init(std.testing.allocator);
        defer ctx.deinit();
        const module = try text.parseModule(std.testing.allocator, &ctx, source);
        var jit = Jit.init(std.testing.allocator);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = level });

        const entry: *const fn (f64, f64) callconv(.c) Pair = @ptrCast(@alignCast(jit.lookup("swap").?));
        const pair = entry(2.5, -41);
        try std.testing.expectEqual(@as(f64, -41), pair.a);
        try std.testing.expectEqual(@as(f64, 2.5), pair.b);
    }
}
