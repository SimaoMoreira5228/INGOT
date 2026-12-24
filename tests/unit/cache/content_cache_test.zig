const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const binary = @import("../../../src/ir/binary/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const object = @import("../../../src/emit/mod.zig");
const cache_mod = @import("../../../src/cache/mod.zig");

const alloc = std.testing.allocator;
const io = std.testing.io;
const sum_source = @embedFile("../../ir/sum.ig");
const fact_source = @embedFile("../../ir/fact.ig");

const version_offset = 4;
const key_offset = 8;
const length_offset = 72;
const hash_offset = 80;
const payload_offset = 112;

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

fn expectDifferentKeys(first: cache_mod.Key, second: cache_mod.Key) !void {
    try std.testing.expect(!std.mem.eql(u8, first[0..], second[0..]));
}

fn expectedEntryPath(directory: []const u8, key: *const cache_mod.Key) ![]u8 {
    var name_buffer: [cache_mod.key_len + ".igoc".len]u8 = undefined;
    const filename = try std.fmt.bufPrint(&name_buffer, "{s}.igoc", .{key[0..]});
    return std.fs.path.join(alloc, &.{ directory, key[0..2], filename });
}

fn tempPath(tmp: *std.testing.TmpDir) ![]u8 {
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path_buffer);
    return alloc.dupe(u8, path_buffer[0..len]);
}

test "object key is deterministic and sensitive to every input dimension" {
    const base_options: object.CompileOptions = .{ .opt_level = 2 };
    const base = try keyFor(sum_source, base_options, .x86_64, .elf);
    const repeat = try keyFor(sum_source, base_options, .x86_64, .elf);
    try std.testing.expectEqualStrings(base[0..], repeat[0..]);

    const changed_source = try keyFor(fact_source, base_options, .x86_64, .elf);
    try expectDifferentKeys(base, changed_source);

    const changed_opt = try keyFor(
        sum_source,
        .{ .opt_level = 0 },
        .x86_64,
        .elf,
    );
    try expectDifferentKeys(base, changed_opt);

    const changed_debug = try keyFor(
        sum_source,
        .{ .opt_level = 2, .debug_info = true },
        .x86_64,
        .elf,
    );
    try expectDifferentKeys(base, changed_debug);

    const changed_arch = try keyFor(sum_source, base_options, .aarch64, .elf);
    try expectDifferentKeys(base, changed_arch);

    const changed_arch_riscv = try keyFor(sum_source, base_options, .riscv64, .elf);
    try expectDifferentKeys(base, changed_arch_riscv);

    const changed_format_coff = try keyFor(sum_source, base_options, .x86_64, .coff);
    try expectDifferentKeys(base, changed_format_coff);

    const changed_format_rdi = try keyFor(sum_source, base_options, .x86_64, .rdi);
    try expectDifferentKeys(base, changed_format_rdi);

    const hardening_variants = [_]object.HardeningOptions{
        .{ .cet = false },
        .{ .bti = false },
        .{ .pac = false },
        .{ .stack_protector = false },
        .{ .stack_clash = false },
        .{ .init_locals_zero = true },
        .{ .clear_call_clobbered = true },
        .{ .init_locals_zero = true, .clear_call_clobbered = true },
    };
    for (hardening_variants) |hardening| {
        const key = try keyFor(
            sum_source,
            .{ .opt_level = 2, .hardening = hardening },
            .x86_64,
            .elf,
        );
        try expectDifferentKeys(base, key);
    }
}

test "object key matches canonical binary IR across decode and encode" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, sum_source);
    try verifier.verifyModule(alloc, module);
    const options: object.CompileOptions = .{ .opt_level = 1, .debug_info = true };
    const original = try cache_mod.computeObjectKey(alloc, module, options, .x86_64, .elf);

    const encoded = try binary.encodeModule(alloc, module);
    defer alloc.free(encoded);

    var decoded_ctx = try ir.Context.init(alloc);
    defer decoded_ctx.deinit();
    const decoded = try binary.decodeModule(alloc, &decoded_ctx, encoded);
    try verifier.verifyModule(alloc, decoded);
    const canonical = try cache_mod.computeObjectKey(alloc, decoded, options, .x86_64, .elf);
    try std.testing.expectEqualStrings(original[0..], canonical[0..]);
}

