const std = @import("std");
const ir = @import("../ir/mod.zig");
const object = @import("../emit/mod.zig");
const core = @import("mod.zig");
const compile_ops = @import("compile.zig");
const session_mod = @import("../session/mod.zig");
const manifest_mod = @import("../manifest/mod.zig");
const sidecar_mod = @import("../sidecar/mod.zig");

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

pub const SidecarRequest = extern struct {
    size: u32,
    reserved: u32,
    target: ?*compile_ops.Target,
    object_path: ?[*:0]const u8,
    sidecar_path: ?[*:0]const u8,
    expected_digest: ?[*]const u8,
    max_bytes: u64,
};

pub const Representation = enum(c_int) {
    native_object = 0,
    ir_sidecar = 1,
};

const SessionHandle = struct {
    ctx: *Context,
    session: session_mod.Session,
};

const Artifact = struct {
    result: session_mod.Result,
};

const ManifestHandle = struct {
    gpa: std.mem.Allocator,
    manifest: manifest_mod.Manifest,
};

const ChangeSetHandle = struct {
    gpa: std.mem.Allocator,
    changes: manifest_mod.Changes,
};

const SidecarResolutionHandle = struct {
    gpa: std.mem.Allocator,
    representation: Representation,
    object_path: [:0]u8,
    sidecar_path: ?[:0]u8 = null,
    has_digest: bool = false,
    digest: [32]u8 = undefined,
    module: ?*Module = null,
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

fn executionOptions(target: *compile_ops.Target, options: ?*const Options) session_mod.ExecuteOptions {
    return .{
        .arch = target.arch,
        .format = target.format,
        .compile_options = compile_ops.mapOptions(options),
    };
}

fn statusFromManifestError(err: anyerror) Status {
    return switch (err) {
        error.OutOfMemory => .out_of_memory,
        error.UnsupportedVersion => .unsupported,
        error.ManifestTooLarge, error.NameTooLong => .resource_limit,
        else => .verify,
    };
}

fn statusFromSidecarError(err: sidecar_mod.Error) Status {
    return switch (err) {
        error.OutOfMemory => .out_of_memory,
        error.InvalidRequest => .invalid_argument,
        error.SidecarUnavailable => .io,
        error.SidecarTooLarge => .resource_limit,
        error.DigestMismatch, error.InvalidSidecar => .verify,
        error.UnsupportedTargetContract => .target,
    };
}

fn statusFromSidecarWriteError(err: anyerror) Status {
    return switch (err) {
        error.OutOfMemory => .out_of_memory,
        error.InvalidTargetContract => .target,
        else => .compile,
    };
}

fn dupeCString(gpa: std.mem.Allocator, text: []const u8) ![:0]u8 {
    return std.fmt.allocPrintSentinel(gpa, "{s}", .{text}, 0);
}

fn freeCString(gpa: std.mem.Allocator, text: [:0]u8) void {
    gpa.free(text[0 .. text.len + 1]);
}

pub export fn ig_artifact_compiled_modules(artifact: ?*const Artifact) usize {
    const a = artifact orelse return 0;
    return a.result.compiled_modules;
}

pub export fn ig_artifact_reused_modules(artifact: ?*const Artifact) usize {
    const a = artifact orelse return 0;
    return a.result.reused_modules;
}

pub export fn ig_session_manifest(
    session: ?*SessionHandle,
    request: ?*const CompileRequest,
    out_manifest: ?*?*ManifestHandle,
) Status {
    const handle = session orelse return .invalid_argument;
    const req = request orelse return .invalid_argument;
    const out = out_manifest orelse return .invalid_argument;
    out.* = null;
    if (req.size < @sizeOf(CompileRequest)) return .invalid_argument;
    const target = req.target orelse return .invalid_argument;
    if (target.ctx != handle.ctx) return .invalid_argument;

    var built = handle.session.manifest(executionOptions(target, req.options)) catch |err| {
        return statusFromSessionError(err);
    };
    const manifest = handle.ctx.gpa.create(ManifestHandle) catch {
        built.deinit();
        return .out_of_memory;
    };
    manifest.* = .{ .gpa = handle.ctx.gpa, .manifest = built };
    out.* = manifest;
    return .ok;
}

pub export fn ig_manifest_write(
    manifest: ?*const ManifestHandle,
    out_data: ?*?[*]u8,
    out_size: ?*usize,
) Status {
    const handle = manifest orelse return .invalid_argument;
    const data_ptr = out_data orelse return .invalid_argument;
    const size_ptr = out_size orelse return .invalid_argument;
    data_ptr.* = null;
    size_ptr.* = 0;
    const bytes = handle.manifest.encode(std.heap.c_allocator) catch |err| {
        return statusFromManifestError(err);
    };
    data_ptr.* = bytes.ptr;
    size_ptr.* = bytes.len;
    return .ok;
}

pub export fn ig_manifest_read(
    data: ?[*]const u8,
    size: usize,
    out_manifest: ?*?*ManifestHandle,
) Status {
    const out = out_manifest orelse return .invalid_argument;
    out.* = null;
    const bytes: []const u8 = if (size == 0) &.{} else (data orelse return .invalid_argument)[0..size];
    var decoded = manifest_mod.Manifest.decode(std.heap.c_allocator, bytes) catch |err| {
        return statusFromManifestError(err);
    };
    const manifest = std.heap.c_allocator.create(ManifestHandle) catch {
        decoded.deinit();
        return .out_of_memory;
    };
    manifest.* = .{ .gpa = std.heap.c_allocator, .manifest = decoded };
    out.* = manifest;
    return .ok;
}

pub export fn ig_manifest_free(manifest: ?*ManifestHandle) void {
    const handle = manifest orelse return;
    const gpa = handle.gpa;
    handle.manifest.deinit();
    gpa.destroy(handle);
}

pub export fn ig_session_invalidate(
    session: ?*SessionHandle,
    request: ?*const CompileRequest,
    previous: ?*const ManifestHandle,
    out_changes: ?*?*ChangeSetHandle,
) Status {
    const handle = session orelse return .invalid_argument;
    const req = request orelse return .invalid_argument;
    const prev = previous orelse return .invalid_argument;
    const out = out_changes orelse return .invalid_argument;
    out.* = null;
    if (req.size < @sizeOf(CompileRequest)) return .invalid_argument;
    const target = req.target orelse return .invalid_argument;
    if (target.ctx != handle.ctx) return .invalid_argument;

    var changes = handle.session.invalidate(
        &prev.manifest,
        executionOptions(target, req.options),
    ) catch |err| return statusFromSessionError(err);
    const result = handle.ctx.gpa.create(ChangeSetHandle) catch {
        changes.deinit();
        return .out_of_memory;
    };
    result.* = .{ .gpa = handle.ctx.gpa, .changes = changes };
    out.* = result;
    return .ok;
}

pub export fn ig_change_set_module_count(changes: ?*const ChangeSetHandle) usize {
    const handle = changes orelse return 0;
    return handle.changes.modules.len;
}

pub export fn ig_change_set_module_invalid(changes: ?*const ChangeSetHandle, module_index: usize) c_int {
    const handle = changes orelse return 1;
    const index = std.math.cast(u32, module_index) orelse return 1;
    return @intFromBool(handle.changes.moduleInvalid(index));
}

pub export fn ig_change_set_invalid_modules(changes: ?*const ChangeSetHandle) usize {
    const handle = changes orelse return 0;
    return handle.changes.invalid_modules;
}

pub export fn ig_change_set_invalid_functions(changes: ?*const ChangeSetHandle) usize {
    const handle = changes orelse return 0;
    return handle.changes.invalid_functions;
}

pub export fn ig_change_set_environment_changed(changes: ?*const ChangeSetHandle) c_int {
    const handle = changes orelse return 1;
    return @intFromBool(handle.changes.environment_changed);
}

pub export fn ig_change_set_free(changes: ?*ChangeSetHandle) void {
    const handle = changes orelse return;
    const gpa = handle.gpa;
    handle.changes.deinit();
    gpa.destroy(handle);
}

pub export fn ig_session_compile_incremental(
    session: ?*SessionHandle,
    request: ?*const CompileRequest,
    previous_manifest: ?*const ManifestHandle,
    previous_artifact: ?*const Artifact,
    out_artifact: ?*?*Artifact,
) Status {
    const handle = session orelse return .invalid_argument;
    const req = request orelse return .invalid_argument;
    const manifest = previous_manifest orelse return .invalid_argument;
    const previous = previous_artifact orelse return .invalid_argument;
    const out = out_artifact orelse return .invalid_argument;
    out.* = null;
    if (req.size < @sizeOf(CompileRequest)) return .invalid_argument;
    const target = req.target orelse return .invalid_argument;
    if (target.ctx != handle.ctx) return .invalid_argument;

    const result = handle.session.executeIncremental(
        executionOptions(target, req.options),
        &manifest.manifest,
        previous.result.outputs,
    ) catch |err| return statusFromSessionError(err);
    const artifact = handle.ctx.gpa.create(Artifact) catch {
        var owned = result;
        owned.deinit();
        return .out_of_memory;
    };
    artifact.* = .{ .result = result };
    out.* = artifact;
    return .ok;
}

pub export fn ig_sidecar_write(
    module: ?*Module,
    target: ?*compile_ops.Target,
    out_data: ?*?[*]u8,
    out_size: ?*usize,
) Status {
    const m = module orelse return .invalid_argument;
    const t = target orelse return .invalid_argument;
    if (t.ctx != m.ctx) return .invalid_argument;
    const data_ptr = out_data orelse return .invalid_argument;
    const size_ptr = out_size orelse return .invalid_argument;
    data_ptr.* = null;
    size_ptr.* = 0;
    const bytes = sidecar_mod.encode(std.heap.c_allocator, m, t.arch, t.format) catch |err| {
        return statusFromSidecarWriteError(err);
    };
    data_ptr.* = bytes.ptr;
    size_ptr.* = bytes.len;
    return .ok;
}

pub export fn ig_sidecar_resolve(
    ctx: ?*Context,
    request: ?*const SidecarRequest,
    out_resolution: ?*?*SidecarResolutionHandle,
) Status {
    const c = ctx orelse return .invalid_argument;
    const req = request orelse return .invalid_argument;
    const out = out_resolution orelse return .invalid_argument;
    out.* = null;
    if (req.size < @sizeOf(SidecarRequest)) return .invalid_argument;
    const target = req.target orelse return .invalid_argument;
    if (target.ctx != c) return .invalid_argument;
    const object_path = core.cString(req.object_path) orelse return .invalid_argument;
    if (object_path.len == 0) return .invalid_argument;
    const sidecar_path: ?[]const u8 = if (req.sidecar_path) |path| blk: {
        const text = core.cString(path) orelse break :blk null;
        break :blk if (text.len == 0) null else text;
    } else null;
    var expected: ?sidecar_mod.Digest = null;
    if (req.expected_digest) |digest_ptr| {
        var digest: sidecar_mod.Digest = undefined;
        @memcpy(&digest, digest_ptr[0..32]);
        expected = digest;
    }
    const max_bytes: usize = if (req.max_bytes == 0)
        sidecar_mod.max_sidecar_bytes
    else
        std.math.cast(usize, req.max_bytes) orelse return .invalid_argument;

    const resolution = sidecar_mod.resolve(c.gpa, c, .{
        .object_path = object_path,
        .sidecar_path = sidecar_path,
        .arch = target.arch,
        .format = target.format,
        .expected_digest = expected,
        .max_bytes = max_bytes,
    }) catch |err| return statusFromSidecarError(err);

    const owned_object = dupeCString(c.gpa, object_path) catch return .out_of_memory;
    switch (resolution) {
        .native => {
            const handle = c.gpa.create(SidecarResolutionHandle) catch {
                freeCString(c.gpa, owned_object);
                return .out_of_memory;
            };
            handle.* = .{
                .gpa = c.gpa,
                .representation = .native_object,
                .object_path = owned_object,
            };
            out.* = handle;
            return .ok;
        },
        .ir => |value| {
            const owned_sidecar = dupeCString(c.gpa, value.sidecar_path) catch {
                freeCString(c.gpa, owned_object);
                return .out_of_memory;
            };
            const handle = c.gpa.create(SidecarResolutionHandle) catch {
                freeCString(c.gpa, owned_object);
                freeCString(c.gpa, owned_sidecar);
                return .out_of_memory;
            };
            handle.* = .{
                .gpa = c.gpa,
                .representation = .ir_sidecar,
                .object_path = owned_object,
                .sidecar_path = owned_sidecar,
                .has_digest = true,
                .digest = value.digest,
                .module = value.module,
            };
            out.* = handle;
            return .ok;
        },
    }
}

pub export fn ig_sidecar_resolution_representation(
    resolution: ?*const SidecarResolutionHandle,
) Representation {
    const handle = resolution orelse return .native_object;
    return handle.representation;
}

pub export fn ig_sidecar_resolution_object_path(
    resolution: ?*const SidecarResolutionHandle,
) ?[*:0]const u8 {
    const handle = resolution orelse return null;
    return handle.object_path.ptr;
}

pub export fn ig_sidecar_resolution_sidecar_path(
    resolution: ?*const SidecarResolutionHandle,
) ?[*:0]const u8 {
    const handle = resolution orelse return null;
    const path = handle.sidecar_path orelse return null;
    return path.ptr;
}

pub export fn ig_sidecar_resolution_digest(
    resolution: ?*const SidecarResolutionHandle,
) ?[*]const u8 {
    const handle = resolution orelse return null;
    if (!handle.has_digest) return null;
    return handle.digest[0..].ptr;
}

pub export fn ig_sidecar_resolution_module(
    resolution: ?*const SidecarResolutionHandle,
) ?*Module {
    const handle = resolution orelse return null;
    return handle.module;
}

pub export fn ig_sidecar_resolution_free(resolution: ?*SidecarResolutionHandle) void {
    const handle = resolution orelse return;
    const gpa = handle.gpa;
    freeCString(gpa, handle.object_path);
    if (handle.sidecar_path) |path| freeCString(gpa, path);
    gpa.destroy(handle);
}
