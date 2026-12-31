const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const object = @import("../../../src/emit/mod.zig");
const object_types = @import("../../../src/emit/types.zig");
const jit_mod = @import("../../../src/jit/mod.zig");
const x86_codegen = @import("../../../src/backend/x86_64/mod.zig");

const alloc = std.testing.allocator;
const HardeningOptions = object_types.HardeningOptions;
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

fn functionInfo(compiled: *const object_types.CompiledModule, name: []const u8) !*const object_types.FunctionInfo {
    for (compiled.functions) |*info| {
        if (std.mem.eql(u8, info.name, name)) return info;
    }
    return error.TestUnexpectedResult;
}

fn functionBytes(compiled: *const object_types.CompiledModule, name: []const u8) ![]const u8 {
    const info = try functionInfo(compiled, name);
    const start: usize = info.offset;
    return compiled.text[start .. start + info.size];
}

fn lookupFunction(comptime Fn: type, jit: *jit_mod.Jit, name: []const u8) !Fn {
    const raw = jit.lookup(name) orelse return error.TestUnexpectedResult;
    return @ptrCast(@alignCast(raw));
}

const simple_source =
    \\func @leaf(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %r = add.i64 %x, %y
    \\  ret %r
    \\}
    \\func @shrunk(%x: i64) -> i64 {
    \\entry:
    \\  %zero = const.i64 0
    \\  %cond = icmp.eq.i64 %x, %zero
    \\  brif %cond, fast, slow
    \\fast:
    \\  %answer = const.i64 42
    \\  ret %answer
    \\slow:
    \\  %buf = alloca.i64 4, align 8
    \\  %eight = const.i64 8
    \\  %off = and.i64 %x, %eight
    \\  %p = ptradd %buf, %off
    \\  store.i64 %p, %x, align 8
    \\  %v = load.i64 %p, align 8
    \\  ret %v
    \\}
    \\func @with_alloca(%x: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i64 4, align 8
    \\  %eight = const.i64 8
    \\  %off = and.i64 %x, %eight
    \\  %p = ptradd %buf, %off
    \\  store.i64 %p, %x, align 8
    \\  %v = load.i64 %p, align 8
    \\  ret %v
    \\}
    \\func @fixed(%x: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i64 4, align 8
    \\  %p = ptradd %buf, 24
    \\  store.i64 %p, %x, align 8
    \\  %v = load.i64 %p, align 8
    \\  ret %v
    \\}
    \\
;

test "hardening options default on and parse CLI flags" {
    const defaults = CompileOptions{};
    try std.testing.expect(defaults.hardening.cet);
    try std.testing.expect(defaults.hardening.bti);
    try std.testing.expect(defaults.hardening.pac);
    try std.testing.expect(defaults.hardening.stack_protector);
    try std.testing.expect(defaults.hardening.stack_clash);
    try std.testing.expect(!defaults.hardening.init_locals_zero);
    try std.testing.expect(!defaults.hardening.clear_call_clobbered);

    var options = HardeningOptions{};
    try std.testing.expect(options.applyFlag("--no-cet"));
    try std.testing.expect(!options.cet);
    try std.testing.expect(options.bti and options.pac and options.stack_protector and options.stack_clash);
    try std.testing.expect(options.applyFlag("--no-bti"));
    try std.testing.expect(!options.bti and !options.cet);
    try std.testing.expect(options.applyFlag("--no-pac"));
    try std.testing.expect(!options.pac);
    try std.testing.expect(options.applyFlag("--no-stack-protector"));
    try std.testing.expect(!options.stack_protector);
    try std.testing.expect(options.applyFlag("--no-stack-clash"));
    try std.testing.expect(!options.stack_clash);
    try std.testing.expect(options.applyFlag("--init-locals=zero"));
    try std.testing.expect(options.init_locals_zero);
    try std.testing.expect(options.applyFlag("--clear-call-clobbered"));
    try std.testing.expect(options.clear_call_clobbered);

    var all_off = HardeningOptions{};
    try std.testing.expect(all_off.applyFlag("--no-hardening"));
    try std.testing.expect(!all_off.cet and !all_off.bti and !all_off.pac);
    try std.testing.expect(!all_off.stack_protector and !all_off.stack_clash);
    try std.testing.expect(!all_off.init_locals_zero and !all_off.clear_call_clobbered);
    try std.testing.expect(!all_off.applyFlag("--unknown"));
    var cleared = HardeningOptions{};
    try std.testing.expect(cleared.applyFlag("--init-locals=zero"));
    try std.testing.expect(cleared.applyFlag("--clear-call-clobbered"));
    try std.testing.expect(cleared.applyFlag("--no-hardening"));
    try std.testing.expect(!cleared.init_locals_zero and !cleared.clear_call_clobbered);
}

