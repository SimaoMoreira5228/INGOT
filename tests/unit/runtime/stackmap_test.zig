const std = @import("std");
const stackmap = @import("../../../src/runtime/stackmap.zig");

const alloc = std.testing.allocator;

fn putU32(bytes: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[offset..][0..4], value, .little);
}

test "stackmap round-trip preserves sites and roots" {
    const roots_a = [_]i32{ 8, 16, 24 };
    const roots_b = [_]i32{};
    const sites = [_]stackmap.Site{
        .{ .text_offset = 0x20, .frame_size = 48, .roots = &roots_a },
        .{ .text_offset = 0x50, .frame_size = 48, .roots = &roots_b },
    };

    const bytes = try stackmap.encode(alloc, &sites);
    defer alloc.free(bytes);

    try std.testing.expectEqualSlices(u8, "IGSM", bytes[0..4]);
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, bytes[4..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, bytes[8..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 0x20), std.mem.readInt(u32, bytes[12..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 48), std.mem.readInt(u32, bytes[16..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, bytes[20..][0..4], .little));
    try std.testing.expectEqual(@as(i32, 8), std.mem.readInt(i32, bytes[24..][0..4], .little));
    try std.testing.expectEqual(@as(i32, 16), std.mem.readInt(i32, bytes[28..][0..4], .little));
    try std.testing.expectEqual(@as(i32, 24), std.mem.readInt(i32, bytes[32..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, bytes[36..][0..4], .little));

    const decoded = try stackmap.decode(alloc, bytes);
    defer decoded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), decoded.entries.len);
    try std.testing.expectEqual(@as(u32, 0x20), decoded.entries[0].text_offset);
    try std.testing.expectEqual(@as(u32, 48), decoded.entries[0].frame_size);
    try std.testing.expectEqualSlices(i32, &roots_a, decoded.entries[0].roots);
    try std.testing.expectEqual(@as(u32, 0x50), decoded.entries[1].text_offset);
    try std.testing.expectEqual(@as(usize, 0), decoded.entries[1].roots.len);
    try std.testing.expectEqual(@as(usize, 0), decoded.entries[1].derived.len);

    const again = try stackmap.encode(alloc, &sites);
    defer alloc.free(again);
    try std.testing.expectEqualSlices(u8, bytes, again);
}

test "empty stackmap encodes a bare header" {
    const bytes = try stackmap.encode(alloc, &.{});
    defer alloc.free(bytes);
    try std.testing.expectEqual(@as(usize, 12), bytes.len);

    const decoded = try stackmap.decode(alloc, bytes);
    defer decoded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), decoded.entries.len);
}

test "stackmap decode rejects corrupt or incompatible input" {
    try std.testing.expectError(error.Truncated, stackmap.decode(alloc, ""));
    try std.testing.expectError(error.Truncated, stackmap.decode(alloc, "IGS"));
    try std.testing.expectError(error.InvalidMagic, stackmap.decode(alloc, "XXXX12345678"));
    try std.testing.expectError(error.Truncated, stackmap.decode(alloc, "IGSM"));

    const valid = [_]u8{
        'I', 'G', 'S', 'M',
        1,   0,   0,   0,
        1,   0,   0,   0,
        16,  0,   0,   0,
        32,  0,   0,   0,
        1,   0,   0,   0,
        8,   0,   0,   0,
        0,   0,   0,   0,
    };
    const decoded = try stackmap.decode(alloc, &valid);
    defer decoded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), decoded.entries.len);
    try std.testing.expectEqualSlices(i32, &[_]i32{8}, decoded.entries[0].roots);

    var cut: usize = 0;
    while (cut < valid.len) : (cut += 1) {
        try std.testing.expectError(error.Truncated, stackmap.decode(alloc, valid[0..cut]));
    }

    var bad_version: [valid.len]u8 = valid;
    putU32(&bad_version, 4, 2);
    try std.testing.expectError(error.UnsupportedVersion, stackmap.decode(alloc, &bad_version));

    var trailing: [valid.len + 1]u8 = undefined;
    @memcpy(trailing[0..valid.len], &valid);
    trailing[valid.len] = 0;
    try std.testing.expectError(error.TrailingData, stackmap.decode(alloc, &trailing));

    var derived: [valid.len]u8 = valid;
    putU32(&derived, 28, 1);
    try std.testing.expectError(error.DerivedRootsUnsupported, stackmap.decode(alloc, &derived));

    var huge_root_count: [valid.len]u8 = valid;
    putU32(&huge_root_count, 20, std.math.maxInt(u32));
    try std.testing.expectError(error.Truncated, stackmap.decode(alloc, &huge_root_count));

    var huge_entry_count: [valid.len]u8 = valid;
    putU32(&huge_entry_count, 8, std.math.maxInt(u32));
    try std.testing.expectError(error.Truncated, stackmap.decode(alloc, &huge_entry_count));
}
