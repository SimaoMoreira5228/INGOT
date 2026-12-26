const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const object = @import("../../../src/emit/mod.zig");
const cache_mod = @import("../../../src/cache/mod.zig");
const manifest_mod = @import("../../../src/manifest/mod.zig");
const fixture = @import("fragment_fixture.zig");

const alloc = fixture.alloc;
const compile = fixture.compile;
const sourceFor = fixture.sourceFor;

const callee_f_source =
    \\func @f0(%x: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 1
    \\  ret %a
    \\}
    \\func @caller(%x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 @f0(%x)
    \\  ret %r
    \\}
    \\
;

const callee_g_source =
    \\func @g0(%x: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 1
    \\  ret %a
    \\}
    \\func @caller(%x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 @g0(%x)
    \\  ret %r
    \\}
    \\
;

test "function fragments match uncached output and reuse unchanged bodies" {
    const source = try sourceFor(alloc, null);
    defer alloc.free(source);
    const changed_source = try sourceFor(alloc, 2);
    defer alloc.free(changed_source);
    const options: object.CompileOptions = .{ .opt_level = 0 };

    var cache = object.FragmentCache.init(alloc);
    defer cache.deinit();

    const uncached = try compile(source, options, null);
    defer alloc.free(uncached);
    const cold = try compile(source, options, &cache);
    defer alloc.free(cold);
    try std.testing.expectEqualSlices(u8, uncached, cold);
    try std.testing.expectEqual(@as(usize, 6), cache.stats.misses);
    try std.testing.expectEqual(@as(usize, 6), cache.stats.writes);
    try std.testing.expectEqual(@as(usize, 0), cache.stats.hits);

    const warm = try compile(source, options, &cache);
    defer alloc.free(warm);
    try std.testing.expectEqualSlices(u8, uncached, warm);
    try std.testing.expectEqual(@as(usize, 6), cache.stats.hits);
    try std.testing.expectEqual(@as(usize, 6), cache.stats.misses);

    const changed_uncached = try compile(changed_source, options, null);
    defer alloc.free(changed_uncached);
    const changed = try compile(changed_source, options, &cache);
    defer alloc.free(changed);
    try std.testing.expectEqualSlices(u8, changed_uncached, changed);
    try std.testing.expectEqual(@as(usize, 11), cache.stats.hits);
    try std.testing.expectEqual(@as(usize, 7), cache.stats.misses);
    try std.testing.expectEqual(@as(usize, 7), cache.stats.writes);
}

test "optimized caller invalidates when its inlined callee changes" {
    const source = try sourceFor(alloc, null);
    defer alloc.free(source);
    const changed_source = try sourceFor(alloc, 2);
    defer alloc.free(changed_source);
    const options: object.CompileOptions = .{ .opt_level = 2 };

    var cache = object.FragmentCache.init(alloc);
    defer cache.deinit();

    const uncached = try compile(source, options, null);
    defer alloc.free(uncached);
    const cold = try compile(source, options, &cache);
    defer alloc.free(cold);
    try std.testing.expectEqualSlices(u8, uncached, cold);

    const warm = try compile(source, options, &cache);
    defer alloc.free(warm);
    try std.testing.expectEqualSlices(u8, uncached, warm);
    try std.testing.expectEqual(@as(usize, 6), cache.stats.hits);

    const changed_uncached = try compile(changed_source, options, null);
    defer alloc.free(changed_uncached);
    const changed = try compile(changed_source, options, &cache);
    defer alloc.free(changed);
    try std.testing.expectEqualSlices(u8, changed_uncached, changed);
    try std.testing.expectEqual(@as(usize, 10), cache.stats.hits);
    try std.testing.expectEqual(@as(usize, 8), cache.stats.misses);
    try std.testing.expectEqual(@as(usize, 8), cache.stats.writes);
}

