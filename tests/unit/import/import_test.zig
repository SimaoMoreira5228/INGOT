const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const summary = @import("../../../src/summary/mod.zig");
const manifest_mod = @import("../../../src/manifest/mod.zig");
const import_mod = @import("../../../src/import/mod.zig");
const opt = @import("../../../src/opt/mod.zig");
const interp = @import("../../../src/interp/mod.zig");
const session_mod = @import("../../../src/session/mod.zig");
const object = @import("../../../src/emit/mod.zig");

const alloc = std.testing.allocator;

const destination_source =
    \\module @dest {
    \\func @caller(%x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 @leaf(%x)
    \\  ret %r
    \\}
    \\func @other(%x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 @public_leaf(%x)
    \\  ret %r
    \\}
    \\}
    \\
;

const source_one =
    \\module @src {
    \\hidden func @leaf(%x: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 1
    \\  %b = mul.i64 %a, 2
    \\  ret %b
    \\}
    \\func @public_leaf(%x: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 3
    \\  ret %a
    \\}
    \\}
    \\
;

const source_two =
    \\module @src {
    \\hidden func @leaf(%x: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 4
    \\  %b = mul.i64 %a, 2
    \\  ret %b
    \\}
    \\func @public_leaf(%x: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 3
    \\  ret %a
    \\}
    \\}
    \\
;

const Pair = struct {
    ctx: ir.Context = undefined,
    destination: *ir.Module = undefined,
    source: *ir.Module = undefined,
    initialized: bool = false,

    fn init(self: *Pair, source_text: []const u8) !void {
        self.ctx = try ir.Context.init(alloc);
        self.initialized = true;
        errdefer self.deinit();
        self.destination = try text.parseModule(alloc, &self.ctx, destination_source);
        self.source = try text.parseModule(alloc, &self.ctx, source_text);
    }

    fn deinit(self: *Pair) void {
        if (!self.initialized) return;
        self.ctx.deinit();
        self.initialized = false;
    }
};

test "cross-module import selects explained small non-preemptible functions" {
    var pair = Pair{};
    try pair.init(source_one);
    defer pair.deinit();
    const modules = [_]*ir.Module{ pair.destination, pair.source };
    var index = try summary.Index.build(alloc, &modules);
    defer index.deinit();
    const environment = manifest_mod.environmentDigest(.x86_64, .elf, .{});
    var manifest = try manifest_mod.Manifest.build(alloc, &modules, environment);
    defer manifest.deinit();

    var imported = try import_mod.importForModule(alloc, pair.destination, &index, &manifest, .{});
    defer imported.deinit();
    try std.testing.expectEqual(@as(usize, 1), imported.imported.len);
    try std.testing.expectEqualStrings("leaf", imported.imported[0].name);
    const clone = pair.destination.findFunction("leaf").?;
    try std.testing.expectEqual(ir.Linkage.available, clone.linkage);
    try std.testing.expect(pair.destination.findFunction("public_leaf") == null);
    try std.testing.expect(pair.source.findFunction("leaf") != null);

    try verifier.verifyModule(alloc, pair.destination);
    try opt.optimizeModuleWithOptions(alloc, pair.destination, 2, .{});
    try verifier.verifyModule(alloc, pair.destination);
    const caller = pair.destination.findFunction("caller").?;
    var calls: usize = 0;
    for (caller.values.items) |value| {
        if (value.op == .call) calls += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), calls);
    const other = pair.destination.findFunction("other").?;
    var symbol_calls: usize = 0;
    for (other.values.items) |value| {
        if (value.op != .call or value.extra != .call) continue;
        if (value.extra.call.callee == .symbol) symbol_calls += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), symbol_calls);

    const i64_ty = try pair.ctx.typeInt(64);
    var args = [_]interp.Result{.{
        .ty = i64_ty,
        .bits = @as(u128, 5),
    }};
    const result = try interp.evalFunction(alloc, caller, args[0..1]);
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(u128, 12), @as(u64, @truncate(result.bits)));
}

