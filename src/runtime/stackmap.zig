const std = @import("std");

pub const magic = [_]u8{ 'I', 'G', 'S', 'M' };
pub const version: u32 = 2;

pub const EncodeError = error{
    OutputTooLarge,
    OutOfMemory,
};

pub const DecodeError = error{
    InvalidMagic,
    UnsupportedVersion,
    Truncated,
    TrailingData,
    OutputTooLarge,
    OutOfMemory,
};

pub const DerivedPair = struct {
    derived_slot: i32,
    base_slot: i32,
};

pub const Site = struct {
    text_offset: u32,
    frame_size: u32,
    roots: []const i32,
    derived: []const DerivedPair = &.{},
};

pub const Builder = struct {
    gpa: std.mem.Allocator,
    sites: *std.ArrayList(Site),
    frame_size: u32 = 0,
    enabled: bool = false,
    pending: []const i32 = &.{},
    pending_derived: []const DerivedPair = &.{},

    pub fn record(self: *Builder, text_offset: usize) !void {
        if (!self.enabled) return;
        if (text_offset > std.math.maxInt(u32)) return error.OutputTooLarge;
        try self.sites.append(self.gpa, .{
            .text_offset = @intCast(text_offset),
            .frame_size = self.frame_size,
            .roots = self.pending,
            .derived = self.pending_derived,
        });
    }
};

pub const Entry = struct {
    text_offset: u32,
    frame_size: u32,
    roots: []i32,
    derived: []DerivedPair,
};

pub const Decoded = struct {
    entries: []Entry,

    pub fn deinit(self: Decoded, gpa: std.mem.Allocator) void {
        for (self.entries) |entry| {
            if (entry.roots.len > 0) gpa.free(entry.roots);
            if (entry.derived.len > 0) gpa.free(entry.derived);
        }
        if (self.entries.len > 0) gpa.free(self.entries);
    }
};

const header_size: usize = 12;
const fixed_entry_size: usize = 16;

fn checkedAdd(a: usize, b: usize) error{OutputTooLarge}!usize {
    return std.math.add(usize, a, b) catch error.OutputTooLarge;
}

fn checkedMul(a: usize, b: usize) error{OutputTooLarge}!usize {
    return std.math.mul(usize, a, b) catch error.OutputTooLarge;
}

fn writeU32(bytes: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[offset..][0..4], value, .little);
}

fn writeI32(bytes: []u8, offset: usize, value: i32) void {
    std.mem.writeInt(i32, bytes[offset..][0..4], value, .little);
}

pub fn encode(gpa: std.mem.Allocator, sites: []const Site) EncodeError![]u8 {
    if (sites.len > std.math.maxInt(u32)) return error.OutputTooLarge;

    var total = header_size;
    for (sites) |site| {
        if (site.roots.len > std.math.maxInt(u32)) return error.OutputTooLarge;
        if (site.derived.len > std.math.maxInt(u32)) return error.OutputTooLarge;
        const root_bytes = try checkedMul(site.roots.len, 4);
        const derived_bytes = try checkedMul(site.derived.len, 8);
        total = try checkedAdd(total, fixed_entry_size);
        total = try checkedAdd(total, root_bytes);
        total = try checkedAdd(total, derived_bytes);
    }

    const out = try gpa.alloc(u8, total);
    @memcpy(out[0..4], &magic);
    writeU32(out, 4, version);
    writeU32(out, 8, @intCast(sites.len));

    var offset: usize = header_size;
    for (sites) |site| {
        writeU32(out, offset, site.text_offset);
        writeU32(out, offset + 4, site.frame_size);
        writeU32(out, offset + 8, @intCast(site.roots.len));
        offset += 12;

        for (site.roots) |slot| {
            writeI32(out, offset, slot);
            offset += 4;
        }

        writeU32(out, offset, @intCast(site.derived.len));
        offset += 4;
        for (site.derived) |pair| {
            writeI32(out, offset, pair.derived_slot);
            writeI32(out, offset + 4, pair.base_slot);
            offset += 8;
        }
    }
    return out;
}

const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn remaining(self: *const Reader) usize {
        return self.bytes.len - self.pos;
    }

    fn readU32(self: *Reader) DecodeError!u32 {
        if (self.remaining() < 4) return error.Truncated;
        const value = std.mem.readInt(u32, self.bytes[self.pos..][0..4], .little);
        self.pos += 4;
        return value;
    }

    fn readI32(self: *Reader) DecodeError!i32 {
        if (self.remaining() < 4) return error.Truncated;
        const value = std.mem.readInt(i32, self.bytes[self.pos..][0..4], .little);
        self.pos += 4;
        return value;
    }
};

pub fn decode(gpa: std.mem.Allocator, bytes: []const u8) DecodeError!Decoded {
    if (bytes.len < header_size) {
        if (bytes.len < magic.len) return error.Truncated;
        if (!std.mem.eql(u8, bytes[0..4], &magic)) return error.InvalidMagic;
        return error.Truncated;
    }
    if (!std.mem.eql(u8, bytes[0..4], &magic)) return error.InvalidMagic;

    var reader = Reader{ .bytes = bytes };
    reader.pos = 4;
    const format_version = try reader.readU32();
    if (format_version != version) return error.UnsupportedVersion;
    const entry_count = try reader.readU32();

    const minimum_bytes = try checkedMul(@as(usize, entry_count), fixed_entry_size);
    if (minimum_bytes > reader.remaining()) return error.Truncated;

    const entries = try gpa.alloc(Entry, @as(usize, entry_count));
    errdefer gpa.free(entries);
    var built: usize = 0;
    errdefer {
        for (entries[0..built]) |entry| {
            if (entry.roots.len > 0) gpa.free(entry.roots);
            if (entry.derived.len > 0) gpa.free(entry.derived);
        }
    }

    for (entries) |*entry| {
        const text_offset = try reader.readU32();
        const frame_size = try reader.readU32();
        const root_count = try reader.readU32();
        const root_bytes = try checkedMul(@as(usize, root_count), 4);
        if (root_bytes > reader.remaining()) return error.Truncated;
        if (reader.remaining() - root_bytes < 4) return error.Truncated;

        var roots: []i32 = &.{};
        if (root_count != 0) {
            roots = try gpa.alloc(i32, @as(usize, root_count));
        }
        errdefer if (roots.len > 0) gpa.free(roots);
        for (roots) |*slot| {
            slot.* = try reader.readI32();
        }

        const derived_count = try reader.readU32();
        const derived_bytes = try checkedMul(@as(usize, derived_count), 8);
        if (derived_bytes > reader.remaining()) return error.Truncated;

        var derived: []DerivedPair = &.{};
        if (derived_count != 0) {
            derived = try gpa.alloc(DerivedPair, @as(usize, derived_count));
        }
        errdefer if (derived.len > 0) gpa.free(derived);
        for (derived) |*pair| {
            pair.* = .{
                .derived_slot = try reader.readI32(),
                .base_slot = try reader.readI32(),
            };
        }

        entry.* = .{
            .text_offset = text_offset,
            .frame_size = frame_size,
            .roots = roots,
            .derived = derived,
        };
        built += 1;
    }

    if (reader.remaining() != 0) return error.TrailingData;
    return .{ .entries = entries };
}