test "fragment keys distinguish options and callee declarations" {
    const source = try sourceFor(alloc, null);
    defer alloc.free(source);
    const target_options: object.CompileOptions = .{ .opt_level = 0 };
    const pic_options: object.CompileOptions = .{ .opt_level = 0, .pic = true };

    var cache = object.FragmentCache.init(alloc);
    defer cache.deinit();

    const plain_uncached = try compile(source, target_options, null);
    defer alloc.free(plain_uncached);
    const plain = try compile(source, target_options, &cache);
    defer alloc.free(plain);
    try std.testing.expectEqualSlices(u8, plain_uncached, plain);

    const pic_uncached = try compile(source, pic_options, null);
    defer alloc.free(pic_uncached);
    const pic = try compile(source, pic_options, &cache);
    defer alloc.free(pic);
    try std.testing.expectEqualSlices(u8, pic_uncached, pic);
    try std.testing.expectEqual(@as(usize, 0), cache.stats.hits);
    try std.testing.expectEqual(@as(usize, 12), cache.stats.misses);

    const first_uncached = try compile(callee_f_source, target_options, null);
    defer alloc.free(first_uncached);
    const first_bytes = try compile(callee_f_source, target_options, &cache);
    defer alloc.free(first_bytes);
    try std.testing.expectEqualSlices(u8, first_uncached, first_bytes);

    const second_uncached = try compile(callee_g_source, target_options, null);
    defer alloc.free(second_uncached);
    const second_bytes = try compile(callee_g_source, target_options, &cache);
    defer alloc.free(second_bytes);
    try std.testing.expectEqualSlices(u8, second_uncached, second_bytes);
    try std.testing.expectEqual(@as(usize, 0), cache.stats.hits);
    try std.testing.expectEqual(@as(usize, 16), cache.stats.misses);
}

test "object cache shares fragments across edited modules" {
    const source = try sourceFor(alloc, null);
    defer alloc.free(source);
    const changed_source = try sourceFor(alloc, 4);
    defer alloc.free(changed_source);
    const options: object.CompileOptions = .{ .opt_level = 0 };

    var ctx_a = try ir.Context.init(alloc);
    defer ctx_a.deinit();
    const module_a = try text.parseModule(alloc, &ctx_a, source);
    try verifier.verifyModule(alloc, module_a);
    var ctx_b = try ir.Context.init(alloc);
    defer ctx_b.deinit();
    const module_b = try text.parseModule(alloc, &ctx_b, changed_source);
    try verifier.verifyModule(alloc, module_b);

    var cache = try cache_mod.Cache.init(alloc, null);
    defer cache.deinit();

    const uncached = try object.emitObjectBytesForArchFormat(alloc, module_b, options, .x86_64, .elf);
    defer alloc.free(uncached);

    const first = try object.emitObjectBytesForArchFormatCached(alloc, module_a, options, .x86_64, .elf, &cache);
    defer alloc.free(first);
    try std.testing.expectEqual(@as(usize, 6), cache.fragments.stats.misses);
    try std.testing.expectEqual(@as(usize, 6), cache.fragments.stats.writes);

    const second = try object.emitObjectBytesForArchFormatCached(alloc, module_b, options, .x86_64, .elf, &cache);
    defer alloc.free(second);
    try std.testing.expectEqualSlices(u8, uncached, second);
    try std.testing.expectEqual(@as(usize, 5), cache.fragments.stats.hits);
    try std.testing.expectEqual(@as(usize, 7), cache.fragments.stats.misses);
    try std.testing.expectEqual(@as(usize, 7), cache.fragments.stats.writes);

    var ctx_repeat = try ir.Context.init(alloc);
    defer ctx_repeat.deinit();
    const module_repeat = try text.parseModule(alloc, &ctx_repeat, changed_source);
    try verifier.verifyModule(alloc, module_repeat);
    const repeat = try object.emitObjectBytesForArchFormatCached(
        alloc,
        module_repeat,
        options,
        .x86_64,
        .elf,
        &cache,
    );
    defer alloc.free(repeat);
    try std.testing.expectEqualSlices(u8, uncached, repeat);
    try std.testing.expectEqual(@as(usize, 5), cache.fragments.stats.hits);
    try std.testing.expectEqual(@as(usize, 7), cache.fragments.stats.misses);
    try std.testing.expectEqual(@as(usize, 2), cache.stats.misses);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.hits);
}