test "cross-module import rejects stale manifests and respects limits" {
    var old_pair = Pair{};
    try old_pair.init(source_one);
    defer old_pair.deinit();
    const old_modules = [_]*ir.Module{ old_pair.destination, old_pair.source };
    const environment = manifest_mod.environmentDigest(.x86_64, .elf, .{});
    var old_manifest = try manifest_mod.Manifest.build(alloc, &old_modules, environment);
    defer old_manifest.deinit();

    var new_pair = Pair{};
    try new_pair.init(source_two);
    defer new_pair.deinit();
    const new_modules = [_]*ir.Module{ new_pair.destination, new_pair.source };
    var new_index = try summary.Index.build(alloc, &new_modules);
    defer new_index.deinit();
    try std.testing.expectError(
        error.ManifestMismatch,
        import_mod.importForModule(alloc, new_pair.destination, &new_index, &old_manifest, .{}),
    );

    var second_pair = Pair{};
    try second_pair.init(source_one);
    defer second_pair.deinit();
    const second_modules = [_]*ir.Module{ second_pair.destination, second_pair.source };
    var second_index = try summary.Index.build(alloc, &second_modules);
    defer second_index.deinit();
    var second_manifest = try manifest_mod.Manifest.build(alloc, &second_modules, environment);
    defer second_manifest.deinit();
    var zero = try import_mod.importForModule(alloc, second_pair.destination, &second_index, &second_manifest, .{
        .limits = .{ .max_imports = 0 },
    });
    defer zero.deinit();
    try std.testing.expectEqual(@as(usize, 0), zero.imported.len);
    var small = try import_mod.importForModule(alloc, second_pair.destination, &second_index, &second_manifest, .{
        .limits = .{ .max_instructions = 1 },
    });
    defer small.deinit();
    try std.testing.expectEqual(@as(usize, 0), small.imported.len);
}

test "session imports across modules and compiles with fragment cache" {
    var pair = Pair{};
    try pair.init(source_one);
    defer pair.deinit();
    var cache = object.FragmentCache.init(alloc);
    defer cache.deinit();
    const options = session_mod.ExecuteOptions{
        .compile_options = .{ .opt_level = 2 },
        .fragments = &cache,
        .function_workers = 1,
    };
    var session = session_mod.Session.init(alloc, .{
        .max_workers = 1,
        .max_batch_instructions = 100_000,
        .max_memory_bytes = 16 * 1024 * 1024,
    });
    defer session.deinit();
    try session.addModule(pair.destination);
    try session.addModule(pair.source);
    const total = try session.importCrossModule(options, .{});
    try std.testing.expectEqual(@as(usize, 1), total);
    var result = try session.execute(options);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 2), result.outputs.len);
    for (result.outputs) |output| {
        try std.testing.expect(output.bytes.len > 64);
        try std.testing.expectEqual(@as(u8, 0x7f), output.bytes[0]);
    }
    try std.testing.expect(cache.stats.misses > 0);
}

test "manifest invalidation and fragment cache track imported bodies" {
    const options = session_mod.ExecuteOptions{
        .compile_options = .{ .opt_level = 2 },
        .function_workers = 1,
    };
    var old_pair = Pair{};
    try old_pair.init(source_one);
    defer old_pair.deinit();
    var cache = object.FragmentCache.init(alloc);
    defer cache.deinit();
    var old_options = options;
    old_options.fragments = &cache;
    var old_session = session_mod.Session.init(alloc, .{
        .max_workers = 1,
        .max_batch_instructions = 100_000,
        .max_memory_bytes = 16 * 1024 * 1024,
    });
    defer old_session.deinit();
    try old_session.addModule(old_pair.destination);
    try old_session.addModule(old_pair.source);
    try std.testing.expectEqual(@as(usize, 1), try old_session.importCrossModule(old_options, .{}));
    var old_manifest = try old_session.manifest(old_options);
    defer old_manifest.deinit();
    var old_result = try old_session.execute(old_options);
    defer old_result.deinit();
    try std.testing.expect(cache.stats.misses > 0);

    var new_pair = Pair{};
    try new_pair.init(source_two);
    defer new_pair.deinit();
    var new_options = options;
    new_options.fragments = &cache;
    var new_session = session_mod.Session.init(alloc, .{
        .max_workers = 1,
        .max_batch_instructions = 100_000,
        .max_memory_bytes = 16 * 1024 * 1024,
    });
    defer new_session.deinit();
    try new_session.addModule(new_pair.destination);
    try new_session.addModule(new_pair.source);
    try std.testing.expectEqual(@as(usize, 1), try new_session.importCrossModule(new_options, .{}));
    var changes = try new_session.invalidate(&old_manifest, new_options);
    defer changes.deinit();
    try std.testing.expect(changes.moduleInvalid(0));
    try std.testing.expect(changes.moduleInvalid(1));
    const hits_before = cache.stats.hits;
    var result = try new_session.executeIncremental(new_options, &old_manifest, old_result.outputs);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 2), result.outputs.len);
    try std.testing.expect(cache.stats.hits > hits_before);
}
