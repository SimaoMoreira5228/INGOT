const std = @import("std");
const ir = @import("../ir/mod.zig");
const object = @import("../emit/mod.zig");
const core = @import("mod.zig");
const compile_ops = @import("compile.zig");
const session_mod = @import("../session/mod.zig");

const Status = core.Status;
const Options = core.Options;
const Context = ir.Context;
const Module = ir.Module;

pub const SessionDesc = extern struct {
    size: u32,
    max_workers: u32,
    max_modules: u64,
    max_functions: u64,
    max_instructions: u64,
    max_batch_instructions: u64,
    max_memory_bytes: u64,
};

pub const CompileRequest = extern struct {
    size: u32,
    reserved: u32,
    target: ?*compile_ops.Target,
    options: ?*const Options,
};

const SessionHandle = struct {
    ctx: *Context,
    session: session_mod.Session,
};

const Artifact = struct {
    result: session_mod.Result,
};

fn statusFromSessionError(err: session_mod.Error) Status {
    return switch (err) {
        error.OutOfMemory => .out_of_memory,
        error.ResourceLimit => .resource_limit,
        error.Cancelled => .cancelled,
        error.CompileFailed, error.ManifestFailed => .compile,
        error.AlreadyExecuted => .invalid_argument,
    };
}

fn limitsFromDesc(desc: *const SessionDesc) ?session_mod.Limits {
    if (desc.size < @sizeOf(SessionDesc)) return null;
    if (desc.max_workers == 0) return null;
    if (desc.max_modules == 0 or desc.max_functions == 0) return null;
    if (desc.max_instructions == 0 or desc.max_batch_instructions == 0) return null;
    if (desc.max_memory_bytes == 0) return null;
    const max_modules = std.math.cast(usize, desc.max_modules) orelse return null;
    const max_functions = std.math.cast(usize, desc.max_functions) orelse return null;
    return .{
        .max_modules = max_modules,
        .max_functions = max_functions,
        .max_instructions = desc.max_instructions,
        .max_batch_instructions = desc.max_batch_instructions,
        .max_memory_bytes = desc.max_memory_bytes,
        .max_workers = desc.max_workers,
    };
}

pub export fn ig_session_create(
    ctx: ?*Context,
    desc: ?*const SessionDesc,
    out_session: ?*?*SessionHandle,
) Status {
    const c = ctx orelse return .invalid_argument;
    const out = out_session orelse return .invalid_argument;
    out.* = null;

    const limits = if (desc) |d| limitsFromDesc(d) orelse return .invalid_argument else session_mod.Limits{};
    const handle = c.gpa.create(SessionHandle) catch return .out_of_memory;
    handle.* = .{
        .ctx = c,
        .session = session_mod.Session.init(c.gpa, limits),
    };
    out.* = handle;
    return .ok;
}

pub export fn ig_session_destroy(session: ?*SessionHandle) void {
    const handle = session orelse return;
    const gpa = handle.ctx.gpa;
    handle.session.deinit();
    gpa.destroy(handle);
}

pub export fn ig_session_cancel(session: ?*SessionHandle) void {
    const handle = session orelse return;
    handle.session.cancel();
}

pub export fn ig_session_add_module(session: ?*SessionHandle, module: ?*Module) Status {
    const handle = session orelse return .invalid_argument;
    const m = module orelse return .invalid_argument;
    if (handle.ctx != m.ctx) return .invalid_argument;
    handle.session.addModule(m) catch |err| return statusFromSessionError(err);
    return .ok;
}

pub export fn ig_session_compile(
    session: ?*SessionHandle,
    request: ?*const CompileRequest,
    out_artifact: ?*?*Artifact,
) Status {
    const handle = session orelse return .invalid_argument;
    const req = request orelse return .invalid_argument;
    const out = out_artifact orelse return .invalid_argument;
    out.* = null;
    if (req.size < @sizeOf(CompileRequest)) return .invalid_argument;
    const target = req.target orelse return .invalid_argument;
    if (target.ctx != handle.ctx) return .invalid_argument;

    const result = handle.session.execute(.{
        .arch = target.arch,
        .format = target.format,
        .compile_options = compile_ops.mapOptions(req.options),
    }) catch |err| return statusFromSessionError(err);

    const artifact = handle.ctx.gpa.create(Artifact) catch {
        var owned = result;
        owned.deinit();
        return .out_of_memory;
    };
    artifact.* = .{ .result = result };
    out.* = artifact;
    return .ok;
}

pub export fn ig_artifact_count(artifact: ?*const Artifact) usize {
    const a = artifact orelse return 0;
    return a.result.outputs.len;
}

pub export fn ig_artifact_data(
    artifact: ?*const Artifact,
    index: usize,
    out_data: ?*?[*]const u8,
    out_size: ?*usize,
) Status {
    const a = artifact orelse return .invalid_argument;
    const data_ptr = out_data orelse return .invalid_argument;
    const size_ptr = out_size orelse return .invalid_argument;
    if (index >= a.result.outputs.len) return .not_found;
    const output = a.result.outputs[index];
    data_ptr.* = output.bytes.ptr;
    size_ptr.* = output.bytes.len;
    return .ok;
}

pub export fn ig_artifact_free(artifact: ?*Artifact) void {
    const a = artifact orelse return;
    const gpa = a.result.gpa;
    a.result.deinit();
    gpa.destroy(a);
}
