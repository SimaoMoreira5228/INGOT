const std = @import("std");
const ir_text = @import("../ir/text/mod.zig");
const builtin = @import("builtin");
const ir = @import("../ir/mod.zig");
const object = @import("../emit/mod.zig");
const jit_mod = @import("../jit/mod.zig");
const cache_mod = @import("../cache/mod.zig");
const core = @import("mod.zig");
const reporting = @import("report.zig");

const Module = ir.Module;
const Context = ir.Context;
const Options = core.Options;
const Status = core.Status;

pub const Target = struct {
    ctx: *Context,
    arch: object.Arch,
    format: object.ObjectFormat,
};

const host_arch: ?object.Arch = switch (builtin.cpu.arch) {
    .x86_64 => .x86_64,
    .aarch64 => .aarch64,
    .riscv64 => .riscv64,
    else => null,
};

pub const ObjectFormat = enum(c_int) {
    elf = 0,
    coff = 1,
    rdi = 2,
    _,
};

const JitHandle = struct {
    jit: jit_mod.Jit,
};

const CacheHandle = struct {
    cache: cache_mod.Cache,
    ctx: *Context,
    gpa: std.mem.Allocator,
};

fn reportPath(options: ?*const Options) ?[*:0]const u8 {
    return if (options) |given| given.codegen_report else null;
}

pub fn mapOptions(options: ?*const Options) object.CompileOptions {
    const opts = options orelse return .{};
    const level: u8 = if (opts.opt_level < 0) 0 else if (opts.opt_level > 3) 3 else @intCast(opts.opt_level);
    return .{
        .opt_level = level,
        .debug_info = opts.debug_info != 0,
        .pic = opts.pic != 0,
        .hardening = .{
            .init_locals_zero = opts.init_locals_zero != 0,
            .clear_call_clobbered = opts.clear_call_clobbered != 0,
            .keep_frame_pointer = opts.keep_frame_pointer != 0,
            .stack_protector = opts.no_stack_protector == 0,
            .cet = opts.no_cet == 0,
        },
        .features = @bitCast(opts.features),
        .optimize_size = opts.optimize_size != 0,
    };
}

fn statusFromError(err: anyerror) Status {
    return switch (err) {
        error.OutOfMemory => .out_of_memory,
        error.Unsupported, error.UnsupportedTargetFeature, error.UnsupportedType, error.UnsupportedSignature, error.UnsupportedCall, error.UnsupportedGlobal => .unsupported,
        error.MissingBodyProvider, error.MissingBody, error.ProviderFailed => .compile,
        error.SymbolNotFound, error.FunctionNotFound => .not_found,
        else => .compile,
    };
}

fn createTarget(ctx: *Context, arch: object.Arch, format: object.ObjectFormat) ?*Target {
    const target = ctx.alloc.create(Target) catch return null;
    target.* = .{ .ctx = ctx, .arch = arch, .format = format };
    return target;
}

pub export fn ig_target_host(ctx: ?*Context) ?*Target {
    const c = ctx orelse return null;
    const format: object.ObjectFormat = if (builtin.os.tag == .windows) .coff else .elf;
    return createTarget(c, host_arch orelse return null, format);
}

pub export fn ig_target_new(ctx: ?*Context, arch: core.TargetArch, format: ObjectFormat) ?*Target {
    const c = ctx orelse return null;
    const object_format: object.ObjectFormat = switch (format) {
        .elf => .elf,
        .coff => .coff,
        .rdi => .rdi,
        _ => return null,
    };
    const target_arch: object.Arch = switch (arch) {
        .x86_64 => .x86_64,
        .aarch64 => .aarch64,
        .riscv64 => .riscv64,
        _ => return null,
    };
    return createTarget(c, target_arch, object_format);
}

pub export fn ig_target_free(target: ?*Target) void {
    _ = target;
}

pub export fn ig_compile_object(
    module: ?*Module,
    target: ?*Target,
    options: ?*const Options,
    path: ?[*:0]const u8,
) Status {
    const m = module orelse return .invalid_argument;
    const t = target orelse return .invalid_argument;
    if (t.ctx != m.ctx) return .invalid_argument;
    const p = path orelse return .invalid_argument;
    const path_span = std.mem.span(p);

    const bytes = reporting.emitObject(m.ctx.gpa, m, mapOptions(options), t.arch, t.format, reportPath(options)) catch |err| return statusFromError(err);
    defer m.ctx.gpa.free(bytes);

    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path_span, .data = bytes }) catch return .io;
    return .ok;
}

pub export fn ig_module_optimize(module: ?*Module, target: ?*Target, options: ?*const Options) Status {
    const m = module orelse return .invalid_argument;
    const t = target orelse return .invalid_argument;
    if (t.ctx != m.ctx) return .invalid_argument;
    object.optimizeForArch(m.ctx.gpa, m, mapOptions(options), t.arch, t.format) catch |err| return statusFromError(err);
    return .ok;
}

