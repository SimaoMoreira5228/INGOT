const std = @import("std");
const object = @import("../../../src/emit/mod.zig");
const fragments_mod = @import("../../../src/emit/fragments.zig");
const stackmap = @import("../../../src/runtime/stackmap.zig");
const fixture = @import("fragment_fixture.zig");

const alloc = fixture.alloc;
const io = fixture.io;
const compile = fixture.compile;
const compileWithAllocator = fixture.compileWithAllocator;
const sourceFor = fixture.sourceFor;
const fragment_version_offset = 4;
const fragment_key_offset = 8;
const fragment_length_offset = 40;
const fragment_hash_offset = 48;
const fragment_payload_offset = 80;

fn tempPath(tmp: *std.testing.TmpDir) ![]u8 {
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path_buffer);
    return alloc.dupe(u8, path_buffer[0..len]);
}

fn sampleFragment(arena: std.mem.Allocator) !fragments_mod.Fragment {
    const code = try arena.dupe(u8, &.{ 0x90, 0x90, 0xc3 });
    const relocs = try arena.alloc(fragments_mod.Reloc, 2);
    relocs[0] = .{
        .offset = 4,
        .symbol = try arena.dupe(u8, "callee"),
        .kind = .call32,
        .addend = -4,
    };
    relocs[1] = .{
        .offset = 12,
        .symbol = try arena.dupe(u8, "global"),
        .kind = .pc32,
        .addend = 8,
        .anchor = 7,
    };
    const traps = try arena.alloc(fragments_mod.TrapInfo, 1);
    traps[0] = .{ .offset = 16, .code = 7, .file = 1, .line = 12, .column = 3 };
    const roots = try arena.dupe(i32, &.{ -1, 2, 5 });
    const derived = try arena.dupe(stackmap.DerivedPair, &.{.{ .derived_slot = 1, .base_slot = 2 }});
    const sites = try arena.alloc(stackmap.Site, 1);
    sites[0] = .{
        .text_offset = 20,
        .frame_size = 32,
        .roots = roots,
        .derived = derived,
    };
    var unwind = fragments_mod.UnwindInfo{
        .ra_signed_from = 1,
        .prologue_end = 8,
        .cfa_offset = 16,
        .frame_size = 48,
        .alloc_end = 12,
        .anchor_slot = 24,
        .anchor_bias = 32,
        .cfa_register = 6,
        .cfa_register_end = 20,
        .saved_count = 2,
    };
    unwind.saved_regs[0] = .{ .reg = 3, .cfa_offset = -8, .code_offset = 2, .pushed = true };
    unwind.saved_regs[1] = .{ .reg = 12, .cfa_offset = -16, .code_offset = 5, .pushed = false };
    return .{
        .code = code,
        .relocs = relocs,
        .traps = traps,
        .sites = sites,
        .unwind = unwind,
    };
}

