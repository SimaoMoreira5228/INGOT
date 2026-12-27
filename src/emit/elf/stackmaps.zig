const std = @import("std");
const runtime_stackmap = @import("../../runtime/stackmap.zig");
const code_sections = @import("code_sections.zig");

// NOTE: a C identifier name makes the linker define `__start_` and `__stop_` symbols for the runtime.
pub const section_name = "ingot_stackmaps";
pub const rela_section_name = ".rela" ++ section_name;

const rela_size = 24;

pub const Section = struct {
    data: []const u8 = &.{},
    rela: []const u8 = &.{},
};

pub fn relocate(
    arena: std.mem.Allocator,
    encoded: []const u8,
    code: *const code_sections.Layout,
    pcrel_type: u32,
) error{ OutOfMemory, InvalidStackMap, InvalidCodeSection }!Section {
    if (encoded.len == 0) return .{};

    const data = try arena.dupe(u8, encoded);
    var rela: std.ArrayList(u8) = .empty;
    var fields = runtime_stackmap.CodeFields.init(encoded) catch return error.InvalidStackMap;

    while (fields.next() catch return error.InvalidStackMap) |field| {
        const entry = try rela.addManyAsArray(arena, rela_size);
        const location = code.locate(try code.moved(@intCast(field.value)));
        const info = (@as(u64, location.section.symbol) << 32) | pcrel_type;
        std.mem.writeInt(u64, entry[0..8], field.position, .little);
        std.mem.writeInt(u64, entry[8..16], info, .little);
        std.mem.writeInt(i64, entry[16..24], location.offset, .little);
        @memset(data[field.position..][0..4], 0);
    }

    return .{ .data = data, .rela = rela.items };
}
