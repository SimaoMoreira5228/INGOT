const std = @import("std");
const object_types = @import("object_types.zig");
const rdi_format = @import("rdi_format.zig");
const rdi_build = @import("rdi_build.zig");

const CompiledModule = object_types.CompiledModule;

fn addSize(a: usize, b: usize) !usize {
    return std.math.add(usize, a, b) catch return error.OutputTooLarge;
}

fn alignUp(value: usize, alignment: usize) !usize {
    const rounded = try addSize(value, alignment - 1);
    return rounded & ~(alignment - 1);
}

fn serialize(gpa: std.mem.Allocator, sections: *const rdi_build.Sections) ![]u8 {
    var offsets: [rdi_format.section_count]u64 = @splat(0);
    var sizes: [rdi_format.section_count]u64 = @splat(0);
    var cursor: usize = rdi_format.section_table_off + rdi_format.section_count * rdi_format.section_entry_size;
    for (0..rdi_format.section_count) |index| {
        const kind: rdi_format.SectionKind = @fromBackingInt(@intCast(index));
        const data = sections.slice(kind);
        if (data.len == 0) continue;
        cursor = try alignUp(cursor, rdi_format.section_align);
        offsets[index] = std.math.cast(u64, cursor) orelse return error.OutputTooLarge;
        sizes[index] = std.math.cast(u64, data.len) orelse return error.OutputTooLarge;
        cursor = try addSize(cursor, data.len);
    }

    const out = try gpa.alloc(u8, cursor);
    @memset(out, 0);

    rdi_format.putU64(out, 0, rdi_format.magic);
    rdi_format.putU32(out, 8, rdi_format.encoding_version);
    rdi_format.putU32(out, 12, rdi_format.section_table_off);
    rdi_format.putU32(out, 16, rdi_format.section_count);

    for (0..rdi_format.section_count) |index| {
        const base = rdi_format.section_table_off + index * rdi_format.section_entry_size;
        rdi_format.putU32(out, base + 0, 0);
        rdi_format.putU32(out, base + 4, 0);
        rdi_format.putU64(out, base + 8, offsets[index]);
        rdi_format.putU64(out, base + 16, sizes[index]);
        rdi_format.putU64(out, base + 24, sizes[index]);
    }

    for (0..rdi_format.section_count) |index| {
        if (sizes[index] == 0) continue;
        const kind: rdi_format.SectionKind = @fromBackingInt(@intCast(index));
        const data = sections.slice(kind);
        const offset: usize = @intCast(offsets[index]);
        @memcpy(out[offset..][0..data.len], data);
    }

    return out;
}

pub fn emitFromCompiled(
    gpa: std.mem.Allocator,
    compiled: *const CompiledModule,
    exe_name: ?[]const u8,
) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sections = try rdi_build.build(arena, compiled, exe_name);
    return serialize(gpa, &sections);
}

pub fn emitRdiFromCompiled(gpa: std.mem.Allocator, compiled: *const CompiledModule) ![]u8 {
    return emitFromCompiled(gpa, compiled, null);
}