fn expectFragmentEqual(expected: *const fragments_mod.Fragment, actual: *const fragments_mod.Fragment) !void {
    try std.testing.expectEqualSlices(u8, expected.code, actual.code);
    try std.testing.expectEqual(expected.relocs.len, actual.relocs.len);
    for (expected.relocs, actual.relocs) |left, right| {
        try std.testing.expectEqual(left.offset, right.offset);
        try std.testing.expectEqualStrings(left.symbol, right.symbol);
        try std.testing.expectEqual(left.kind, right.kind);
        try std.testing.expectEqual(left.addend, right.addend);
        try std.testing.expectEqual(left.anchor, right.anchor);
    }
    try std.testing.expectEqual(expected.traps.len, actual.traps.len);
    for (expected.traps, actual.traps) |left, right| {
        try std.testing.expectEqual(left.offset, right.offset);
        try std.testing.expectEqual(left.code, right.code);
        try std.testing.expectEqual(left.file, right.file);
        try std.testing.expectEqual(left.line, right.line);
        try std.testing.expectEqual(left.column, right.column);
    }
    try std.testing.expectEqual(expected.sites.len, actual.sites.len);
    for (expected.sites, actual.sites) |left, right| {
        try std.testing.expectEqual(left.text_offset, right.text_offset);
        try std.testing.expectEqual(left.frame_size, right.frame_size);
        try std.testing.expectEqualSlices(i32, left.roots, right.roots);
        try std.testing.expectEqual(left.derived.len, right.derived.len);
        for (left.derived, right.derived) |left_pair, right_pair| {
            try std.testing.expectEqual(left_pair.derived_slot, right_pair.derived_slot);
            try std.testing.expectEqual(left_pair.base_slot, right_pair.base_slot);
        }
    }
    const left_unwind = expected.unwind;
    const right_unwind = actual.unwind;
    try std.testing.expectEqual(left_unwind.ra_signed_from, right_unwind.ra_signed_from);
    try std.testing.expectEqual(left_unwind.prologue_end, right_unwind.prologue_end);
    try std.testing.expectEqual(left_unwind.cfa_offset, right_unwind.cfa_offset);
    try std.testing.expectEqual(left_unwind.frame_size, right_unwind.frame_size);
    try std.testing.expectEqual(left_unwind.alloc_end, right_unwind.alloc_end);
    try std.testing.expectEqual(left_unwind.anchor_slot, right_unwind.anchor_slot);
    try std.testing.expectEqual(left_unwind.anchor_bias, right_unwind.anchor_bias);
    try std.testing.expectEqual(left_unwind.cfa_register, right_unwind.cfa_register);
    try std.testing.expectEqual(left_unwind.cfa_register_end, right_unwind.cfa_register_end);
    try std.testing.expectEqual(left_unwind.saved_count, right_unwind.saved_count);
    for (left_unwind.saved(), right_unwind.saved()) |left_saved, right_saved| {
        try std.testing.expectEqual(left_saved.reg, right_saved.reg);
        try std.testing.expectEqual(left_saved.cfa_offset, right_saved.cfa_offset);
        try std.testing.expectEqual(left_saved.code_offset, right_saved.code_offset);
        try std.testing.expectEqual(left_saved.pushed, right_saved.pushed);
    }
}

fn expectedFragmentPath(directory: []const u8, key: fragments_mod.Key) ![]u8 {
    const hex = std.fmt.bytesToHex(key, .lower);
    var buffer: [fragments_mod.key_hex_len + fragments_mod.entry_extension.len]u8 = undefined;
    const filename = try std.fmt.bufPrint(&buffer, "{s}{s}", .{ hex[0..], fragments_mod.entry_extension });
    return std.fs.path.join(alloc, &.{ directory, hex[0..2], filename });
}

