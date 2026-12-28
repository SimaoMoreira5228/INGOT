const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const object = @import("../../../src/emit/mod.zig");
const cache_mod = @import("../../../src/cache/mod.zig");

const alloc = std.testing.allocator;
const io = std.testing.io;
const sum_source = @embedFile("../../ir/sum.ig");
const explain_source = @embedFile("../../ir/explain.ig");
const fact_source = @embedFile("../../ir/fact.ig");

fn emitFresh(
    source: []const u8,
    options: object.CompileOptions,
    arch: object.Arch,
    format: object.ObjectFormat,
) ![]u8 {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    try verifier.verifyModule(alloc, module);
    return object.emitObjectBytesForArchFormat(alloc, module, options, arch, format);
}

fn emitCachedFresh(
    source: []const u8,
    options: object.CompileOptions,
    arch: object.Arch,
    format: object.ObjectFormat,
    cache: ?*cache_mod.Cache,
) ![]u8 {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    try verifier.verifyModule(alloc, module);
    return object.emitObjectBytesForArchFormatCached(alloc, module, options, arch, format, cache);
}

fn keyFor(
    source: []const u8,
    options: object.CompileOptions,
    arch: object.Arch,
    format: object.ObjectFormat,
) !cache_mod.Key {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    try verifier.verifyModule(alloc, module);
    return cache_mod.computeObjectKey(alloc, module, options, arch, format);
}

fn expectedEntryPath(directory: []const u8, key: *const cache_mod.Key) ![]u8 {
    var name_buffer: [cache_mod.key_len + ".igoc".len]u8 = undefined;
    const filename = try std.fmt.bufPrint(&name_buffer, "{s}.igoc", .{key[0..]});
    return std.fs.path.join(alloc, &.{ directory, key[0..2], filename });
}

test "cached emit hits on repeat and matches uncached output without mutating module" {
    var cache = try cache_mod.Cache.init(alloc, null);
    defer cache.deinit();
    const options: object.CompileOptions = .{ .opt_level = 2 };

    const uncached = try emitFresh(explain_source, options, .x86_64, .elf);
    defer alloc.free(uncached);

    const miss_bytes = try emitCachedFresh(explain_source, options, .x86_64, .elf, &cache);
    defer alloc.free(miss_bytes);
    try std.testing.expectEqualSlices(u8, uncached, miss_bytes);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.misses);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.writes);
    try std.testing.expectEqual(@as(usize, 0), cache.stats.hits);

    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, explain_source);
    try verifier.verifyModule(alloc, module);
    const before = try text.printModule(alloc, module);
    defer alloc.free(before);

    const hit_bytes = try object.emitObjectBytesForArchFormatCached(
        alloc,
        module,
        options,
        .x86_64,
        .elf,
        &cache,
    );
    defer alloc.free(hit_bytes);
    const after = try text.printModule(alloc, module);
    defer alloc.free(after);

    try std.testing.expectEqualSlices(u8, uncached, hit_bytes);
    try std.testing.expectEqualStrings(before, after);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.hits);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.misses);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.writes);
}

test "cached emit with null cache matches uncached emission" {
    const options: object.CompileOptions = .{ .opt_level = 2 };
    const uncached = try emitFresh(sum_source, options, .x86_64, .elf);
    defer alloc.free(uncached);
    const plain = try emitCachedFresh(sum_source, options, .x86_64, .elf, null);
    defer alloc.free(plain);
    try std.testing.expectEqualSlices(u8, uncached, plain);
}

