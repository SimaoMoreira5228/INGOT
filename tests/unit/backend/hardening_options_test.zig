const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const object = @import("../../../src/emit/mod.zig");
const object_types = @import("../../../src/emit/types.zig");
const jit_mod = @import("../../../src/jit/mod.zig");

const alloc = std.testing.allocator;
const CompileOptions = object_types.CompileOptions;

fn parse(ctx: *ir.Context, source: []const u8) !*ir.Module {
    return text.parseModule(alloc, ctx, source);
}

fn compile(module: *ir.Module, arch: object_types.Arch, options: CompileOptions) !object_types.CompiledModule {
    return object.compileModuleForArch(alloc, module, options, arch);
}

fn freeCompiled(compiled: object_types.CompiledModule) void {
    alloc.free(compiled.text);
    alloc.free(compiled.functions);
    alloc.free(compiled.relocs);
    alloc.free(compiled.data);
    alloc.free(compiled.globals);
    alloc.free(compiled.traps);
    if (compiled.debug_lines.len > 0) alloc.free(compiled.debug_lines);
    if (compiled.source_files.len > 0) {
        for (compiled.source_files) |path| alloc.free(path);
        alloc.free(compiled.source_files);
    }
    const debug_info = @import("../../../src/emit/dwarf/debug_info.zig");
    debug_info.freeDebug(alloc, &compiled.debug);
}

fn functionBytes(compiled: *const object_types.CompiledModule, name: []const u8) ![]const u8 {
    for (compiled.functions) |info| {
        if (std.mem.eql(u8, info.name, name)) {
            const start: usize = info.offset;
            return compiled.text[start .. start + info.size];
        }
    }
    return error.TestUnexpectedResult;
}

fn lookupFunction(comptime Fn: type, jit: *jit_mod.Jit, name: []const u8) !Fn {
    const raw = jit.lookup(name) orelse return error.TestUnexpectedResult;
    return @ptrCast(@alignCast(raw));
}

fn hardeningBase(comptime init_zero: bool, comptime clear_clobbered: bool) CompileOptions {
    return .{ .hardening = .{
        .cet = false,
        .bti = false,
        .pac = false,
        .stack_protector = false,
        .stack_clash = false,
        .init_locals_zero = init_zero,
        .clear_call_clobbered = clear_clobbered,
    } };
}

const option_sources =
    \\func @leaf(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %r = add.i64 %x, %y
    \\  ret %r
    \\}
    \\func @with_alloca(%x: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i64 4, align 8
    \\  %p = ptradd %buf, 8
    \\  store.i64 %p, %x, align 8
    \\  %v = load.i64 %p, align 8
    \\  ret %v
    \\}
    \\
;

const custom_x86_source =
    \\callconv @vm on x86_64 {
    \\  args: rdi rsi
    \\  returns: rax
    \\  preserved: none
    \\  stack: align 16, no red zone
    \\}
    \\func callconv @vm @xcustom(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i8 20000, align 16
    \\  %p = ptradd %buf, 19999
    \\  %v = trunc.i8 %y
    \\  store.i8 %p, %v, align 1
    \\  %l = load.i8 %p, align 1
    \\  %e = zext.i64 %l
    \\  %r = add.i64 %e, %x
    \\  ret %r
    \\}
    \\
;

const custom_aarch64_source =
    \\callconv @avm on aarch64 {
    \\  args: x0 x1
    \\  returns: x0
    \\  preserved: none
    \\  stack: align 16, no red zone
    \\}
    \\func callconv @avm @acustom(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i8 20000, align 16
    \\  %p = ptradd %buf, 19999
    \\  %v = trunc.i8 %y
    \\  store.i8 %p, %v, align 1
    \\  %l = load.i8 %p, align 1
    \\  %e = zext.i64 %l
    \\  %r = add.i64 %e, %x
    \\  ret %r
    \\}
    \\
;

const loop_uninit_source =
    \\func @loop_uninit(%x: i64) -> i64 {
    \\entry:
    \\  br loop(%x)
    \\loop(%n: i64):
    \\  %buf = alloca.i8 13, align 8
    \\  %zero = const.i64 0
    \\  %cond = icmp.eq.i64 %n, %zero
    \\  brif %cond, read(%buf), write(%buf, %n)
    \\write(%wptr: ptr, %wval: i64):
    \\  store.i64 %wptr, %wval, align 8
    \\  %wt = ptradd %wptr, 12
    \\  %wb = trunc.i8 %wval
    \\  store.i8 %wt, %wb, align 1
    \\  br loop(%zero)
    \\read(%rptr: ptr):
    \\  %q = load.i64 %rptr, align 8
    \\  %rt = ptradd %rptr, 12
    \\  %b = load.i8 %rt, align 1
    \\  %be = zext.i64 %b
    \\  %sum = add.i64 %q, %be
    \\  ret %sum
    \\}
    \\
;