const FragmentCorruptKind = enum {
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

fn corruptFragmentEntry(raw: []const u8, kind: FragmentCorruptKind) ![]u8 {
    switch (kind) {
        .magic => {
            const copy = try alloc.dupe(u8, raw);
            copy[0] = 'X';
            return copy;
        },
        .version => {
            const copy = try alloc.dupe(u8, raw);
            const version = std.mem.readInt(u32, copy[fragment_version_offset..][0..4], .little);
            std.mem.writeInt(u32, copy[fragment_version_offset..][0..4], version + 1, .little);
            return copy;
        },
        .key => {
            const copy = try alloc.dupe(u8, raw);
            copy[fragment_key_offset] ^= 0x01;
            return copy;
        },
        .length => {
            const copy = try alloc.dupe(u8, raw);
            const length = std.mem.readInt(u64, copy[fragment_length_offset..][0..8], .little);
            std.mem.writeInt(u64, copy[fragment_length_offset..][0..8], length + 1, .little);
            return copy;
        },
        .hash => {
            const copy = try alloc.dupe(u8, raw);
            copy[fragment_hash_offset] ^= 0x01;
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

test "persistent fragments round trip and reject corrupt entries" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempPath(&tmp);
    defer alloc.free(root);
    const cache_dir = try std.fs.path.join(alloc, &.{ root, "fragments" });
    defer alloc.free(cache_dir);

    var source_arena = std.heap.ArenaAllocator.init(alloc);
    defer source_arena.deinit();
    const fragment = try sampleFragment(source_arena.allocator());
    var key: fragments_mod.Key = undefined;
    for (&key, 0..) |*byte, index| byte.* = @intCast(index + 1);

    var cache = try fragments_mod.Cache.initPersistent(alloc, cache_dir);
    defer cache.deinit();
    try cache.put(key, fragment.code, fragment.relocs, fragment.traps, fragment.sites, fragment.unwind);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.writes);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.entries);

    const path = try expectedFragmentPath(cache_dir, key);
    defer alloc.free(path);
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1024 * 1024));
    defer alloc.free(raw);
    try std.testing.expectEqualSlices(u8, &fragments_mod.entry_magic, raw[0..4]);
    try std.testing.expectEqual(
        fragments_mod.entry_version,
        std.mem.readInt(u32, raw[fragment_version_offset..][0..4], .little),
    );
    try std.testing.expect(raw.len > fragment_payload_offset);

    var read_arena = std.heap.ArenaAllocator.init(alloc);
    defer read_arena.deinit();
    var reader = try fragments_mod.Cache.initPersistent(alloc, cache_dir);
    defer reader.deinit();
    const loaded = (try reader.get(read_arena.allocator(), key)) orelse return error.TestUnexpectedResult;
    try expectFragmentEqual(&fragment, &loaded);
    try std.testing.expectEqual(@as(usize, 1), reader.stats.hits);
    try std.testing.expectEqual(@as(usize, 0), reader.stats.corrupt);

    const kinds = [_]FragmentCorruptKind{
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
        const broken = try corruptFragmentEntry(raw, kind);
        defer alloc.free(broken);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = broken });

        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var check = try fragments_mod.Cache.initPersistent(alloc, cache_dir);
        defer check.deinit();
        try std.testing.expect((try check.get(arena.allocator(), key)) == null);
        try std.testing.expectEqual(@as(usize, 1), check.stats.corrupt);
        try std.testing.expectEqual(@as(usize, 1), check.stats.misses);

        try check.put(key, fragment.code, fragment.relocs, fragment.traps, fragment.sites, fragment.unwind);
        try std.testing.expectEqual(@as(usize, 1), check.stats.writes);
        const repaired = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1024 * 1024));
        defer alloc.free(repaired);
        try std.testing.expectEqualSlices(u8, &fragments_mod.entry_magic, repaired[0..4]);
        const repaired_fragment = (try check.get(arena.allocator(), key)) orelse return error.TestUnexpectedResult;
        try expectFragmentEqual(&fragment, &repaired_fragment);
        try std.testing.expectEqual(@as(usize, 1), check.stats.hits);
    }

    var oversized_arena = std.heap.ArenaAllocator.init(alloc);
    defer oversized_arena.deinit();
    var oversized = try fragments_mod.Cache.initPersistent(alloc, cache_dir);
    defer oversized.deinit();
    oversized.entry_limit = raw.len - 1;
    try std.testing.expect((try oversized.get(oversized_arena.allocator(), key)) == null);
    try std.testing.expectEqual(@as(usize, 1), oversized.stats.corrupt);
    try std.testing.expectEqual(@as(usize, 1), oversized.stats.misses);
}

test "persistent fragment store enforces entry and memory limits" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempPath(&tmp);
    defer alloc.free(root);
    const cache_dir = try std.fs.path.join(alloc, &.{ root, "bounded" });
    defer alloc.free(cache_dir);

    var source_arena = std.heap.ArenaAllocator.init(alloc);
    defer source_arena.deinit();
    const fragment = try sampleFragment(source_arena.allocator());
    var key: fragments_mod.Key = undefined;
    for (&key, 0..) |*byte, index| byte.* = @intCast(index + 17);

    var cache = try fragments_mod.Cache.initPersistent(alloc, cache_dir);
    defer cache.deinit();
    cache.memory_limit = 0;
    cache.entry_limit = 64;
    try cache.put(key, fragment.code, fragment.relocs, fragment.traps, fragment.sites, fragment.unwind);
    try std.testing.expectEqual(@as(usize, 0), cache.stats.writes);
    try std.testing.expectEqual(@as(usize, 0), cache.stats.entries);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    try std.testing.expect((try cache.get(arena.allocator(), key)) == null);
    try std.testing.expectEqual(@as(usize, 0), cache.stats.corrupt);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.misses);

    cache.entry_limit = 4096;
    try cache.put(key, fragment.code, fragment.relocs, fragment.traps, fragment.sites, fragment.unwind);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.writes);
    try std.testing.expectEqual(@as(usize, 0), cache.stats.entries);
    const loaded = (try cache.get(arena.allocator(), key)) orelse return error.TestUnexpectedResult;
    try expectFragmentEqual(&fragment, &loaded);
    try std.testing.expectEqual(@as(usize, 0), cache.stats.entries);
}