test "in-memory cache stores owned copies and tracks stats" {
    var cache = try cache_mod.Cache.init(alloc, null);
    defer cache.deinit();

    const key = try keyFor(sum_source, .{ .opt_level = 2 }, .x86_64, .elf);
    try std.testing.expect((try cache.get(&key)) == null);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.misses);
    try std.testing.expectEqual(@as(usize, 0), cache.stats.hits);

    const payload = [_]u8{ 1, 2, 3, 4 };
    try cache.put(&key, &payload);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.writes);

    const first = (try cache.get(&key)).?;
    defer alloc.free(first);
    try std.testing.expectEqualSlices(u8, &payload, first);
    first[0] = 99;

    const second = (try cache.get(&key)).?;
    defer alloc.free(second);
    try std.testing.expectEqual(@as(u8, 1), second[0]);

    try cache.put(&key, &.{});
    const empty = (try cache.get(&key)).?;
    defer alloc.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);

    try cache.put(&key, "updated");
    const updated = (try cache.get(&key)).?;
    defer alloc.free(updated);
    try std.testing.expectEqualStrings("updated", updated);

    try std.testing.expectEqual(@as(usize, 4), cache.stats.hits);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.misses);
    try std.testing.expectEqual(@as(usize, 3), cache.stats.writes);
    try std.testing.expectEqual(@as(usize, 0), cache.stats.corrupt);
}

const CorruptKind = enum {
    magic,
    version,
    key,
    length,
    hash,
    payload,
    truncated,
    short_header,
    trailing,
};

fn corruptEntry(raw: []const u8, kind: CorruptKind) ![]u8 {
    switch (kind) {
        .magic => {
            const copy = try alloc.dupe(u8, raw);
            copy[0] = 'X';
            return copy;
        },
        .version => {
            const copy = try alloc.dupe(u8, raw);
            const version = std.mem.readInt(u32, copy[version_offset..][0..4], .little);
            std.mem.writeInt(u32, copy[version_offset..][0..4], version + 1, .little);
            return copy;
        },
        .key => {
            const copy = try alloc.dupe(u8, raw);
            copy[key_offset] = if (copy[key_offset] == 'a') 'b' else 'a';
            return copy;
        },
        .length => {
            const copy = try alloc.dupe(u8, raw);
            const length = std.mem.readInt(u64, copy[length_offset..][0..8], .little);
            std.mem.writeInt(u64, copy[length_offset..][0..8], length + 1, .little);
            return copy;
        },
        .hash => {
            const copy = try alloc.dupe(u8, raw);
            copy[hash_offset] ^= 0x01;
            return copy;
        },
        .payload => {
            const copy = try alloc.dupe(u8, raw);
            copy[copy.len - 1] ^= 0x01;
            return copy;
        },
        .truncated => return alloc.dupe(u8, raw[0 .. raw.len - 1]),
        .short_header => return alloc.dupe(u8, raw[0..20]),
        .trailing => {
            const copy = try alloc.alloc(u8, raw.len + 1);
            @memcpy(copy[0..raw.len], raw);
            copy[raw.len] = 0;
            return copy;
        },
    }
}

test "directory cache validates entries rewrites corrupt files and leaves no temp files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempPath(&tmp);
    defer alloc.free(root);
    const cache_dir = try std.fs.path.join(alloc, &.{ root, "nested", "cache" });
    defer alloc.free(cache_dir);

    const key = try keyFor(sum_source, .{ .opt_level = 2 }, .x86_64, .elf);
    const payload = "cached-object-bytes";
    var cache = try cache_mod.Cache.init(alloc, cache_dir);
    defer cache.deinit();
    _ = try std.Io.Dir.cwd().statFile(io, cache_dir, .{});

    try std.testing.expect((try cache.get(&key)) == null);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.misses);

    try cache.put(&key, payload);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.writes);

    const entry_path = try expectedEntryPath(cache_dir, &key);
    defer alloc.free(entry_path);
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, entry_path, alloc, .limited(1024 * 1024));
    defer alloc.free(raw);
    try std.testing.expectEqualStrings("IGOC", raw[0..4]);
    try std.testing.expect(raw.len > payload_offset);

    const hit = (try cache.get(&key)).?;
    defer alloc.free(hit);
    try std.testing.expectEqualStrings(payload, hit);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.hits);

    const kinds = [_]CorruptKind{
        .magic,
        .version,
        .key,
        .length,
        .hash,
        .payload,
        .truncated,
        .short_header,
        .trailing,
    };
    for (kinds) |kind| {
        const corrupted = try corruptEntry(raw, kind);
        defer alloc.free(corrupted);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = corrupted });

        const corrupt_before = cache.stats.corrupt;
        const miss_before = cache.stats.misses;
        try std.testing.expect((try cache.get(&key)) == null);
        try std.testing.expectEqual(corrupt_before + 1, cache.stats.corrupt);
        try std.testing.expectEqual(miss_before + 1, cache.stats.misses);

        const writes_before = cache.stats.writes;
        try cache.put(&key, payload);
        try std.testing.expectEqual(writes_before + 1, cache.stats.writes);

        const recovered = (try cache.get(&key)).?;
        defer alloc.free(recovered);
        try std.testing.expectEqualStrings(payload, recovered);
    }

    const parent = try std.fs.path.join(alloc, &.{ cache_dir, key[0..2] });
    defer alloc.free(parent);
    var dir = try std.Io.Dir.cwd().openDir(io, parent, .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    var entries: usize = 0;
    while (try iterator.next(io)) |entry| {
        entries += 1;
        try std.testing.expect(std.mem.endsWith(u8, entry.name, ".igoc"));
        try std.testing.expect(!std.mem.startsWith(u8, entry.name, "."));
    }
    try std.testing.expectEqual(@as(usize, 1), entries);
}