test "cached emit keys distinguish options targets formats and hardening" {
    var cache = try cache_mod.Cache.init(alloc, null);
    defer cache.deinit();
    const baseline_options: object.CompileOptions = .{ .opt_level = 2 };

    const baseline = try emitCachedFresh(sum_source, baseline_options, .x86_64, .elf, &cache);
    defer alloc.free(baseline);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.misses);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.writes);

    const cues = [_]struct {
        options: object.CompileOptions,
        arch: object.Arch,
        format: object.ObjectFormat,
    }{
        .{ .options = .{ .opt_level = 1 }, .arch = .x86_64, .format = .elf },
        .{ .options = .{ .opt_level = 2, .debug_info = true }, .arch = .x86_64, .format = .elf },
        .{ .options = .{ .opt_level = 2, .features = .{ .avx2 = true } }, .arch = .x86_64, .format = .elf },
        .{
            .options = .{ .opt_level = 2, .hardening = .{ .cet = false } },
            .arch = .x86_64,
            .format = .elf,
        },
        .{
            .options = .{ .opt_level = 2, .hardening = .{ .stack_clash = false } },
            .arch = .x86_64,
            .format = .elf,
        },
        .{
            .options = .{ .opt_level = 2, .hardening = .{ .init_locals_zero = true } },
            .arch = .x86_64,
            .format = .elf,
        },
        .{
            .options = .{ .opt_level = 2, .hardening = .{ .clear_call_clobbered = true } },
            .arch = .x86_64,
            .format = .elf,
        },
        .{
            .options = .{ .opt_level = 2, .hardening = .{
                .init_locals_zero = true,
                .clear_call_clobbered = true,
            } },
            .arch = .x86_64,
            .format = .elf,
        },
        .{ .options = baseline_options, .arch = .aarch64, .format = .elf },
        .{ .options = baseline_options, .arch = .riscv64, .format = .elf },
        .{ .options = baseline_options, .arch = .x86_64, .format = .coff },
        .{ .options = baseline_options, .arch = .aarch64, .format = .coff },
        .{ .options = baseline_options, .arch = .x86_64, .format = .rdi },
    };

    var expected_misses: usize = 1;
    var expected_writes: usize = 1;
    for (cues) |cue| {
        const uncached = try emitFresh(sum_source, cue.options, cue.arch, cue.format);
        defer alloc.free(uncached);
        const cached = try emitCachedFresh(
            sum_source,
            cue.options,
            cue.arch,
            cue.format,
            &cache,
        );
        defer alloc.free(cached);
        try std.testing.expectEqualSlices(u8, uncached, cached);

        expected_misses += 1;
        expected_writes += 1;
        try std.testing.expectEqual(expected_misses, cache.stats.misses);
        try std.testing.expectEqual(expected_writes, cache.stats.writes);
        try std.testing.expectEqual(@as(usize, 0), cache.stats.hits);
    }
}

test "rdi cache keys use the effective debug option" {
    var cache = try cache_mod.Cache.init(alloc, null);
    defer cache.deinit();
    const plain_options: object.CompileOptions = .{ .opt_level = 2, .debug_info = false };
    const debug_options: object.CompileOptions = .{ .opt_level = 2, .debug_info = true };

    const first = try emitCachedFresh(sum_source, plain_options, .x86_64, .rdi, &cache);
    defer alloc.free(first);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.misses);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.writes);

    const second = try emitCachedFresh(sum_source, debug_options, .x86_64, .rdi, &cache);
    defer alloc.free(second);
    try std.testing.expectEqualSlices(u8, first, second);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.hits);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.misses);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.writes);

    const uncached = try emitFresh(sum_source, debug_options, .x86_64, .rdi);
    defer alloc.free(uncached);
    try std.testing.expectEqualSlices(u8, uncached, second);
}

test "different source misses while previous entry stays cached" {
    var cache = try cache_mod.Cache.init(alloc, null);
    defer cache.deinit();
    const options: object.CompileOptions = .{ .opt_level = 2 };

    const first = try emitCachedFresh(sum_source, options, .x86_64, .elf, &cache);
    defer alloc.free(first);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.misses);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.writes);

    const changed = try emitCachedFresh(fact_source, options, .x86_64, .elf, &cache);
    defer alloc.free(changed);
    try std.testing.expectEqual(@as(usize, 2), cache.stats.misses);
    try std.testing.expectEqual(@as(usize, 2), cache.stats.writes);
    try std.testing.expect(!std.mem.eql(u8, first, changed));

    const repeated = try emitCachedFresh(sum_source, options, .x86_64, .elf, &cache);
    defer alloc.free(repeated);
    try std.testing.expectEqualSlices(u8, first, repeated);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.hits);
    try std.testing.expectEqual(@as(usize, 2), cache.stats.misses);
    try std.testing.expectEqual(@as(usize, 2), cache.stats.writes);
}