pub export fn ig_module_print(module: ?*Module, out_data: ?*?[*]u8, out_size: ?*usize) Status {
    const m = module orelse return .invalid_argument;
    const data_ptr = out_data orelse return .invalid_argument;
    const size_ptr = out_size orelse return .invalid_argument;
    const text = ir_text.printModule(std.heap.c_allocator, m) catch |err| return statusFromError(err);
    data_ptr.* = text.ptr;
    size_ptr.* = text.len;
    return .ok;
}

pub export fn ig_compile_object_mem(
    module: ?*Module,
    target: ?*Target,
    options: ?*const Options,
    out_data: ?*?[*]u8,
    out_size: ?*usize,
) Status {
    const m = module orelse return .invalid_argument;
    const t = target orelse return .invalid_argument;
    if (t.ctx != m.ctx) return .invalid_argument;
    const data_ptr = out_data orelse return .invalid_argument;
    const size_ptr = out_size orelse return .invalid_argument;

    const bytes = reporting.emitObject(std.heap.c_allocator, m, mapOptions(options), t.arch, t.format, reportPath(options)) catch |err| return statusFromError(err);
    data_ptr.* = bytes.ptr;
    size_ptr.* = bytes.len;
    return .ok;
}

pub export fn ig_cache_new(ctx: ?*Context, directory: ?[*:0]const u8) ?*CacheHandle {
    const c = ctx orelse return null;
    const gpa = c.gpa;
    const directory_path: ?[]const u8 = if (directory) |ptr| std.mem.span(ptr) else null;
    const handle = gpa.create(CacheHandle) catch return null;
    const cache = cache_mod.Cache.init(gpa, directory_path) catch {
        gpa.destroy(handle);
        return null;
    };
    handle.* = .{ .cache = cache, .ctx = c, .gpa = gpa };
    return handle;
}

pub export fn ig_cache_free(cache: ?*CacheHandle) void {
    const handle = cache orelse return;
    handle.cache.deinit();
    handle.gpa.destroy(handle);
}

pub export fn ig_compile_object_cached(
    module: ?*Module,
    target: ?*Target,
    options: ?*const Options,
    cache: ?*CacheHandle,
    path: ?[*:0]const u8,
) Status {
    const m = module orelse return .invalid_argument;
    const t = target orelse return .invalid_argument;
    if (t.ctx != m.ctx) return .invalid_argument;
    const handle = cache orelse return .invalid_argument;
    if (handle.ctx != m.ctx) return .invalid_argument;
    const p = path orelse return .invalid_argument;
    const path_span = std.mem.span(p);

    const bytes = object.emitObjectBytesForArchFormatCached(
        m.ctx.gpa,
        m,
        mapOptions(options),
        t.arch,
        t.format,
        &handle.cache,
    ) catch |err| return statusFromError(err);
    defer m.ctx.gpa.free(bytes);

    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path_span, .data = bytes }) catch return .io;
    return .ok;
}

pub export fn ig_compile_object_mem_cached(
    module: ?*Module,
    target: ?*Target,
    options: ?*const Options,
    cache: ?*CacheHandle,
    out_data: ?*?[*]u8,
    out_size: ?*usize,
) Status {
    const m = module orelse return .invalid_argument;
    const t = target orelse return .invalid_argument;
    if (t.ctx != m.ctx) return .invalid_argument;
    const handle = cache orelse return .invalid_argument;
    if (handle.ctx != m.ctx) return .invalid_argument;
    const data_ptr = out_data orelse return .invalid_argument;
    const size_ptr = out_size orelse return .invalid_argument;

    const bytes = object.emitObjectBytesForArchFormatCached(
        std.heap.c_allocator,
        m,
        mapOptions(options),
        t.arch,
        t.format,
        &handle.cache,
    ) catch |err| return statusFromError(err);
    data_ptr.* = bytes.ptr;
    size_ptr.* = bytes.len;
    return .ok;
}

pub export fn ig_free(ptr: ?*anyopaque) void {
    const p = ptr orelse return;
    std.c.free(p);
}

pub export fn ig_jit_new(ctx: ?*Context, target: ?*Target) ?*JitHandle {
    const c = ctx orelse return null;
    const t = target orelse return null;
    if (t.ctx != c or t.arch != host_arch) return null;
    const gpa = std.heap.c_allocator;
    const handle = gpa.create(JitHandle) catch return null;
    handle.* = .{ .jit = jit_mod.Jit.init(gpa) };
    return handle;
}

pub export fn ig_jit_free(jit: ?*JitHandle) void {
    const h = jit orelse return;
    const gpa = std.heap.c_allocator;
    h.jit.deinit();
    gpa.destroy(h);
}

pub export fn ig_jit_add_module(jit: ?*JitHandle, module: ?*Module, options: ?*const Options) Status {
    const h = jit orelse return .invalid_argument;
    const m = module orelse return .invalid_argument;
    h.jit.addModule(m, mapOptions(options)) catch |err| return statusFromError(err);
    return .ok;
}

pub export fn ig_jit_lookup(jit: ?*JitHandle, name: ?[*:0]const u8) ?*anyopaque {
    const h = jit orelse return null;
    const n = name orelse return null;
    return h.jit.lookup(std.mem.span(n));
}