test "cached fragments preserve traps, relocations and stack maps" {
    const trap_source =
        \\func @sites(%p: ptr, %i: i64, %len: i64) -> void {
        \\entry:
        \\  check.null %p, trap 2
        \\  check.bounds %i, %len, trap 1
        \\  trap 42
        \\}
        \\
    ;
    const gc_source =
        \\gcstrategy "toy" {
        \\  poll: @ingot_gc_poll
        \\  load: @ingot_gc_load_barrier when @ingot_gc_load_barrier_active
        \\  store: @ingot_gc_store_barrier when @ingot_gc_store_barrier_active
        \\}
        \\func @collect(%p: ref, %q: ref, %n: i64) -> ref gc "toy" {
        \\entry:
        \\  %v = call.i64 @ext_call(%n)
        \\  safepoint.poll
        \\  call.void @touch_ref(%p, %q)
        \\  %r = call.ref @make_ref(%p)
        \\  ret %r
        \\}
        \\
    ;
    const options: object.CompileOptions = .{ .opt_level = 0 };

    var cache = object.FragmentCache.init(alloc);
    defer cache.deinit();

    for ([_][]const u8{ trap_source, gc_source }) |source| {
        const uncached = try compile(source, options, null);
        defer alloc.free(uncached);
        const cold = try compile(source, options, &cache);
        defer alloc.free(cold);
        try std.testing.expectEqualSlices(u8, uncached, cold);

        const warm = try compile(source, options, &cache);
        defer alloc.free(warm);
        try std.testing.expectEqualSlices(u8, uncached, warm);
    }
    try std.testing.expectEqual(@as(usize, 2), cache.stats.hits);
    try std.testing.expectEqual(@as(usize, 2), cache.stats.misses);
    try std.testing.expectEqual(@as(usize, 2), cache.stats.writes);
}

test "debug objects bypass fragment caching" {
    const source = try sourceFor(alloc, null);
    defer alloc.free(source);
    const options: object.CompileOptions = .{ .opt_level = 1, .debug_info = true };

    var cache = object.FragmentCache.init(alloc);
    defer cache.deinit();

    const uncached = try compile(source, options, null);
    defer alloc.free(uncached);
    const cached = try compile(source, options, &cache);
    defer alloc.free(cached);
    try std.testing.expectEqualSlices(u8, uncached, cached);
    try std.testing.expectEqual(@as(usize, 0), cache.stats.entries);
}

test "per-function parallel compilation matches serial output and reuses fragments" {
    const gpa = std.heap.c_allocator;
    const source = try fixture.sourceFor(gpa, null);
    defer gpa.free(source);
    const options: object.CompileOptions = .{ .opt_level = 1 };

    const serial = try fixture.compileWithAllocator(gpa, source, options, null);
    defer gpa.free(serial);
    const parallel = try fixture.compileWithFunctionOptions(gpa, source, options, .{ .workers = 4 });
    defer gpa.free(parallel);
    try std.testing.expectEqualSlices(u8, serial, parallel);

    var cache = object.FragmentCache.init(gpa);
    defer cache.deinit();
    const cold = try fixture.compileWithFunctionOptions(gpa, source, options, .{
        .fragments = &cache,
        .workers = 4,
    });
    defer gpa.free(cold);
    try std.testing.expectEqualSlices(u8, serial, cold);
    try std.testing.expectEqual(@as(usize, 6), cache.stats.misses);
    try std.testing.expectEqual(@as(usize, 6), cache.stats.writes);
    try std.testing.expectEqual(@as(usize, 0), cache.stats.hits);

    const warm = try fixture.compileWithFunctionOptions(gpa, source, options, .{
        .fragments = &cache,
        .workers = 4,
    });
    defer gpa.free(warm);
    try std.testing.expectEqualSlices(u8, serial, warm);
    try std.testing.expectEqual(@as(usize, 6), cache.stats.hits);
    try std.testing.expectEqual(@as(usize, 6), cache.stats.misses);
}

