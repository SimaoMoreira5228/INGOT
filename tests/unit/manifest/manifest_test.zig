const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const object_types = @import("../../../src/emit/types.zig");
const manifest = @import("../../../src/manifest/mod.zig");

const alloc = std.testing.allocator;

const caller_source =
    \\func @caller(%p: ptr) -> i64 {
    \\entry:
    \\  %v = call.i64 @leaf(%p)
    \\  ret %v
    \\}
    \\
;

const leaf_load_source =
    \\func @leaf(%p: ptr) -> i64 {
    \\entry:
    \\  %v = load.i64 %p, align 8
    \\  ret %v
    \\}
    \\
;

const leaf_add_one_source =
    \\func @leaf(%p: ptr) -> i64 {
    \\entry:
    \\  %v = const.i64 1
    \\  ret %v
    \\}
    \\
;

const leaf_add_two_source =
    \\func @leaf(%p: ptr) -> i64 {
    \\entry:
    \\  %v = const.i64 2
    \\  ret %v
    \\}
    \\
;

const World = struct {
    ctx: ir.Context,
    modules: [3]*ir.Module = undefined,
    count: usize = 0,

    fn init(allocator: std.mem.Allocator, sources: []const []const u8) !World {
        var world = World{ .ctx = try ir.Context.init(allocator) };
        errdefer world.ctx.deinit();
        for (sources) |source| {
            const parsed = try text.parseModule(allocator, &world.ctx, source);
            try verifier.verifyModule(allocator, parsed);
            world.modules[world.count] = parsed;
            world.count += 1;
        }
        return world;
    }

    fn deinit(self: *World) void {
        self.ctx.deinit();
    }

    fn slice(self: *World) []const *ir.Module {
        return self.modules[0..self.count];
    }
};

fn buildManifest(world: *World, options: object_types.CompileOptions) !manifest.Manifest {
    const environment = manifest.environmentDigest(.x86_64, .elf, options);
    return manifest.Manifest.build(alloc, world.slice(), environment);
}

test "manifest round trips module summaries and call dependencies" {
    var world = try World.init(alloc, &.{ caller_source, leaf_load_source });
    defer world.deinit();
    var built = try buildManifest(&world, .{});
    defer built.deinit();

    try std.testing.expectEqual(@as(usize, 2), built.modules.len);
    const caller = built.modules[0].functions[0];
    try std.testing.expectEqualStrings("caller", caller.name);
    try std.testing.expectEqual(@as(usize, 1), caller.dependencies.len);
    try std.testing.expectEqualStrings("leaf", caller.dependencies[0].symbol);
    try std.testing.expectEqual(manifest.DependencyState.resolved, caller.dependencies[0].state);
    try std.testing.expect(caller.effects.reads_memory);
    const leaf = built.modules[1].functions[0];
    try std.testing.expect(leaf.effects.reads_memory);
    try std.testing.expect(!std.mem.eql(u8, &caller.body_hash, &leaf.body_hash));

    const encoded = try built.encode(alloc);
    defer alloc.free(encoded);
    var decoded = try manifest.Manifest.decode(alloc, encoded);
    defer decoded.deinit();
    try std.testing.expectEqualSlices(u8, &built.environment, &decoded.environment);
    try std.testing.expectEqual(@as(usize, 2), decoded.modules.len);
    try std.testing.expectEqualStrings("caller", decoded.modules[0].functions[0].name);
    try std.testing.expectEqualSlices(
        u8,
        &built.modules[0].functions[0].body_hash,
        &decoded.modules[0].functions[0].body_hash,
    );
    try std.testing.expectEqualSlices(
        u8,
        &built.modules[0].functions[0].summary_hash,
        &decoded.modules[0].functions[0].summary_hash,
    );
    try std.testing.expectEqualSlices(
        u8,
        &built.modules[0].functions[0].dependencies[0].fingerprint,
        &decoded.modules[0].functions[0].dependencies[0].fingerprint,
    );
    const reencoded = try decoded.encode(alloc);
    defer alloc.free(reencoded);
    try std.testing.expectEqualSlices(u8, encoded, reencoded);
}

test "manifest rejects corrupt or malformed encodings" {
    var world = try World.init(alloc, &.{caller_source});
    defer world.deinit();
    var built = try buildManifest(&world, .{});
    defer built.deinit();
    const encoded = try built.encode(alloc);
    defer alloc.free(encoded);

    try std.testing.expectError(error.UnexpectedEof, manifest.Manifest.decode(alloc, encoded[0..8]));
    const bad_magic = try alloc.dupe(u8, encoded);
    defer alloc.free(bad_magic);
    bad_magic[0] = 'X';
    try std.testing.expectError(error.InvalidMagic, manifest.Manifest.decode(alloc, bad_magic));

    const bad_version = try alloc.dupe(u8, encoded);
    defer alloc.free(bad_version);
    bad_version[4] = 99;
    try std.testing.expectError(error.UnsupportedVersion, manifest.Manifest.decode(alloc, bad_version));

    const corrupt = try alloc.dupe(u8, encoded);
    defer alloc.free(corrupt);
    corrupt[corrupt.len - 1] ^= 0x55;
    try std.testing.expectError(error.CorruptManifest, manifest.Manifest.decode(alloc, corrupt));
}

