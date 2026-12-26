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

const SplitPair = struct {
    destination_ctx: ir.Context = undefined,
    source_ctx: ir.Context = undefined,
    destination: *ir.Module = undefined,
    source: *ir.Module = undefined,
    destination_ready: bool = false,
    source_ready: bool = false,

    fn init(self: *SplitPair, source_text: []const u8) !void {
        return self.initWith(destination_source, source_text);
    }

    fn initWith(self: *SplitPair, destination_text: []const u8, source_text: []const u8) !void {
        self.destination_ctx = try ir.Context.init(alloc);
        self.destination_ready = true;
        errdefer self.deinit();
        self.source_ctx = try ir.Context.init(alloc);
        self.source_ready = true;
        self.destination = try text.parseModule(alloc, &self.destination_ctx, destination_text);
        self.source = try text.parseModule(alloc, &self.source_ctx, source_text);
    }

    fn deinit(self: *SplitPair) void {
        if (self.source_ready) self.source_ctx.deinit();
        if (self.destination_ready) self.destination_ctx.deinit();
        self.destination_ready = false;
        self.source_ready = false;
    }
};

test "cross-context import remaps types into the destination context" {
    var pair = SplitPair{};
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
    const clone = imported.imported[0].target;
    const i64_ty = try pair.destination_ctx.typeInt(64);
    try std.testing.expect(clone.ret_type == i64_ty);
    try std.testing.expect(clone.params.items[0].ty == i64_ty);
    try verifier.verifyModule(alloc, pair.destination);
    try opt.optimizeModuleWithOptions(alloc, pair.destination, 2, .{});
    try verifier.verifyModule(alloc, pair.destination);
    const caller = pair.destination.findFunction("caller").?;
    var args = [_]interp.Result{.{
        .ty = i64_ty,
        .bits = @as(u128, 7),
    }};
    const result = try interp.evalFunction(alloc, caller, args[0..1]);
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(u128, 16), @as(u64, @truncate(result.bits)));
}

test "cross-module import rejects local helper calls and local globals" {
    const local_helper_source =
        \\module @src {
        \\local func @helper(%x: i64) -> i64 {
        \\entry:
        \\  %a = add.i64 %x, 1
        \\  ret %a
        \\}
        \\hidden func @leaf(%x: i64) -> i64 {
        \\entry:
        \\  %r = call.i64 @helper(%x)
        \\  ret %r
        \\}
        \\}
        \\
    ;
    var helper_pair = Pair{};
    try helper_pair.init(local_helper_source);
    defer helper_pair.deinit();
    const helper_modules = [_]*ir.Module{ helper_pair.destination, helper_pair.source };
    const environment = manifest_mod.environmentDigest(.x86_64, .elf, .{});
    var helper_index = try summary.Index.build(alloc, &helper_modules);
    defer helper_index.deinit();
    var helper_manifest = try manifest_mod.Manifest.build(alloc, &helper_modules, environment);
    defer helper_manifest.deinit();
    var helper_import = try import_mod.importForModule(
        alloc,
        helper_pair.destination,
        &helper_index,
        &helper_manifest,
        .{},
    );
    defer helper_import.deinit();
    try std.testing.expectEqual(@as(usize, 0), helper_import.imported.len);

    const local_global_source =
        \\module @src {
        \\local global @g: i64 = 1
        \\hidden func @leaf(%x: i64) -> i64 {
        \\entry:
        \\  %p = global.addr @g
        \\  %r = add.i64 %x, 2
        \\  ret %r
        \\}
        \\}
        \\
    ;
    var global_pair = Pair{};
    try global_pair.init(local_global_source);
    defer global_pair.deinit();
    const global_modules = [_]*ir.Module{ global_pair.destination, global_pair.source };
    var global_index = try summary.Index.build(alloc, &global_modules);
    defer global_index.deinit();
    var global_manifest = try manifest_mod.Manifest.build(alloc, &global_modules, environment);
    defer global_manifest.deinit();
    var global_import = try import_mod.importForModule(
        alloc,
        global_pair.destination,
        &global_index,
        &global_manifest,
        .{},
    );
    defer global_import.deinit();
    try std.testing.expectEqual(@as(usize, 0), global_import.imported.len);
}