test "x86 cet emits endbr64 at every entry including shrink-wrapped and custom convention paths" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const source =
        \\callconv @vm on x86_64 {
        \\  args: rdi rsi
        \\  returns: rax
        \\  preserved: none
        \\  stack: align 16, no red zone
        \\}
        \\func @leaf(%x: i64) -> i64 {
        \\entry:
        \\  ret %x
        \\}
        \\func @shrunk(%x: i64) -> i64 {
        \\entry:
        \\  %zero = const.i64 0
        \\  %cond = icmp.eq.i64 %x, %zero
        \\  brif %cond, fast, slow
        \\fast:
        \\  %answer = const.i64 42
        \\  ret %answer
        \\slow:
        \\  %buf = alloca.i64 4, align 8
        \\  %p = ptradd %buf, 8
        \\  store.i64 %p, %x, align 8
        \\  %v = load.i64 %p, align 8
        \\  ret %v
        \\}
        \\func callconv @vm @custom_fn(%x: i64, %y: i64) -> i64 {
        \\entry:
        \\  %r = add.i64 %x, %y
        \\  ret %r
        \\}
        \\
    ;
    const module = try parse(&ctx, source);
    const enabled_opts = CompileOptions{ .hardening = .{
        .stack_protector = false,
        .stack_clash = false,
    } };
    const disabled_opts = CompileOptions{ .hardening = .{
        .cet = false,
        .stack_protector = false,
        .stack_clash = false,
    } };
    const enabled = try compile(module, .x86_64, enabled_opts);
    defer freeCompiled(enabled);
    const disabled = try compile(module, .x86_64, disabled_opts);
    defer freeCompiled(disabled);

    for (enabled.functions) |info| {
        try std.testing.expectEqual(@as(u32, 0), info.offset % 16);
        const bytes = enabled.text[info.offset..][0..info.size];
        try std.testing.expectEqualSlices(u8, &.{ 0xF3, 0x0F, 0x1E, 0xFA }, bytes[0..4]);
    }
    for (disabled.functions) |info| {
        const bytes = disabled.text[info.offset..][0..info.size];
        try std.testing.expect(!std.mem.eql(u8, &.{ 0xF3, 0x0F, 0x1E, 0xFA }, bytes[0..4]));
    }
}