test "manifest invalidation separates body changes from summary and dependency changes" {
    var original_world = try World.init(alloc, &.{ caller_source, leaf_add_one_source });
    defer original_world.deinit();
    var original = try buildManifest(&original_world, .{});
    defer original.deinit();

    var body_world = try World.init(alloc, &.{ caller_source, leaf_add_two_source });
    defer body_world.deinit();
    var body_manifest = try buildManifest(&body_world, .{});
    defer body_manifest.deinit();
    var body_changes = try original.diff(alloc, &body_manifest);
    defer body_changes.deinit();
    try std.testing.expect(!body_changes.environment_changed);
    try std.testing.expect(!body_changes.moduleInvalid(0));
    try std.testing.expect(body_changes.moduleInvalid(1));
    try std.testing.expectEqual(@as(usize, 1), body_changes.invalid_modules);
    try std.testing.expectEqual(@as(usize, 1), body_changes.invalid_functions);
    const leaf_change = body_changes.modules[1].functions[0];
    try std.testing.expect(leaf_change.body_changed);
    try std.testing.expect(!leaf_change.summary_changed);
    try std.testing.expect(!leaf_change.dependency_changed);
    try std.testing.expect(!body_changes.modules[0].functions[0].dependency_changed);

    var summary_world = try World.init(alloc, &.{ caller_source, leaf_load_source });
    defer summary_world.deinit();
    var summary_manifest = try buildManifest(&summary_world, .{});
    defer summary_manifest.deinit();
    var summary_changes = try original.diff(alloc, &summary_manifest);
    defer summary_changes.deinit();
    try std.testing.expect(summary_changes.moduleInvalid(0));
    try std.testing.expect(summary_changes.moduleInvalid(1));
    try std.testing.expect(summary_changes.modules[0].functions[0].dependency_changed);
    try std.testing.expect(summary_changes.modules[1].functions[0].summary_changed);
    const caller = original.modules[0].functions[0];
    try std.testing.expect(!std.mem.eql(u8, &caller.dependencies[0].fingerprint, &summary_manifest.modules[0].functions[0].dependencies[0].fingerprint));
}

test "manifest invalidation tracks unresolved resolution and environment changes" {
    var resolved_world = try World.init(alloc, &.{ caller_source, leaf_add_one_source });
    defer resolved_world.deinit();
    var resolved = try buildManifest(&resolved_world, .{});
    defer resolved.deinit();

    var missing_world = try World.init(alloc, &.{caller_source});
    defer missing_world.deinit();
    var missing_manifest = try buildManifest(&missing_world, .{});
    defer missing_manifest.deinit();
    var missing_changes = try resolved.diff(alloc, &missing_manifest);
    defer missing_changes.deinit();
    try std.testing.expect(missing_changes.moduleInvalid(0));
    try std.testing.expectEqual(manifest.DependencyState.missing, missing_manifest.modules[0].functions[0].dependencies[0].state);
    try std.testing.expect(missing_changes.modules[0].functions[0].dependency_changed);

    var duplicate_world = try World.init(alloc, &.{ caller_source, leaf_add_one_source, leaf_add_two_source });
    defer duplicate_world.deinit();
    var duplicate_manifest = try buildManifest(&duplicate_world, .{});
    defer duplicate_manifest.deinit();
    var ambiguous_changes = try resolved.diff(alloc, &duplicate_manifest);
    defer ambiguous_changes.deinit();
    try std.testing.expect(ambiguous_changes.moduleInvalid(0));
    try std.testing.expectEqual(manifest.DependencyState.ambiguous, duplicate_manifest.modules[0].functions[0].dependencies[0].state);

    var other_options = try buildManifest(&resolved_world, .{ .opt_level = 2 });
    defer other_options.deinit();
    var environment_changes = try resolved.diff(alloc, &other_options);
    defer environment_changes.deinit();
    try std.testing.expect(environment_changes.environment_changed);
    try std.testing.expect(environment_changes.moduleInvalid(0));
    try std.testing.expect(environment_changes.moduleInvalid(1));
    try std.testing.expectEqual(@as(usize, 2), environment_changes.invalid_modules);
}
