const std = @import("std");
const ir = @import("../ir/ir.zig");
const object = @import("../emit/object.zig");
const jit_mod = @import("../jit/jit.zig");
const core = @import("ingot_c.zig");

const Module = ir.Module;
const Context = ir.Context;
const Options = core.Options;
const Status = core.Status;

pub const Target = struct {
    ctx: *Context,
};

const JitHandle = struct {
    jit: jit_mod.Jit,
};

fn mapOptions(options: ?*const Options) object.CompileOptions {
    const opts = options orelse return .{};
    const level: u8 = if (opts.opt_level < 0) 0 else if (opts.opt_level > 3) 3 else @intCast(opts.opt_level);
    return .{ .opt_level = level, .debug_info = opts.debug_info != 0 };
}

fn statusFromError(err: anyerror) Status {
    return switch (err) {
        error.OutOfMemory => .out_of_memory,
        error.Unsupported, error.UnsupportedType, error.UnsupportedSignature, error.UnsupportedCall, error.UnsupportedGlobal => .unsupported,
        error.SymbolNotFound, error.FunctionNotFound => .not_found,
        else => .compile,
    };
}

pub export fn ig_target_host(ctx: ?*Context) ?*Target {
    const c = ctx orelse return null;
    const t = c.alloc.create(Target) catch return null;
    t.* = .{ .ctx = c };
    return t;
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

    const bytes = object.emitObjectBytes(m.ctx.gpa, m, mapOptions(options)) catch |err| return statusFromError(err);
    defer m.ctx.gpa.free(bytes);

    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path_span, .data = bytes }) catch return .io;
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

    const bytes = object.emitObjectBytes(std.heap.c_allocator, m, mapOptions(options)) catch |err| return statusFromError(err);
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
    if (t.ctx != c) return null;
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