test "aarch64 bti and pac emit entry and return hardening with and without custom conventions" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const source =
        \\callconv @vm on aarch64 {
        \\  args: x0 x1
        \\  returns: x0
        \\  preserved: none
        \\  stack: align 16, no red zone
        \\}
        \\func @leaf(%x: i64) -> i64 {
        \\entry:
        \\  ret %x
        \\}
        \\func @shrunk(%x: i64) -> i64 {
        \\entry:
        \\  %zero = const.i64 0
        \\  %cond = icmp.eq.i64 %x, %zero
        \\  brif %cond, fast, slow
        \\fast:
        \\  %answer = const.i64 42
        \\  ret %answer
        \\slow:
        \\  %buf = alloca.i64 4, align 8
        \\  %p = ptradd %buf, 8
        \\  store.i64 %p, %x, align 8
        \\  %v = load.i64 %p, align 8
        \\  ret %v
        \\}
        \\func callconv @vm @custom_fn(%x: i64, %y: i64) -> i64 {
        \\entry:
        \\  %r = add.i64 %x, %y
        \\  ret %r
        \\}
        \\
    ;
    const module = try parse(&ctx, source);
    const bti = [_]u8{ 0x5F, 0x24, 0x03, 0xD5 };
    const pac = [_]u8{ 0x3F, 0x23, 0x03, 0xD5 };
    const auth = [_]u8{ 0xBF, 0x23, 0x03, 0xD5 };
    const ret = [_]u8{ 0xC0, 0x03, 0x5F, 0xD6 };

    const both_opts = CompileOptions{ .hardening = .{
        .stack_protector = false,
        .stack_clash = false,
    } };
    const both = try compile(module, .aarch64, both_opts);
    defer freeCompiled(both);
    for (both.functions) |info| {
        const bytes = both.text[info.offset..][0..info.size];
        try std.testing.expectEqualSlices(u8, &bti, bytes[0..4]);
        try std.testing.expectEqualSlices(u8, &pac, bytes[4..8]);
        try std.testing.expectEqualSlices(u8, &auth, bytes[bytes.len - 8 ..][0..4]);
        try std.testing.expectEqualSlices(u8, &ret, bytes[bytes.len - 4 ..]);
    }

    const no_bti_opts = CompileOptions{ .hardening = .{
        .bti = false,
        .stack_protector = false,
        .stack_clash = false,
    } };
    const no_bti = try compile(module, .aarch64, no_bti_opts);
    defer freeCompiled(no_bti);
    for (no_bti.functions) |info| {
        const bytes = no_bti.text[info.offset..][0..info.size];
        try std.testing.expectEqualSlices(u8, &pac, bytes[0..4]);
        try std.testing.expectEqualSlices(u8, &auth, bytes[bytes.len - 8 ..][0..4]);
    }

    const no_pac_opts = CompileOptions{ .hardening = .{
        .pac = false,
        .stack_protector = false,
        .stack_clash = false,
    } };
    const no_pac = try compile(module, .aarch64, no_pac_opts);
    defer freeCompiled(no_pac);
    for (no_pac.functions) |info| {
        const bytes = no_pac.text[info.offset..][0..info.size];
        try std.testing.expectEqualSlices(u8, &bti, bytes[0..4]);
        try std.testing.expect(!std.mem.eql(u8, &pac, bytes[4..8]));
        try std.testing.expectEqualSlices(u8, &ret, bytes[bytes.len - 4 ..]);
        try std.testing.expect(!std.mem.eql(u8, &auth, bytes[bytes.len - 8 ..][0..4]));
    }

    const off_opts = CompileOptions{ .hardening = .{
        .bti = false,
        .pac = false,
        .stack_protector = false,
        .stack_clash = false,
    } };
    const off = try compile(module, .aarch64, off_opts);
    defer freeCompiled(off);
    for (off.functions) |info| {
        const bytes = off.text[info.offset..][0..info.size];
        try std.testing.expect(!std.mem.eql(u8, &bti, bytes[0..4]));
        try std.testing.expect(!std.mem.eql(u8, &pac, bytes[0..4]));
        try std.testing.expect(!std.mem.eql(u8, &ret, bytes[0..4]));
    }
}