fn findFirstFragment(directory: []const u8) !?[]u8 {
    var threaded = std.Io.Threaded.init_single_threaded;
    const local_io = threaded.io();
    var dir = try std.Io.Dir.cwd().openDir(local_io, directory, .{ .iterate = true });
    defer dir.close(local_io);
    var walker = try dir.walk(alloc);
    defer walker.deinit();
    while (try walker.next(local_io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.basename, fragments_mod.entry_extension)) {
            return try std.fs.path.join(alloc, &.{ directory, entry.path });
        }
    }
    return null;
}

test "persistent fragments reuse unchanged functions across cache handles and repair corruption" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempPath(&tmp);
    defer alloc.free(root);
    const cache_dir = try std.fs.path.join(alloc, &.{ root, "incremental" });
    defer alloc.free(cache_dir);

    const source = try sourceFor(alloc, null);
    defer alloc.free(source);
    const changed_source = try sourceFor(alloc, 2);
    defer alloc.free(changed_source);
    const options: object.CompileOptions = .{ .opt_level = 0 };

    const uncached = try compile(source, options, null);
    defer alloc.free(uncached);
    var first_cache = try fragments_mod.Cache.initPersistent(alloc, cache_dir);
    defer first_cache.deinit();
    const cold = try compile(source, options, &first_cache);
    defer alloc.free(cold);
    try std.testing.expectEqualSlices(u8, uncached, cold);
    try std.testing.expectEqual(@as(usize, 6), first_cache.stats.misses);
    try std.testing.expectEqual(@as(usize, 6), first_cache.stats.writes);

    const changed_uncached = try compile(changed_source, options, null);
    defer alloc.free(changed_uncached);
    var edit_cache = try fragments_mod.Cache.initPersistent(alloc, cache_dir);
    defer edit_cache.deinit();
    const changed = try compile(changed_source, options, &edit_cache);
    defer alloc.free(changed);
    try std.testing.expectEqualSlices(u8, changed_uncached, changed);
    try std.testing.expectEqual(@as(usize, 5), edit_cache.stats.hits);
    try std.testing.expectEqual(@as(usize, 1), edit_cache.stats.misses);
    try std.testing.expectEqual(@as(usize, 1), edit_cache.stats.writes);

    var warm_cache = try fragments_mod.Cache.initPersistent(alloc, cache_dir);
    defer warm_cache.deinit();
    const warm = try compile(source, options, &warm_cache);
    defer alloc.free(warm);
    try std.testing.expectEqualSlices(u8, uncached, warm);
    try std.testing.expectEqual(@as(usize, 6), warm_cache.stats.hits);
    try std.testing.expectEqual(@as(usize, 0), warm_cache.stats.misses);
    try std.testing.expectEqual(@as(usize, 0), warm_cache.stats.writes);

    const single_source =
        \\func @single(%x: i64) -> i64 {
        \\entry:
        \\  %a = add.i64 %x, 7
        \\  ret %a
        \\}
        \\
    ;
    const single_dir = try std.fs.path.join(alloc, &.{ root, "single" });
    defer alloc.free(single_dir);
    const single_uncached = try compile(single_source, options, null);
    defer alloc.free(single_uncached);
    var single_first = try fragments_mod.Cache.initPersistent(alloc, single_dir);
    defer single_first.deinit();
    const single_cold = try compile(single_source, options, &single_first);
    defer alloc.free(single_cold);
    try std.testing.expectEqualSlices(u8, single_uncached, single_cold);

    const fragment_path = (try findFirstFragment(single_dir)) orelse return error.TestUnexpectedResult;
    defer alloc.free(fragment_path);
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, fragment_path, alloc, .limited(1024 * 1024));
    defer alloc.free(raw);
    raw[raw.len - 1] ^= 0x01;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = fragment_path, .data = raw });

    var single_broken = try fragments_mod.Cache.initPersistent(alloc, single_dir);
    defer single_broken.deinit();
    const recovered = try compile(single_source, options, &single_broken);
    defer alloc.free(recovered);
    try std.testing.expectEqualSlices(u8, single_uncached, recovered);
    try std.testing.expectEqual(@as(usize, 1), single_broken.stats.corrupt);
    try std.testing.expectEqual(@as(usize, 1), single_broken.stats.misses);
    try std.testing.expectEqual(@as(usize, 1), single_broken.stats.writes);

    var single_repaired = try fragments_mod.Cache.initPersistent(alloc, single_dir);
    defer single_repaired.deinit();
    const repaired = try compile(single_source, options, &single_repaired);
    defer alloc.free(repaired);
    try std.testing.expectEqualSlices(u8, single_uncached, repaired);
    try std.testing.expectEqual(@as(usize, 1), single_repaired.stats.hits);
    try std.testing.expectEqual(@as(usize, 0), single_repaired.stats.corrupt);
}

