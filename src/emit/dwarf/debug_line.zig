const std = @import("std");
const object_types = @import("../object_types.zig");

const DebugLine = object_types.DebugLine;

fn appendU8(out: *std.ArrayList(u8), alloc: std.mem.Allocator, value: u8) !void {
    try out.append(alloc, value);
}

fn appendU16(out: *std.ArrayList(u8), alloc: std.mem.Allocator, value: u16) !void {
    var bytes: [2]u8 = undefined;
    std.mem.writeInt(u16, &bytes, value, .little);
    try out.appendSlice(alloc, &bytes);
}

fn appendU32(out: *std.ArrayList(u8), alloc: std.mem.Allocator, value: u32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    try out.appendSlice(alloc, &bytes);
}

fn appendU64(out: *std.ArrayList(u8), alloc: std.mem.Allocator, value: u64) !void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .little);
    try out.appendSlice(alloc, &bytes);
}

fn appendUleb(out: *std.ArrayList(u8), alloc: std.mem.Allocator, value: u32) !void {
    var remaining = value;
    while (true) {
        var byte: u8 = @truncate(remaining & 0x7f);
        remaining >>= 7;
        if (remaining != 0) byte |= 0x80;
        try out.append(alloc, byte);
        if (remaining == 0) break;
    }
}

fn appendSleb(out: *std.ArrayList(u8), alloc: std.mem.Allocator, value: i32) !void {
    var remaining = value;
    while (true) {
        var byte: u8 = @truncate(@as(u32, @bitCast(remaining)) & 0x7f);
        remaining >>= 7;
        const sign = (byte & 0x40) != 0;
        if ((remaining == 0 and !sign) or (remaining == -1 and sign)) {
            try out.append(alloc, byte);
            break;
        }
        byte |= 0x80;
        try out.append(alloc, byte);
    }
}

fn patchU32(out: *std.ArrayList(u8), offset: usize, value: u32) void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    @memcpy(out.items[offset..][0..4], &bytes);
}

fn appendCString(out: *std.ArrayList(u8), alloc: std.mem.Allocator, text: []const u8) !void {
    try out.appendSlice(alloc, text);
    try out.append(alloc, 0);
}

fn lineLessThan(_: void, a: DebugLine, b: DebugLine) bool {
    return a.offset < b.offset;
}

const set_address_opcode: u8 = 2;
const end_sequence_opcode: u8 = 1;

pub fn build(
    alloc: std.mem.Allocator,
    source_files: []const []const u8,
    debug_lines: []const DebugLine,
    text_len: u32,
    out: *std.ArrayList(u8),
) !?u32 {
    if (source_files.len == 0 or debug_lines.len == 0) return null;

    const entries = try alloc.dupe(DebugLine, debug_lines);
    std.mem.sort(DebugLine, entries, {}, lineLessThan);

    const unit_start = out.items.len;
    try appendU32(out, alloc, 0);
    try appendU16(out, alloc, 5);
    try appendU8(out, alloc, 8);
    try appendU8(out, alloc, 0);
    const header_length_pos = out.items.len;
    try appendU32(out, alloc, 0);
    const header_start = out.items.len;

    try appendU8(out, alloc, 1);
    try appendU8(out, alloc, 1);
    try appendU8(out, alloc, 1);
    try appendU8(out, alloc, @bitCast(@as(i8, -5)));
    try appendU8(out, alloc, 14);
    try appendU8(out, alloc, 13);
    const standard_lengths = [_]u8{ 0, 1, 1, 1, 1, 0, 0, 0, 1, 0, 0, 1 };
    try out.appendSlice(alloc, &standard_lengths);

    try appendU8(out, alloc, 1);
    try appendUleb(out, alloc, 1);
    try appendUleb(out, alloc, 8);
    try appendUleb(out, alloc, 1);
    try appendCString(out, alloc, ".");

    try appendU8(out, alloc, 2);
    try appendUleb(out, alloc, 1);
    try appendUleb(out, alloc, 8);
    try appendUleb(out, alloc, 2);
    try appendUleb(out, alloc, 0x0f);
    try appendUleb(out, alloc, @intCast(source_files.len));
    for (source_files) |path| {
        try appendCString(out, alloc, path);
        try appendUleb(out, alloc, 0);
    }

    if (out.items.len - header_start > std.math.maxInt(u32)) return error.OutputTooLarge;
    patchU32(out, header_length_pos, @intCast(out.items.len - header_start));

    try appendU8(out, alloc, 0);
    try appendUleb(out, alloc, 9);
    try appendU8(out, alloc, set_address_opcode);
    if (out.items.len > std.math.maxInt(u32)) return error.OutputTooLarge;
    const address_offset: u32 = @intCast(out.items.len);
    try appendU64(out, alloc, 0);

    var current_addr: u32 = 0;
    var current_file: u32 = std.math.maxInt(u32);
    var current_line: u32 = 1;
    var current_column: u32 = 0;

    for (entries) |entry| {
        if (entry.file >= source_files.len) continue;
        if (entry.offset < current_addr) continue;
        if (entry.offset > current_addr) {
            try appendU8(out, alloc, 2);
            try appendUleb(out, alloc, entry.offset - current_addr);
            current_addr = entry.offset;
        }
        if (entry.file != current_file) {
            try appendU8(out, alloc, 4);
            try appendUleb(out, alloc, entry.file);
            current_file = entry.file;
        }
        if (entry.line != current_line) {
            try appendU8(out, alloc, 3);
            const delta: i32 = @as(i32, @intCast(entry.line)) - @as(i32, @intCast(current_line));
            try appendSleb(out, alloc, delta);
            current_line = entry.line;
        }
        if (entry.column != current_column) {
            try appendU8(out, alloc, 5);
            try appendUleb(out, alloc, entry.column);
            current_column = entry.column;
        }
        try appendU8(out, alloc, 1);
    }

    if (text_len > current_addr) {
        try appendU8(out, alloc, 2);
        try appendUleb(out, alloc, text_len - current_addr);
    }
    try appendU8(out, alloc, 0);
    try appendUleb(out, alloc, 1);
    try appendU8(out, alloc, end_sequence_opcode);

    if (out.items.len - unit_start - 4 > std.math.maxInt(u32)) return error.OutputTooLarge;
    patchU32(out, unit_start, @intCast(out.items.len - unit_start - 4));
    return address_offset;
}