test "stack protector reads the platform guard only for overrunnable locals" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parse(&ctx, simple_source);

    const archs = [_]object_types.Arch{ .x86_64, .aarch64, .riscv64 };
    for (archs) |arch| {
        const off_opts = CompileOptions{ .hardening = .{
            .cet = false,
            .bti = false,
            .pac = false,
            .stack_protector = false,
            .stack_clash = false,
            .runtime = .linux,
        } };
        const on_opts = CompileOptions{ .hardening = .{
            .cet = false,
            .bti = false,
            .pac = false,
            .stack_protector = true,
            .stack_clash = false,
            .runtime = .linux,
        } };
        const off = try compile(module, arch, off_opts);
        defer freeCompiled(off);
        const on = try compile(module, arch, on_opts);
        defer freeCompiled(on);
        const again = try compile(module, arch, on_opts);
        defer freeCompiled(again);

        try std.testing.expectEqualSlices(u8, on.text, again.text);
        try std.testing.expectEqualSlices(u8, on.data, again.data);
        try std.testing.expect(on.globals.len == 0);
        try std.testing.expect(on.data.len == 0);
        for ([_][]const u8{ "leaf", "fixed" }) |name| {
            try std.testing.expectEqualSlices(u8, try functionBytes(&off, name), try functionBytes(&on, name));
        }

        var guard_relocs: usize = 0;
        for (on.relocs) |reloc| {
            if (std.mem.eql(u8, reloc.symbol, "__stack_chk_guard")) guard_relocs += 1;
        }
        if (arch == .x86_64) {
            const load_guard = [_]u8{ 0x64, 0x48, 0x8B, 0x40, 0x28 };
            try std.testing.expect(std.mem.indexOf(u8, try functionBytes(&on, "with_alloca"), &load_guard) != null);
            try std.testing.expectEqual(@as(usize, 0), guard_relocs);
        } else {
            try std.testing.expect(guard_relocs >= 2);
        }

        for ([_][]const u8{ "with_alloca", "shrunk" }) |name| {
            const off_bytes = try functionBytes(&off, name);
            const on_bytes = try functionBytes(&on, name);
            try std.testing.expect(on_bytes.len > off_bytes.len);
            try std.testing.expect(!std.mem.eql(u8, off_bytes, on_bytes));
        }
        const trap: []const u8 = switch (arch) {
            .x86_64 => &.{ 0x0F, 0x0B },
            .aarch64 => &.{ 0x20, 0x00, 0x20, 0xD4 },
            .riscv64 => &.{ 0x73, 0x00, 0x10, 0x00 },
        };
        try std.testing.expect(std.mem.indexOf(u8, try functionBytes(&on, "with_alloca"), trap) != null);
    }
}

test "stack protector reads the security cookie on windows" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parse(&ctx, simple_source);

    const compiled = try compile(module, .x86_64, .{ .hardening = .{ .runtime = .windows } });
    defer freeCompiled(compiled);

    var cookie_relocs: usize = 0;
    for (compiled.relocs) |reloc| {
        if (std.mem.eql(u8, reloc.symbol, "__security_cookie")) cookie_relocs += 1;
    }
    try std.testing.expect(cookie_relocs >= 2);
}

test "stack protector x86 jit executes alloca functions with canary enabled and disabled" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parse(&ctx, simple_source);
    const UnaryFn = *const fn (u64) callconv(.c) u64;

    const cases = [_]CompileOptions{
        .{},
        .{ .hardening = .{ .stack_protector = false } },
    };
    for (cases) |options| {
        var jit = jit_mod.Jit.init(alloc);
        defer jit.deinit();
        try jit.addModule(module, options);
        const shrunk_fn = try lookupFunction(UnaryFn, &jit, "shrunk");
        const alloca_fn = try lookupFunction(UnaryFn, &jit, "with_alloca");
        try std.testing.expectEqual(@as(u64, 42), shrunk_fn(0));
        try std.testing.expectEqual(@as(u64, 77), shrunk_fn(77));
        try std.testing.expectEqual(@as(u64, 123), alloca_fn(123));
    }
}

const near_under_source =
    \\func @near_frame(%x: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i8 4080, align 16
    \\  %p = ptradd %buf, 4079
    \\  %v = trunc.i8 %x
    \\  store.i8 %p, %v, align 1
    \\  %l = load.i8 %p, align 1
    \\  %e = zext.i64 %l
    \\  ret %e
    \\}
    \\
;