const Worker = struct {
    gpa: std.mem.Allocator,
    source: []const u8,
    options: object.CompileOptions,
    shared: ?*fragments_mod.Cache = null,
    directory: ?[]const u8 = null,
    bytes: ?[]u8 = null,
    failed: bool = false,
    hits: usize = 0,
    misses: usize = 0,
    corrupt: usize = 0,

    fn run(self: *Worker) void {
        var local_cache: fragments_mod.Cache = undefined;
        var local_ready = false;
        defer if (local_ready) local_cache.deinit();
        const cache: *fragments_mod.Cache = if (self.shared) |shared| shared else blk: {
            local_cache = fragments_mod.Cache.initPersistent(self.gpa, self.directory.?) catch {
                self.failed = true;
                return;
            };
            local_ready = true;
            break :blk &local_cache;
        };
        self.bytes = compileWithAllocator(self.gpa, self.source, self.options, cache) catch {
            self.failed = true;
            return;
        };
        if (self.shared == null) {
            self.hits = cache.stats.hits;
            self.misses = cache.stats.misses;
            self.corrupt = cache.stats.corrupt;
        }
    }
};

test "persistent fragments assemble deterministically across workers and handles" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tempPath(&tmp);
    defer alloc.free(root);
    const cache_dir = try std.fs.path.join(alloc, &.{ root, "workers" });
    defer alloc.free(cache_dir);

    const source = try sourceFor(alloc, null);
    defer alloc.free(source);
    const options: object.CompileOptions = .{ .opt_level = 0 };
    const expected = try compile(source, options, null);
    defer alloc.free(expected);

    const worker_count = 4;
    var shared = try fragments_mod.Cache.initPersistent(std.heap.c_allocator, cache_dir);
    defer shared.deinit();
    var workers: [worker_count]Worker = undefined;
    var threads: [worker_count]std.Thread = undefined;
    for (&workers, 0..) |*worker, index| {
        worker.* = .{
            .gpa = std.heap.c_allocator,
            .source = source,
            .options = options,
            .shared = &shared,
        };
        threads[index] = try std.Thread.spawn(.{}, Worker.run, .{worker});
    }
    for (threads) |thread| thread.join();
    for (&workers) |*worker| {
        try std.testing.expect(!worker.failed);
        const bytes = worker.bytes.?;
        defer std.heap.c_allocator.free(bytes);
        try std.testing.expectEqualSlices(u8, expected, bytes);
    }
    try std.testing.expect(shared.stats.writes >= 6);
    try std.testing.expectEqual(shared.stats.hits + shared.stats.misses, worker_count * 6);

    for (&workers, 0..) |*worker, index| {
        worker.* = .{
            .gpa = std.heap.c_allocator,
            .source = source,
            .options = options,
            .directory = cache_dir,
        };
        threads[index] = try std.Thread.spawn(.{}, Worker.run, .{worker});
    }
    for (threads) |thread| thread.join();
    for (&workers) |*worker| {
        try std.testing.expect(!worker.failed);
        const bytes = worker.bytes.?;
        defer std.heap.c_allocator.free(bytes);
        try std.testing.expectEqualSlices(u8, expected, bytes);
        try std.testing.expectEqual(@as(usize, 6), worker.hits);
        try std.testing.expectEqual(@as(usize, 0), worker.misses);
        try std.testing.expectEqual(@as(usize, 0), worker.corrupt);
    }
}