test "init locals zero emits alloca clearing with and without custom conventions on every target" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parse(&ctx, option_sources);
    const archs = [_]object_types.Arch{ .x86_64, .aarch64, .riscv64 };
    for (archs) |arch| {
        const off = try compile(module, arch, hardeningBase(false, false));
        defer freeCompiled(off);
        const on = try compile(module, arch, hardeningBase(true, false));
        defer freeCompiled(on);
        try std.testing.expectEqualSlices(u8, try functionBytes(&off, "leaf"), try functionBytes(&on, "leaf"));
        const off_alloca = try functionBytes(&off, "with_alloca");
        const on_alloca = try functionBytes(&on, "with_alloca");
        try std.testing.expect(on_alloca.len > off_alloca.len);
        try std.testing.expect(!std.mem.eql(u8, off_alloca, on_alloca));
    }

    var custom_x86_ctx = try ir.Context.init(alloc);
    defer custom_x86_ctx.deinit();
    const custom_x86 = try parse(&custom_x86_ctx, custom_x86_source);
    const custom_x86_off = try compile(custom_x86, .x86_64, hardeningBase(false, false));
    defer freeCompiled(custom_x86_off);
    const custom_x86_on = try compile(custom_x86, .x86_64, hardeningBase(true, false));
    defer freeCompiled(custom_x86_on);
    try std.testing.expect(custom_x86_on.text.len > custom_x86_off.text.len);
    try std.testing.expect(!std.mem.eql(u8, custom_x86_off.text, custom_x86_on.text));

    var custom_arm_ctx = try ir.Context.init(alloc);
    defer custom_arm_ctx.deinit();
    const custom_arm = try parse(&custom_arm_ctx, custom_aarch64_source);
    const custom_arm_off = try compile(custom_arm, .aarch64, hardeningBase(false, false));
    defer freeCompiled(custom_arm_off);
    const custom_arm_on = try compile(custom_arm, .aarch64, hardeningBase(true, false));
    defer freeCompiled(custom_arm_on);
    try std.testing.expect(custom_arm_on.text.len > custom_arm_off.text.len);
    try std.testing.expect(!std.mem.eql(u8, custom_arm_off.text, custom_arm_on.text));
}

test "init locals zero clears every allocation execution in x86 jit" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parse(&ctx, loop_uninit_source);
    const UnaryFn = *const fn (i64) callconv(.c) i64;
    const cases = [_]struct { options: CompileOptions, expected: i64 }{
        .{ .options = hardeningBase(false, false), .expected = 0x123456F0 },
        .{ .options = hardeningBase(true, false), .expected = 0 },
    };
    for (cases) |case| {
        var jit = jit_mod.Jit.init(alloc);
        defer jit.deinit();
        try jit.addModule(module, case.options);
        const loop_uninit = try lookupFunction(UnaryFn, &jit, "loop_uninit");
        try std.testing.expectEqual(case.expected, loop_uninit(0x12345678));
    }
}

test "clear call clobbered emits return clearing with and without custom conventions on every target" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parse(&ctx, option_sources);
    const archs = [_]object_types.Arch{ .x86_64, .aarch64, .riscv64 };
    for (archs) |arch| {
        const off = try compile(module, arch, hardeningBase(false, false));
        defer freeCompiled(off);
        const on = try compile(module, arch, hardeningBase(false, true));
        defer freeCompiled(on);
        for ([_][]const u8{ "leaf", "with_alloca" }) |name| {
            const off_bytes = try functionBytes(&off, name);
            const on_bytes = try functionBytes(&on, name);
            try std.testing.expect(on_bytes.len > off_bytes.len);
            try std.testing.expect(!std.mem.eql(u8, off_bytes, on_bytes));
        }
    }

    var custom_x86_ctx = try ir.Context.init(alloc);
    defer custom_x86_ctx.deinit();
    const custom_x86 = try parse(&custom_x86_ctx, custom_x86_source);
    const custom_x86_off = try compile(custom_x86, .x86_64, hardeningBase(false, false));
    defer freeCompiled(custom_x86_off);
    const custom_x86_on = try compile(custom_x86, .x86_64, hardeningBase(false, true));
    defer freeCompiled(custom_x86_on);
    try std.testing.expect(custom_x86_on.text.len > custom_x86_off.text.len);
    try std.testing.expect(!std.mem.eql(u8, custom_x86_off.text, custom_x86_on.text));

    var custom_arm_ctx = try ir.Context.init(alloc);
    defer custom_arm_ctx.deinit();
    const custom_arm = try parse(&custom_arm_ctx, custom_aarch64_source);
    const custom_arm_off = try compile(custom_arm, .aarch64, hardeningBase(false, false));
    defer freeCompiled(custom_arm_off);
    const custom_arm_on = try compile(custom_arm, .aarch64, hardeningBase(false, true));
    defer freeCompiled(custom_arm_on);
    try std.testing.expect(custom_arm_on.text.len > custom_arm_off.text.len);
    try std.testing.expect(!std.mem.eql(u8, custom_arm_off.text, custom_arm_on.text));
}

const return_preserve_source =
    \\func @keep_int(%a: i64, %b: i64, %c: i64, %d: i64, %e: i64, %f: i64) -> i64 {
    \\entry:
    \\  %ab = add.i64 %a, %b
    \\  %cd = add.i64 %c, %d
    \\  %ef = add.i64 %e, %f
    \\  %abcd = add.i64 %ab, %cd
    \\  %sum = add.i64 %abcd, %ef
    \\  %seven = const.i64 7
    \\  %result = add.i64 %sum, %seven
    \\  ret %result
    \\}
    \\func @keep_float(%x: f64) -> f64 {
    \\entry:
    \\  %y = fadd.f64 %x, %x
    \\  ret %y
    \\}
    \\
;

test "clear call clobbered preserves integer and float returns in x86 jit" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parse(&ctx, return_preserve_source);
    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, hardeningBase(false, true));
    const keep_int = try lookupFunction(*const fn (i64, i64, i64, i64, i64, i64) callconv(.c) i64, &jit, "keep_int");
    const keep_float = try lookupFunction(*const fn (f64) callconv(.c) f64, &jit, "keep_float");
    try std.testing.expectEqual(@as(i64, 28), keep_int(1, 2, 3, 4, 5, 6));
    try std.testing.expectEqual(@as(f64, 5.0), keep_float(5.0 / 2.0));
}
