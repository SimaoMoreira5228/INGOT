const std = @import("std");
const cache_mod = @import("../../../src/cache/mod.zig");
const fragments_mod = @import("../../../src/emit/fragments.zig");
const runtime_stackmap = @import("../../../src/runtime/stackmap.zig");

const alloc = std.testing.allocator;

fn objectKey(seed: u8) cache_mod.Key {
    const hex = "0123456789abcdef";
    var key: cache_mod.Key = undefined;
    for (&key, 0..) |*slot, index| {
        slot.* = hex[(index + seed) % hex.len];
    }
    return key;
}

test "object memory cache evicts and rejects within configured bounds" {
    var cache = try cache_mod.Cache.init(alloc, null);
    defer cache.deinit();
    cache.memory_limit = 8;
    cache.max_entries = 2;

    const key_a = objectKey(0);
    const key_b = objectKey(1);
    const key_c = objectKey(2);
    const first = "aaaa";
    const second = "bbbb";
    const third = "cccc";
    try cache.put(&key_a, first);
    try cache.put(&key_b, second);
    try std.testing.expectEqual(@as(usize, 8), cache.stats.memory_bytes);
    try cache.put(&key_c, third);
    try std.testing.expectEqual(@as(usize, 2), cache.stats.entries);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.evictions);
    try std.testing.expect(cache.stats.memory_bytes <= cache.memory_limit);

    try std.testing.expect((try cache.get(&key_a)) == null);
    const loaded_b = (try cache.get(&key_b)) orelse return error.TestUnexpectedResult;
    defer alloc.free(loaded_b);
    try std.testing.expectEqualStrings(second, loaded_b);
    const loaded_c = (try cache.get(&key_c)) orelse return error.TestUnexpectedResult;
    defer alloc.free(loaded_c);
    try std.testing.expectEqualStrings(third, loaded_c);

    try cache.put(&key_c, "cc");
    try std.testing.expectEqual(@as(usize, 6), cache.stats.memory_bytes);
    const replaced = (try cache.get(&key_c)) orelse return error.TestUnexpectedResult;
    defer alloc.free(replaced);
    try std.testing.expectEqualStrings("cc", replaced);

    var narrow = try cache_mod.Cache.init(alloc, null);
    defer narrow.deinit();
    narrow.memory_limit = 2;
    try narrow.put(&key_a, first);
    try std.testing.expectEqual(@as(usize, 1), narrow.stats.rejected);
    try std.testing.expectEqual(@as(usize, 0), narrow.stats.entries);
    try std.testing.expect((try narrow.get(&key_a)) == null);
}

fn fragmentKey(seed: u8) fragments_mod.Key {
    var key: fragments_mod.Key = undefined;
    for (&key, 0..) |*slot, index| slot.* = @intCast((index + seed) % 251);
    return key;
}

test "fragment cache evicts and rejects within configured bounds" {
    var cache = fragments_mod.Cache.init(alloc);
    defer cache.deinit();
    cache.memory_limit = 1024 * 1024;
    cache.max_entries = 2;

    const empty_relocs: []const fragments_mod.Reloc = &.{};
    const empty_traps: []const fragments_mod.TrapInfo = &.{};
    const empty_sites: []const runtime_stackmap.Site = &.{};
    const code_a = [_]u8{ 0x90, 0xc3 };
    const code_b = [_]u8{ 0x91, 0xc3 };
    const code_c = [_]u8{ 0x92, 0xc3 };
    const key_a = fragmentKey(0);
    const key_b = fragmentKey(1);
    const key_c = fragmentKey(2);
    try cache.put(key_a, &code_a, empty_relocs, empty_traps, empty_sites, .{});
    try cache.put(key_b, &code_b, empty_relocs, empty_traps, empty_sites, .{});
    try cache.put(key_c, &code_c, empty_relocs, empty_traps, empty_sites, .{});
    try std.testing.expectEqual(@as(usize, 2), cache.stats.entries);
    try std.testing.expectEqual(@as(usize, 1), cache.stats.evictions);
    try std.testing.expect(cache.stats.memory_bytes <= cache.memory_limit);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    try std.testing.expect((try cache.get(arena.allocator(), key_a)) == null);
    const found_b = (try cache.get(arena.allocator(), key_b)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(u8, &code_b, found_b.code);
    const found_c = (try cache.get(arena.allocator(), key_c)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(u8, &code_c, found_c.code);

    var narrow = fragments_mod.Cache.init(alloc);
    defer narrow.deinit();
    narrow.memory_limit = 1;
    try narrow.put(key_a, &code_a, empty_relocs, empty_traps, empty_sites, .{});
    try std.testing.expectEqual(@as(usize, 1), narrow.stats.rejected);
    try std.testing.expectEqual(@as(usize, 0), narrow.stats.entries);
    try std.testing.expectEqual(@as(usize, 0), narrow.stats.memory_bytes);
}