const near_over_source =
    \\func @near_frame(%x: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i8 4097, align 16
    \\  %p = ptradd %buf, 4096
    \\  %v = trunc.i8 %x
    \\  store.i8 %p, %v, align 1
    \\  %l = load.i8 %p, align 1
    \\  %e = zext.i64 %l
    \\  ret %e
    \\}
    \\
;

const large_frame_source =
    \\func @large_frame(%x: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i8 40000, align 16
    \\  %p = ptradd %buf, 39999
    \\  %v = trunc.i8 %x
    \\  store.i8 %p, %v, align 1
    \\  %l = load.i8 %p, align 1
    \\  %e = zext.i64 %l
    \\  %r = add.i64 %e, %x
    \\  ret %r
    \\}
    \\
;

test "stack clash probes only frames above one page on every target" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const under = try parse(&ctx, near_under_source);
    const over = try parse(&ctx, near_over_source);
    const archs = [_]object_types.Arch{ .x86_64, .aarch64, .riscv64 };
    for (archs) |arch| {
        const off_opts = CompileOptions{ .hardening = .{
            .cet = false,
            .bti = false,
            .pac = false,
            .stack_protector = false,
            .stack_clash = false,
        } };
        const on_opts = CompileOptions{ .hardening = .{
            .cet = false,
            .bti = false,
            .pac = false,
            .stack_protector = false,
            .stack_clash = true,
        } };
        const under_off = try compile(under, arch, off_opts);
        defer freeCompiled(under_off);
        const under_on = try compile(under, arch, on_opts);
        defer freeCompiled(under_on);
        try std.testing.expectEqualSlices(u8, under_off.text, under_on.text);

        const over_off = try compile(over, arch, off_opts);
        defer freeCompiled(over_off);
        const over_on = try compile(over, arch, on_opts);
        defer freeCompiled(over_on);
        try std.testing.expect(!std.mem.eql(u8, over_off.text, over_on.text));
        try std.testing.expect(over_on.text.len > over_off.text.len);
    }
}

test "stack clash x86 jit runs a large alloca frame with probes enabled" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parse(&ctx, large_frame_source);
    const UnaryFn = *const fn (u64) callconv(.c) u64;
    const options = [_]CompileOptions{
        .{},
        .{ .hardening = .{ .stack_clash = false } },
    };
    for (options) |option| {
        var jit = jit_mod.Jit.init(alloc);
        defer jit.deinit();
        try jit.addModule(module, option);
        const large_fn = try lookupFunction(UnaryFn, &jit, "large_frame");
        try std.testing.expectEqual(@as(u64, 200), large_fn(100));
        try std.testing.expectEqual(@as(u64, 400), large_fn(200));
    }
}

const x86_custom_source =
    \\callconv @vm on x86_64 {
    \\  args: rdi rsi
    \\  returns: rax
    \\  preserved: none
    \\  stack: align 16, no red zone
    \\}
    \\func callconv @vm @xcustom(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i8 20000, align 16
    \\  %one = const.i64 1
    \\  %odd = and.i64 %x, %one
    \\  %last = ptradd %buf, 19998
    \\  %p = ptradd %last, %odd
    \\  %v = trunc.i8 %y
    \\  store.i8 %p, %v, align 1
    \\  %l = load.i8 %p, align 1
    \\  %e = zext.i64 %l
    \\  %r = add.i64 %e, %x
    \\  ret %r
    \\}
    \\
;

const aarch64_custom_source =
    \\callconv @avm on aarch64 {
    \\  args: x0 x1
    \\  returns: x0
    \\  preserved: none
    \\  stack: align 16, no red zone
    \\}
    \\func callconv @avm @acustom(%x: i64, %y: i64) -> i64 {
    \\entry:
    \\  %buf = alloca.i8 20000, align 16
    \\  %one = const.i64 1
    \\  %odd = and.i64 %x, %one
    \\  %last = ptradd %buf, 19998
    \\  %p = ptradd %last, %odd
    \\  %v = trunc.i8 %y
    \\  store.i8 %p, %v, align 1
    \\  %l = load.i8 %p, align 1
    \\  %e = zext.i64 %l
    \\  %r = add.i64 %e, %x
    \\  ret %r
    \\}
    \\