test "manifest invalidation blocks selective fragment import for affected callers" {
    const gpa = std.heap.c_allocator;
    const source_a =
        \\func @leaf(%x: i64) -> i64 {
        \\entry:
        \\  %r = add.i64 %x, 1
        \\  ret %r
        \\}
        \\func @caller(%x: i64) -> i64 {
        \\entry:
        \\  %r = call.i64 @leaf(%x)
        \\  ret %r
        \\}
        \\
    ;
    const source_b =
        \\func @leaf(%x: i64) -> i64 {
        \\entry:
        \\  %r = sdiv.i64 %x, %x
        \\  ret %r
        \\}
        \\func @caller(%x: i64) -> i64 {
        \\entry:
        \\  %r = call.i64 @leaf(%x)
        \\  ret %r
        \\}
        \\
    ;
    const options: object.CompileOptions = .{ .opt_level = 0 };
    const environment = manifest_mod.environmentDigest(.x86_64, .elf, options);

    var ctx_a = try ir.Context.init(gpa);
    defer ctx_a.deinit();
    const module_a = try text.parseModule(gpa, &ctx_a, source_a);
    try verifier.verifyModule(gpa, module_a);
    var manifest_a = try manifest_mod.Manifest.build(gpa, &.{module_a}, environment);
    defer manifest_a.deinit();

    var ctx_b = try ir.Context.init(gpa);
    defer ctx_b.deinit();
    const module_b = try text.parseModule(gpa, &ctx_b, source_b);
    try verifier.verifyModule(gpa, module_b);
    var manifest_b = try manifest_mod.Manifest.build(gpa, &.{module_b}, environment);
    defer manifest_b.deinit();

    var changes = try manifest_a.diff(gpa, &manifest_b);
    defer changes.deinit();
    const blocked = try changes.blockedFunctions(gpa, 0, 2);
    defer gpa.free(blocked);
    try std.testing.expect(blocked[0]);
    try std.testing.expect(blocked[1]);

    const uncached_b = try fixture.compileWithAllocator(gpa, source_b, options, null);
    defer gpa.free(uncached_b);

    var cache = object.FragmentCache.init(gpa);
    defer cache.deinit();
    const cold_a = try fixture.compileWithFunctionOptions(gpa, source_a, options, .{
        .fragments = &cache,
        .workers = 2,
    });
    defer gpa.free(cold_a);
    try std.testing.expectEqual(@as(usize, 2), cache.stats.misses);

    const blocked_b = try fixture.compileWithFunctionOptions(gpa, source_b, options, .{
        .fragments = &cache,
        .workers = 2,
        .blocked_functions = blocked,
    });
    defer gpa.free(blocked_b);
    try std.testing.expectEqualSlices(u8, uncached_b, blocked_b);
    try std.testing.expectEqual(@as(usize, 0), cache.stats.hits);
    try std.testing.expectEqual(@as(usize, 2), cache.stats.misses);
    try std.testing.expectEqual(@as(usize, 3), cache.stats.writes);

    const unblocked_b = try fixture.compileWithFunctionOptions(gpa, source_b, options, .{
        .fragments = &cache,
        .workers = 2,
    });
    defer gpa.free(unblocked_b);
    try std.testing.expectEqualSlices(u8, uncached_b, unblocked_b);
    try std.testing.expect(cache.stats.hits >= 1);
}

test "manifest invalidation imports only unaffected function fragments" {
    const gpa = std.heap.c_allocator;
    const source_a = try fixture.sourceFor(gpa, null);
    defer gpa.free(source_a);
    const source_b = try fixture.sourceFor(gpa, 1);
    defer gpa.free(source_b);
    const options: object.CompileOptions = .{ .opt_level = 0 };
    const environment = manifest_mod.environmentDigest(.x86_64, .elf, options);

    var ctx_a = try ir.Context.init(gpa);
    defer ctx_a.deinit();
    const module_a = try text.parseModule(gpa, &ctx_a, source_a);
    try verifier.verifyModule(gpa, module_a);
    var manifest_a = try manifest_mod.Manifest.build(gpa, &.{module_a}, environment);
    defer manifest_a.deinit();

    var ctx_b = try ir.Context.init(gpa);
    defer ctx_b.deinit();
    const module_b = try text.parseModule(gpa, &ctx_b, source_b);
    try verifier.verifyModule(gpa, module_b);
    var manifest_b = try manifest_mod.Manifest.build(gpa, &.{module_b}, environment);
    defer manifest_b.deinit();

    var changes = try manifest_a.diff(gpa, &manifest_b);
    defer changes.deinit();
    const blocked = try changes.blockedFunctions(gpa, 0, 6);
    defer gpa.free(blocked);
    try std.testing.expect(!blocked[0]);
    try std.testing.expect(blocked[1]);
    try std.testing.expect(!blocked[2]);
    try std.testing.expect(!blocked[3]);
    try std.testing.expect(!blocked[4]);
    try std.testing.expect(!blocked[5]);

    const uncached_b = try fixture.compileWithAllocator(gpa, source_b, options, null);
    defer gpa.free(uncached_b);

    var cache = object.FragmentCache.init(gpa);
    defer cache.deinit();
    const cold_a = try fixture.compileWithFunctionOptions(gpa, source_a, options, .{
        .fragments = &cache,
        .workers = 4,
    });
    defer gpa.free(cold_a);

    const mixed_b = try fixture.compileWithFunctionOptions(gpa, source_b, options, .{
        .fragments = &cache,
        .workers = 4,
        .blocked_functions = blocked,
    });
    defer gpa.free(mixed_b);
    try std.testing.expectEqualSlices(u8, uncached_b, mixed_b);
    try std.testing.expectEqual(@as(usize, 5), cache.stats.hits);
    try std.testing.expectEqual(@as(usize, 6), cache.stats.misses);
    try std.testing.expectEqual(@as(usize, 7), cache.stats.writes);
}