test "cache io failures fall back without erroring" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempPath(&tmp);
    defer alloc.free(root);
    const blocker = try std.fs.path.join(alloc, &.{ root, "not-a-directory" });
    defer alloc.free(blocker);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = blocker, .data = "file" });

    var cache = try cache_mod.Cache.init(alloc, blocker);
    defer cache.deinit();
    const key = try keyFor(sum_source, .{}, .x86_64, .elf);
    try cache.put(&key, "payload");
    try std.testing.expectEqual(@as(usize, 0), cache.stats.writes);
    try std.testing.expect((try cache.get(&key)) == null);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.misses);
    try std.testing.expectEqual(@as(usize, 0), cache.stats.corrupt);
}

test "multiple cache handles share a directory and invalidate by key" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempPath(&tmp);
    defer alloc.free(root);
    const cache_dir = try std.fs.path.join(alloc, &.{ root, "shared" });
    defer alloc.free(cache_dir);

    const first_key = try keyFor(sum_source, .{ .opt_level = 2 }, .x86_64, .elf);
    const second_key = try keyFor(fact_source, .{ .opt_level = 2 }, .x86_64, .elf);
    try expectDifferentKeys(first_key, second_key);

    var first = try cache_mod.Cache.init(alloc, cache_dir);
    defer first.deinit();
    var second = try cache_mod.Cache.init(alloc, cache_dir);
    defer second.deinit();

    try first.put(&first_key, "first-payload");
    const cross = (try second.get(&first_key)).?;
    defer alloc.free(cross);
    try std.testing.expectEqualStrings("first-payload", cross);
    try std.testing.expectEqual(@as(usize, 1), second.stats.hits);

    try second.put(&first_key, "second-payload");
    const updated = (try first.get(&first_key)).?;
    defer alloc.free(updated);
    try std.testing.expectEqualStrings("second-payload", updated);

    try std.testing.expect((try first.get(&second_key)) == null);
    try first.put(&second_key, "other-payload");
    const other = (try second.get(&second_key)).?;
    defer alloc.free(other);
    try std.testing.expectEqualStrings("other-payload", other);
}

const ConcurrentWorker = struct {
    directory: []const u8,
    key: cache_mod.Key,
    payload: []const u8,

    fn run(self: *ConcurrentWorker) void {
        var cache = cache_mod.Cache.init(std.heap.c_allocator, self.directory) catch unreachable;
        defer cache.deinit();
        var iteration: usize = 0;
        while (iteration < 12) : (iteration += 1) {
            cache.put(&self.key, self.payload) catch unreachable;
        }
    }
};

test "concurrent writers sharing a directory keep entries valid" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempPath(&tmp);
    defer alloc.free(root);
    const cache_dir = try std.fs.path.join(alloc, &.{ root, "concurrent" });
    defer alloc.free(cache_dir);

    const key = try keyFor(sum_source, .{ .opt_level = 2 }, .x86_64, .elf);
    const payload = "concurrent-object-bytes";

    var workers: [4]ConcurrentWorker = undefined;
    var threads: [4]std.Thread = undefined;
    for (&workers, 0..) |*worker, index| {
        worker.* = .{
            .directory = cache_dir,
            .key = key,
            .payload = payload,
        };
        threads[index] = try std.Thread.spawn(.{}, ConcurrentWorker.run, .{worker});
    }
    for (threads) |thread| thread.join();

    var cache = try cache_mod.Cache.init(alloc, cache_dir);
    defer cache.deinit();
    const got = (try cache.get(&key)).?;
    defer alloc.free(got);
    try std.testing.expectEqualStrings(payload, got);
}