test "corrupt persistent entry falls back to uncached emission and rewrites" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path_buffer);
    const root = try alloc.dupe(u8, path_buffer[0..len]);
    defer alloc.free(root);
    const cache_dir = try std.fs.path.join(alloc, &.{ root, "cache" });
    defer alloc.free(cache_dir);

    const options: object.CompileOptions = .{ .opt_level = 2 };
    const key = try keyFor(sum_source, options, .x86_64, .elf);
    const uncached = try emitFresh(sum_source, options, .x86_64, .elf);
    defer alloc.free(uncached);

    var cache = try cache_mod.Cache.init(alloc, cache_dir);
    defer cache.deinit();

    const first = try emitCachedFresh(sum_source, options, .x86_64, .elf, &cache);
    defer alloc.free(first);
    try std.testing.expectEqualSlices(u8, uncached, first);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.misses);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.writes);

    const entry_path = try expectedEntryPath(cache_dir, &key);
    defer alloc.free(entry_path);
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, entry_path, alloc, .limited(1024 * 1024));
    defer alloc.free(raw);
    raw[raw.len - 1] ^= 0x01;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = raw });

    const recovered = try emitCachedFresh(sum_source, options, .x86_64, .elf, &cache);
    defer alloc.free(recovered);
    try std.testing.expectEqualSlices(u8, uncached, recovered);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.corrupt);
    try std.testing.expectEqual(@as(usize, 2), cache.stats.misses);
    try std.testing.expectEqual(@as(usize, 2), cache.stats.writes);

    const repaired = (try cache.get(&key)).?;
    defer alloc.free(repaired);
    try std.testing.expectEqualSlices(u8, uncached, repaired);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.hits);

    const third = try emitCachedFresh(sum_source, options, .x86_64, .elf, &cache);
    defer alloc.free(third);
    try std.testing.expectEqualSlices(u8, uncached, third);
    try std.testing.expectEqual(@as(usize, 2), cache.stats.hits);
    try std.testing.expectEqual(@as(usize, 2), cache.stats.writes);
}

test "cached emission is deterministic across targets and optimization levels" {
    const targets = [_]struct {
        arch: object.Arch,
        format: object.ObjectFormat,
    }{
        .{ .arch = .x86_64, .format = .elf },
        .{ .arch = .aarch64, .format = .elf },
        .{ .arch = .riscv64, .format = .elf },
        .{ .arch = .x86_64, .format = .coff },
        .{ .arch = .aarch64, .format = .coff },
    };
    const levels = [_]u8{ 0, 2 };

    var cache = try cache_mod.Cache.init(alloc, null);
    defer cache.deinit();

    for (targets) |target| {
        for (levels) |level| {
            const options: object.CompileOptions = .{ .opt_level = level };
            const uncached = try emitFresh(sum_source, options, target.arch, target.format);
            defer alloc.free(uncached);

            const first = try emitCachedFresh(
                sum_source,
                options,
                target.arch,
                target.format,
                &cache,
            );
            defer alloc.free(first);
            try std.testing.expectEqualSlices(u8, uncached, first);

            const second = try emitCachedFresh(
                sum_source,
                options,
                target.arch,
                target.format,
                &cache,
            );
            defer alloc.free(second);
            try std.testing.expectEqualSlices(u8, uncached, second);
        }
    }
}

test "a target feature the architecture lacks fails the compilation" {
    const options: object.CompileOptions = .{ .features = .{ .avx2 = true } };
    for ([_]object.Arch{ .aarch64, .riscv64 }) |arch| {
        try std.testing.expectError(error.UnsupportedTargetFeature, emitFresh(sum_source, options, arch, .elf));
    }
}
