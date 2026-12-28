const std = @import("std");
const ir = @import("../mod.zig");
const format = @import("format.zig");

pub const LayoutIndices = std.AutoHashMap(*const ir.StructLayout, u32);

pub fn encodeLayouts(writer: *format.Writer, module: *const ir.Module, indices: *LayoutIndices) !void {
    const section_pos = try writer.beginSection();
    try writer.writeCount(module.layouts.items.len);
    for (module.layouts.items, 0..) |layout, i| {
        try indices.put(layout, @intCast(i));
        try writer.writeString(layout.name);
        try writer.writeU32(layout.size);
        try writer.writeU32(layout.alignment);
        try writer.writeCount(layout.fields.len);
        for (layout.fields) |field| {
            try writer.writeType(field.ty, 0);
            try writer.writeU32(field.offset);
        }
    }
    try writer.endSection(section_pos);
}

pub fn decodeLayouts(
    reader: *format.Reader,
    ctx: *ir.Context,
    module: *ir.Module,
    tmp: std.mem.Allocator,
) !void {
    const count = try reader.readCount(16);
    for (0..count) |_| {
        const name = try reader.readString();
        const size = try reader.readU32();
        const alignment = try reader.readU32();
        const fields = try tmp.alloc(ir.StructField, try reader.readCount(5));
        for (fields) |*field| {
            field.ty = try format.readType(reader, ctx, 0);
            field.offset = try reader.readU32();
        }
        _ = try module.addLayout(.{ .name = name, .size = size, .alignment = alignment, .fields = fields });
    }
}

// NOTE: zero means no struct, so a reference is the layout's index plus one.
pub fn writeReference(writer: *format.Writer, layout: ?*const ir.StructLayout, indices: *const LayoutIndices) !void {
    const present = layout orelse return writer.writeU32(0);
    const index = indices.get(present) orelse return error.UndefinedLayout;
    try writer.writeU32(index + 1);
}

pub fn readReference(reader: *format.Reader, module: *const ir.Module) !?*const ir.StructLayout {
    const reference = try reader.readU32();
    if (reference == 0) return null;
    if (reference > module.layouts.items.len) return error.UnknownLayoutIndex;
    return module.layouts.items[reference - 1];
}

pub fn writeArgAbi(writer: *format.Writer, abi: ir.ArgAbi, indices: *const LayoutIndices) !void {
    try writeReference(writer, abi.layout, indices);
    try writer.writeU8(@backingInt(std.meta.activeTag(abi.place)));
    if (abi.place == .block) {
        try writer.writeU32(abi.place.block.bytes);
        try writer.writeU32(abi.place.block.alignment);
    }
}

pub fn readArgAbi(reader: *format.Reader, module: *const ir.Module) !ir.ArgAbi {
    const layout = try readReference(reader, module);
    const place: ir.ArgPlace = switch (try reader.readU8()) {
        0 => .assigned,
        1 => .stack,
        2 => .result_register,
        3 => .integer,
        4 => .{ .block = .{ .bytes = try reader.readU32(), .alignment = try reader.readU32() } },
        else => return error.InvalidArgPlace,
    };
    return .{ .layout = layout, .place = place };
}
