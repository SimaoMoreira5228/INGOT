const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const object_types = @import("../../../src/emit/types.zig");
const sidecar = @import("../../../src/sidecar/mod.zig");

const alloc = std.testing.allocator;
const io = std.testing.io;

const source =
    \\func @answer(%x: i64) -> i64 {
    \\entry:
    \\  %one = const.i64 1
    \\  %value = add.i64 %x, %one
    \\  ret %value
    \\}
    \\
;

fn tempPath(tmp: *std.testing.TmpDir) ![]u8 {
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path_buffer);
    return alloc.dupe(u8, path_buffer[0..len]);
}

test "explicit sidecar resolution validates contract digest and fallback" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempPath(&tmp);
    defer alloc.free(root);
    const sidecar_path = try std.fs.path.join(alloc, &.{ root, "answer.igb" });
    defer alloc.free(sidecar_path);

    var source_ctx = try ir.Context.init(alloc);
    defer source_ctx.deinit();
    const module = try text.parseModule(alloc, &source_ctx, source);
    try verifier.verifyModule(alloc, module);
    const bytes = try sidecar.encode(alloc, module, .x86_64, .elf);
    defer alloc.free(bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = "answer.igb", .data = bytes });

    var digest: sidecar.Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});

    const request = sidecar.Request{
        .object_path = "libanswer.a",
        .sidecar_path = sidecar_path,
        .arch = .x86_64,
        .format = .elf,
        .expected_digest = digest,
    };
    {
        var load_ctx = try ir.Context.init(alloc);
        defer load_ctx.deinit();
        const resolved = try sidecar.resolve(alloc, &load_ctx, .{
            .object_path = "libanswer.a",
            .arch = .x86_64,
            .format = .elf,
        });
        try std.testing.expectEqual(sidecar.Representation.native_object, resolved.representation());
        try std.testing.expectEqualStrings("libanswer.a", resolved.native.object_path);
    }
    {
        var load_ctx = try ir.Context.init(alloc);
        defer load_ctx.deinit();
        const resolved = try sidecar.resolve(alloc, &load_ctx, request);
        try std.testing.expectEqual(sidecar.Representation.ir_sidecar, resolved.representation());
        const found = resolved.ir;
        try std.testing.expectEqualStrings("libanswer.a", found.object_path);
        try std.testing.expectEqualStrings(sidecar_path, found.sidecar_path);
        try std.testing.expectEqualSlices(u8, &digest, &found.digest);
        try std.testing.expect(found.module.findFunction("answer") != null);
        try std.testing.expect(found.module.target_contract != null);
        try std.testing.expectEqual(ir.TargetArch.x86_64, found.module.target_contract.?.arch);
        try std.testing.expectEqualStrings("elf", found.module.target_contract.?.object_format);
        try std.testing.expectEqualStrings(sidecar.semantic_contract_id, found.module.target_contract.?.semantic_contract);
    }
    {
        var load_ctx = try ir.Context.init(alloc);
        defer load_ctx.deinit();
        try std.testing.expectError(error.UnsupportedTargetContract, sidecar.resolve(alloc, &load_ctx, .{
            .object_path = "libanswer.a",
            .sidecar_path = sidecar_path,
            .arch = .aarch64,
            .format = .elf,
        }));
    }
    {
        var load_ctx = try ir.Context.init(alloc);
        defer load_ctx.deinit();
        try std.testing.expectError(error.UnsupportedTargetContract, sidecar.resolve(alloc, &load_ctx, .{
            .object_path = "libanswer.a",
            .sidecar_path = sidecar_path,
            .arch = .x86_64,
            .format = .coff,
        }));
    }
    {
        var load_ctx = try ir.Context.init(alloc);
        defer load_ctx.deinit();
        var wrong_contract = request;
        wrong_contract.semantic_contract = "other-semantics";
        try std.testing.expectError(error.UnsupportedTargetContract, sidecar.resolve(alloc, &load_ctx, wrong_contract));
    }
    {
        var load_ctx = try ir.Context.init(alloc);
        defer load_ctx.deinit();
        var wrong_digest = request;
        var other_digest: sidecar.Digest = undefined;
        @memset(&other_digest, 0x5a);
        wrong_digest.expected_digest = other_digest;
        try std.testing.expectError(error.DigestMismatch, sidecar.resolve(alloc, &load_ctx, wrong_digest));
    }
    {
        var load_ctx = try ir.Context.init(alloc);
        defer load_ctx.deinit();
        try std.testing.expectError(error.SidecarUnavailable, sidecar.resolve(alloc, &load_ctx, .{
            .object_path = "libanswer.a",
            .sidecar_path = "missing.igb",
            .arch = .x86_64,
            .format = .elf,
        }));
    }
    {
        var load_ctx = try ir.Context.init(alloc);
        defer load_ctx.deinit();
        try std.testing.expectError(error.SidecarTooLarge, sidecar.resolve(alloc, &load_ctx, .{
            .object_path = "libanswer.a",
            .sidecar_path = sidecar_path,
            .arch = .x86_64,
            .format = .elf,
            .max_bytes = 8,
        }));
    }
    {
        try tmp.dir.writeFile(io, .{ .sub_path = "broken.igb", .data = bytes[0 .. bytes.len / 2] });
        const broken_path = try std.fs.path.join(alloc, &.{ root, "broken.igb" });
        defer alloc.free(broken_path);
        var load_ctx = try ir.Context.init(alloc);
        defer load_ctx.deinit();
        try std.testing.expectError(error.InvalidSidecar, sidecar.resolve(alloc, &load_ctx, .{
            .object_path = "libanswer.a",
            .sidecar_path = broken_path,
            .arch = .x86_64,
            .format = .elf,
        }));
    }
}
