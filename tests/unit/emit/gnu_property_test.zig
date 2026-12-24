const std = @import("std");
const gnu_property = @import("../../../src/emit/elf/gnu_property.zig");

fn featureBits(note: gnu_property.Note) u32 {
    return std.mem.readInt(u32, note[24..28], .little);
}

test "property notes follow the enabled branch protections" {
    try std.testing.expectEqual(3, featureBits(gnu_property.build(.x86_64, .{}).?));
    try std.testing.expectEqual(3, featureBits(gnu_property.build(.aarch64, .{}).?));
    try std.testing.expectEqual(1, featureBits(gnu_property.build(.aarch64, .{ .pac = false }).?));
    try std.testing.expectEqual(null, gnu_property.build(.x86_64, .{ .cet = false }));
    try std.testing.expectEqual(null, gnu_property.build(.riscv64, .{}));
}