;

test "realigned custom frames support stack protector and stack clash" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const x86_module = try parse(&ctx, x86_custom_source);
    const aarch64_module = try parse(&ctx, aarch64_custom_source);

    const x_off = try compile(x86_module, .x86_64, .{ .hardening = .{
        .stack_protector = false,
        .stack_clash = false,
    } });
    defer freeCompiled(x_off);
    const x_on = try compile(x86_module, .x86_64, .{});
    defer freeCompiled(x_on);
    const xcustom_off = try functionBytes(&x_off, "xcustom");
    const xcustom_on = try functionBytes(&x_on, "xcustom");
    try std.testing.expectEqualSlices(u8, &.{ 0xF3, 0x0F, 0x1E, 0xFA }, xcustom_on[0..4]);
    try std.testing.expect(std.mem.indexOf(u8, xcustom_on, &.{ 0x0F, 0x0B }) != null);
    try std.testing.expect(xcustom_on.len > xcustom_off.len);

    const a_off = try compile(aarch64_module, .aarch64, .{ .hardening = .{
        .stack_protector = false,
        .stack_clash = false,
    } });
    defer freeCompiled(a_off);
    const a_on = try compile(aarch64_module, .aarch64, .{});
    defer freeCompiled(a_on);
    const acustom_off = try functionBytes(&a_off, "acustom");
    const acustom_on = try functionBytes(&a_on, "acustom");
    try std.testing.expect(acustom_on.len > acustom_off.len);
    try std.testing.expectEqualSlices(u8, &.{ 0x5F, 0x24, 0x03, 0xD5 }, acustom_on[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0x3F, 0x23, 0x03, 0xD5 }, acustom_on[4..8]);
    try std.testing.expect(std.mem.indexOf(u8, acustom_on, &.{ 0x20, 0x00, 0x20, 0xD4 }) != null);

    const CustomFn = *const fn (u64, u64) callconv(.c) u64;
    const jit_options = [_]CompileOptions{
        .{ .hardening = .{
            .cet = false,
            .stack_protector = true,
            .stack_clash = true,
        } },
        .{ .hardening = .{
            .cet = false,
            .stack_protector = true,
            .stack_clash = false,
        } },
    };
    for (jit_options) |option| {
        var jit = jit_mod.Jit.init(alloc);
        defer jit.deinit();
        try jit.addModule(x86_module, option);
        const custom_fn = try lookupFunction(CustomFn, &jit, "xcustom");
        try std.testing.expectEqual(@as(u64, 0xAB + 5), custom_fn(5, 0xAB));
    }
}

test "aarch64 hardening object verifies eh-frame with llvm-dwarfdump" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parse(&ctx, simple_source);
    const obj = try object.emitObjectBytesForArchFormat(
        alloc,
        module,
        .{ .debug_info = true },
        .aarch64,
        .elf,
    );
    defer alloc.free(obj);

    const io = std.testing.io;
    const tools = [_][]const []const u8{
        &.{ "llvm-dwarfdump", "--version" },
    };
    for (tools) |argv| {
        const check = std.process.run(alloc, io, .{ .argv = argv }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer alloc.free(check.stdout);
        defer alloc.free(check.stderr);
        if (!check.term.success()) continue;

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "hardening_arm.o", .data = obj });
        const object_path = try tmp.dir.realPathFileAlloc(io, "hardening_arm.o", alloc);
        defer alloc.free(object_path);
        const result = try std.process.run(alloc, io, .{ .argv = &.{ "llvm-dwarfdump", "--verify", object_path } });
        defer alloc.free(result.stdout);
        defer alloc.free(result.stderr);
        try std.testing.expect(result.term.success());
        try std.testing.expect(std.mem.indexOf(u8, result.stdout, "No errors.") != null);
    }
}