test "cross-context import keeps global and symbol names alive after source teardown" {
    const destination_text =
        \\module @dest {
        \\func @caller(%x: i64) -> i64 {
        \\entry:
        \\  %r = call.i64 @inc(%x)
        \\  ret %r
        \\}
        \\}
        \\
    ;
    const source_text =
        \\module @src {
        \\hidden global @counter: i64 = 7
        \\hidden func @helper(%x: i64) -> i64 {
        \\entry:
        \\  %a = add.i64 %x, 1
        \\  ret %a
        \\}
        \\hidden func @inc(%x: i64) -> i64 {
        \\entry:
        \\  %p = global.addr @counter
        \\  %old = load.i64 %p, align 8
        \\  %new = add.i64 %old, %x
        \\  store.i64 %p, %new, align 8
        \\  %r = call.i64 @helper(%new)
        \\  ret %r
        \\}
        \\}
        \\
    ;
    var pair = SplitPair{};
    try pair.initWith(destination_text, source_text);
    defer pair.deinit();
    const modules = [_]*ir.Module{ pair.destination, pair.source };
    var index = try summary.Index.build(alloc, &modules);
    const environment = manifest_mod.environmentDigest(.x86_64, .elf, .{});
    var manifest = try manifest_mod.Manifest.build(alloc, &modules, environment);
    var imported = try import_mod.importForModule(alloc, pair.destination, &index, &manifest, .{});
    try std.testing.expectEqual(@as(usize, 1), imported.imported.len);
    const clone = imported.imported[0].target;
    try std.testing.expectEqualStrings("inc", clone.name);
    imported.deinit();
    manifest.deinit();
    index.deinit();
    pair.source_ctx.deinit();
    pair.source_ready = false;

    try verifier.verifyModule(alloc, pair.destination);
    try opt.optimizeModuleWithOptions(alloc, pair.destination, 2, .{});
    try verifier.verifyModule(alloc, pair.destination);
    const global = pair.destination.global_map.get("counter") orelse return error.TestUnexpectedResult;
    try std.testing.expect(global.is_extern);
    try std.testing.expect(global.ty == try pair.destination_ctx.typeInt(64));
    try std.testing.expect(global.module == pair.destination);
    var found_ext = false;
    for (pair.destination.functions.items) |func| {
        for (func.values.items) |value| {
            if (value.op != .call or value.extra != .call) continue;
            switch (value.extra.call.callee) {
                .symbol => |name| if (std.mem.eql(u8, name, "helper")) {
                    found_ext = true;
                },
                else => {},
            }
        }
    }
    try std.testing.expect(found_ext);
}

test "cross-module import skips conflicting or duplicate global definitions" {
    const destination_text =
        \\module @dest {
        \\func @caller(%x: i64) -> i64 {
        \\entry:
        \\  %a = call.i64 @a(%x)
        \\  %b = call.i64 @b(%x)
        \\  %c = call.i64 @c(%x)
        \\  %ab = add.i64 %a, %b
        \\  %r = add.i64 %ab, %c
        \\  ret %r
        \\}
        \\}
        \\
    ;
    const source_a =
        \\module @src_a {
        \\global @g: i64 = 1
        \\hidden func @a(%x: i64) -> i64 {
        \\entry:
        \\  %p = global.addr @g
        \\  %r = add.i64 %x, 2
        \\  ret %r
        \\}
        \\}
        \\
    ;
    const source_b =
        \\module @src_b {
        \\global @g: i32 = 1
        \\hidden func @b(%x: i64) -> i64 {
        \\entry:
        \\  %p = global.addr @g
        \\  %r = add.i64 %x, 3
        \\  ret %r
        \\}
        \\}
        \\
    ;
    const source_c =
        \\module @src_c {
        \\global @g: i64 = 1
        \\hidden func @c(%x: i64) -> i64 {
        \\entry:
        \\  %p = global.addr @g
        \\  %r = add.i64 %x, 4
        \\  ret %r
        \\}
        \\}
        \\
    ;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const destination = try text.parseModule(alloc, &ctx, destination_text);
    const module_a = try text.parseModule(alloc, &ctx, source_a);
    const module_b = try text.parseModule(alloc, &ctx, source_b);
    const module_c = try text.parseModule(alloc, &ctx, source_c);
    const modules = [_]*ir.Module{ destination, module_a, module_b, module_c };
    var index = try summary.Index.build(alloc, &modules);
    defer index.deinit();
    const environment = manifest_mod.environmentDigest(.x86_64, .elf, .{});
    var manifest = try manifest_mod.Manifest.build(alloc, &modules, environment);
    defer manifest.deinit();
    var imported = try import_mod.importForModule(alloc, destination, &index, &manifest, .{});
    defer imported.deinit();
    try std.testing.expectEqual(@as(usize, 1), imported.imported.len);
    try std.testing.expectEqualStrings("a", imported.imported[0].name);
    try std.testing.expect(destination.findFunction("a") != null);
    try std.testing.expect(destination.findFunction("b") == null);
    try std.testing.expect(destination.findFunction("c") == null);
    const global = destination.global_map.get("g") orelse return error.TestUnexpectedResult;
    try std.testing.expect(global.ty == try ctx.typeInt(64));
    try verifier.verifyModule(alloc, destination);
}
