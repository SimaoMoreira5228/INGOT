const std = @import("std");
const record_layout = @import("../../../src/ir/record_layout.zig");

const Member = record_layout.Member;

fn expectLayout(
    arch: @import("../../../src/ir/mod.zig").TargetArch,
    members: []const Member,
    options: record_layout.Options,
    size: u64,
    alignment: u32,
    offsets: []const u64,
) !void {
    var found: [8]u64 = undefined;
    const result = try record_layout.compute(arch, members, options, found[0..members.len]);
    try std.testing.expectEqual(size, result.size);
    try std.testing.expectEqual(alignment, result.alignment);
    try std.testing.expectEqualSlices(u64, offsets, found[0..members.len]);
}

const char = Member{ .size = 1, .alignment = 1 };
const int = Member{ .size = 4, .alignment = 4 };
const double = Member{ .size = 8, .alignment = 8 };

fn bits(width: u32, named: bool) Member {
    return .{ .size = 4, .alignment = 4, .bit_width = width, .named = named };
}

test "record layout pads, packs and unites members like C" {
    try expectLayout(.x86_64, &.{ char, double, int }, .{}, 24, 8, &.{ 0, 64, 128 });
    try expectLayout(.x86_64, &.{ char, double, int }, .{ .packed_members = true }, 13, 1, &.{ 0, 8, 72 });
    try expectLayout(.riscv64, &.{ char, double, int }, .{ .is_union = true }, 8, 8, &.{ 0, 0, 0 });
    try expectLayout(.x86_64, &.{int}, .{ .min_alignment = 16 }, 16, 16, &.{0});
}

test "record layout keeps an explicit member alignment when packing" {
    const aligned = Member{ .size = 4, .alignment = 4, .explicit_alignment = 4 };
    try expectLayout(.x86_64, &.{ aligned, bits(24, true) }, .{ .packed_members = true }, 8, 4, &.{ 0, 32 });
}

test "record layout places bitfields by the target rules" {
    try expectLayout(.x86_64, &.{ bits(30, true), bits(4, true) }, .{}, 8, 4, &.{ 0, 32 });
    try expectLayout(.x86_64, &.{ char, bits(0, false), char }, .{}, 5, 1, &.{ 0, 32, 32 });
    try expectLayout(.riscv64, &.{ char, bits(0, false), char }, .{}, 5, 1, &.{ 0, 32, 32 });
    try expectLayout(.aarch64, &.{ char, bits(0, false), char }, .{}, 8, 4, &.{ 0, 32, 32 });
}

test "record layout rejects malformed members" {
    var offsets: [1]u64 = undefined;
    const wide = [_]Member{bits(33, true)};
    const crooked = [_]Member{.{ .size = 4, .alignment = 3 }};
    try std.testing.expectError(error.InvalidLayout, record_layout.compute(.x86_64, &wide, .{}, &offsets));
    try std.testing.expectError(error.InvalidLayout, record_layout.compute(.x86_64, &crooked, .{}, &offsets));
}

test "record layout caps alignment under pragma pack" {
    const two = record_layout.Options{ .max_alignment = 2 };
    try expectLayout(.x86_64, &.{ char, double, int }, two, 14, 2, &.{ 0, 16, 80 });
    try expectLayout(.x86_64, &.{ char, bits(0, false), char }, .{ .max_alignment = 1 }, 5, 1, &.{ 0, 32, 32 });
    try expectLayout(.x86_64, &.{ char, bits(30, true) }, two, 6, 2, &.{ 0, 8 });
    const squeezed = record_layout.Options{ .packed_members = true, .max_alignment = 8 };
    try expectLayout(.x86_64, &.{ char, bits(3, true) }, squeezed, 4, 4, &.{ 0, 8 });
}

test "record layout takes bitfields of types wider than sixteen bytes" {
    const wide = record_layout.Member{ .size = 32, .alignment = 8, .bit_width = 250 };
    try expectLayout(.x86_64, &.{ char, wide }, .{}, 40, 8, &.{ 0, 64 });
    try expectLayout(.x86_64, &.{ char, wide }, .{ .packed_members = true }, 33, 1, &.{ 0, 8 });
}
