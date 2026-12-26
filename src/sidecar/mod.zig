const std = @import("std");
const ir = @import("../ir/mod.zig");
const binary = @import("../ir/binary/mod.zig");
const object_types = @import("../emit/types.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Digest = [32]u8;
pub const semantic_contract_id = "ingot-semantics-v1";
pub const max_sidecar_bytes: usize = 64 * 1024 * 1024;

pub const Error = error{
    OutOfMemory,
    InvalidRequest,
    SidecarUnavailable,
    SidecarTooLarge,
    DigestMismatch,
    UnsupportedTargetContract,
    InvalidSidecar,
};

pub const Request = struct {
    object_path: []const u8,
    sidecar_path: ?[]const u8 = null,
    arch: object_types.Arch,
    format: object_types.ObjectFormat,
    semantic_contract: []const u8 = semantic_contract_id,
    expected_digest: ?Digest = null,
    max_bytes: usize = max_sidecar_bytes,
};

pub const Representation = enum {
    ir_sidecar,
    native_object,
};

pub const Sidecar = struct {
    module: *ir.Module,
    object_path: []const u8,
    sidecar_path: []const u8,
    digest: Digest,
};

pub const Native = struct {
    object_path: []const u8,
};

pub const Resolution = union(enum) {
    ir: Sidecar,
    native: Native,

    pub fn representation(self: *const Resolution) Representation {
        return switch (self.*) {
            .ir => .ir_sidecar,
            .native => .native_object,
        };
    }
};

pub fn encode(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    arch: object_types.Arch,
    format: object_types.ObjectFormat,
) ![]u8 {
    const contract = ir.TargetContract{
        .semantic_contract = semantic_contract_id,
        .arch = irArch(arch),
        .object_format = @tagName(format),
    };
    return binary.encodeModuleWithContract(gpa, module, contract);
}

pub fn resolve(
    gpa: std.mem.Allocator,
    ctx: *ir.Context,
    request: Request,
) Error!Resolution {
    if (request.object_path.len == 0) return error.InvalidRequest;
    const sidecar_path = request.sidecar_path orelse {
        return .{ .native = .{ .object_path = request.object_path } };
    };
    if (sidecar_path.len == 0) {
        return .{ .native = .{ .object_path = request.object_path } };
    }
    if (request.max_bytes == 0 or request.max_bytes > max_sidecar_bytes) return error.InvalidRequest;

    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, sidecar_path, gpa, .limited(request.max_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.SidecarTooLarge,
        else => return error.SidecarUnavailable,
    };
    defer gpa.free(bytes);

    var digest: Digest = undefined;
    Sha256.hash(bytes, &digest, .{});
    if (request.expected_digest) |expected| {
        if (!std.mem.eql(u8, &digest, &expected)) return error.DigestMismatch;
    }

    const module = binary.decodeModule(gpa, ctx, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidSidecar,
    };

    if (module.target_contract) |contract| {
        const expected = ir.TargetContract{
            .semantic_contract = request.semantic_contract,
            .arch = irArch(request.arch),
            .object_format = @tagName(request.format),
        };
        if (!std.mem.eql(u8, contract.semantic_contract, expected.semantic_contract) or
            contract.arch != expected.arch or
            !std.mem.eql(u8, contract.object_format, expected.object_format))
        {
            return error.UnsupportedTargetContract;
        }
    }

    return .{ .ir = .{
        .module = module,
        .object_path = request.object_path,
        .sidecar_path = sidecar_path,
        .digest = digest,
    } };
}

fn irArch(arch: object_types.Arch) ir.TargetArch {
    return switch (arch) {
        .x86_64 => .x86_64,
        .aarch64 => .aarch64,
        .riscv64 => .riscv64,
    };
}
