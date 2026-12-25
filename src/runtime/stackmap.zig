const std = @import("std");

pub const magic = [_]u8{ 'I', 'G', 'S', 'M' };
pub const version: u32 = 3;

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
    suppressed: bool = false,

    pub fn record(self: *Builder, text_offset: usize) !void {
        if (!self.enabled or self.suppressed) return;
        if (text_offset > std.math.maxInt(u32)) return error.OutputTooLarge;
        try self.sites.append(self.gpa, .{
            .text_offset = @intCast(text_offset),
            .frame_size = self.frame_size,
            .roots = self.pending,
            .derived = self.pending_derived,
        });
    }
};

// NOTE: compiled tables hold offsets from the start of the code, linked ones hold self-relative offsets.
pub const Origin = union(enum) {
    compiled,
    linked: u64,
};

pub const Entry = struct {
    code_address: u64,
    frame_size: u32,
    roots: []i32,
    derived: []DerivedPair,
};

pub const Decoded = struct {
    entries: []Entry,

    pub fn deinit(self: Decoded, gpa: std.mem.Allocator) void {
        for (self.entries) |entry| {
            freeEntry(gpa, entry);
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

    fn skip(self: *Reader, count: usize) DecodeError!void {
        if (self.remaining() < count) return error.Truncated;
        self.pos += count;
    }

    fn readHeader(self: *Reader) DecodeError!u32 {
        const rest = self.bytes[self.pos..];
        if (rest.len < magic.len) return error.Truncated;
        if (!std.mem.startsWith(u8, rest, &magic)) return error.InvalidMagic;
        self.pos += magic.len;
        if (try self.readU32() != version) return error.UnsupportedVersion;
        return self.readU32();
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

pub const CodeField = struct {
    position: usize,
    value: u32,
};

pub const CodeFields = struct {
    reader: Reader,
    entries_left: u32,

    pub fn init(bytes: []const u8) DecodeError!CodeFields {
        var reader = Reader{ .bytes = bytes };
        const entry_count = try reader.readHeader();
        return .{ .reader = reader, .entries_left = entry_count };
    }

    pub fn next(self: *CodeFields) DecodeError!?CodeField {
        while (self.entries_left == 0) {
            if (self.reader.remaining() == 0) return null;
            self.entries_left = try self.reader.readHeader();
        }
        self.entries_left -= 1;

        const position = self.reader.pos;
        const value = try self.reader.readU32();
        _ = try self.reader.readU32();
        const root_count = try self.reader.readU32();
        try self.reader.skip(try checkedMul(root_count, 4));
        const derived_count = try self.reader.readU32();
        try self.reader.skip(try checkedMul(derived_count, 8));

        return .{ .position = position, .value = value };
    }
};

pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, origin: Origin) DecodeError!Decoded {
    var entries: std.ArrayList(Entry) = .empty;
    errdefer {
        for (entries.items) |entry| {
            freeEntry(gpa, entry);
        }
        entries.deinit(gpa);
    }

    var reader = Reader{ .bytes = bytes };
    var entry_count = try reader.readHeader();
    while (true) {
        if (try checkedMul(entry_count, fixed_entry_size) > reader.remaining()) return error.Truncated;
        try entries.ensureUnusedCapacity(gpa, entry_count);

        for (0..entry_count) |_| {
            entries.appendAssumeCapacity(try readEntry(gpa, &reader, origin));
        }

        // NOTE: a linker concatenates the tables of all its input objects.
        if (reader.remaining() == 0) break;
        if (!std.mem.startsWith(u8, reader.bytes[reader.pos..], &magic)) return error.TrailingData;
        entry_count = try reader.readHeader();
    }

    return .{ .entries = try entries.toOwnedSlice(gpa) };
}

fn freeEntry(gpa: std.mem.Allocator, entry: Entry) void {
    if (entry.roots.len > 0) gpa.free(entry.roots);
    if (entry.derived.len > 0) gpa.free(entry.derived);
}

fn readEntry(gpa: std.mem.Allocator, reader: *Reader, origin: Origin) DecodeError!Entry {
    const field_position = reader.pos;
    const field = try reader.readU32();
    const code_address = switch (origin) {
        .compiled => field,
        .linked => |address| address +% field_position +% @as(u64, @bitCast(@as(i64, @as(i32, @bitCast(field))))),
    };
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

    return .{
        .code_address = code_address,
        .frame_size = frame_size,
        .roots = roots,
        .derived = derived,
    };
}
