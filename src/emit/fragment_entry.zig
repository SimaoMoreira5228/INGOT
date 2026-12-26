const std = @import("std");
const object_types = @import("types.zig");
const runtime_stackmap = @import("../runtime/stackmap.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Key = [32]u8;
pub const Reloc = object_types.Reloc;
pub const TrapInfo = object_types.TrapInfo;
pub const UnwindInfo = object_types.UnwindInfo;

pub const entry_magic = [_]u8{ 'I', 'G', 'F', 'R' };
pub const entry_version: u32 = 1;
pub const entry_extension = ".igfr";
pub const key_hex_len: usize = 64;

const entry_header_len: usize = 4 + 4 + 32 + 8 + 32;
const magic_offset: usize = 0;
const version_offset: usize = magic_offset + 4;
const key_offset: usize = version_offset + 4;
const length_offset: usize = key_offset + 32;
const hash_offset: usize = length_offset + 8;

pub const Fragment = struct {
    code: []const u8,
    relocs: []const Reloc,
    traps: []const TrapInfo,
    sites: []const runtime_stackmap.Site,
    unwind: UnwindInfo,
};

const EncodeError = error{
    OutOfMemory,
    OutputTooLarge,
};

const Writer = struct {
    gpa: std.mem.Allocator,
    limit: usize,
    buf: std.ArrayList(u8) = .empty,

    fn init(gpa: std.mem.Allocator, limit: usize) Writer {
        return .{ .gpa = gpa, .limit = limit };
    }

    fn deinit(self: *Writer) void {
        self.buf.deinit(self.gpa);
    }

    fn grow(self: *Writer, extra: usize) EncodeError!void {
        const next = std.math.add(usize, self.buf.items.len, extra) catch return error.OutputTooLarge;
        if (next > self.limit) return error.OutputTooLarge;
        try self.buf.ensureUnusedCapacity(self.gpa, extra);
    }

    fn bytes(self: *Writer, data: []const u8) EncodeError!void {
        try self.grow(data.len);
        self.buf.appendSliceAssumeCapacity(data);
    }

    fn putU8(self: *Writer, value: u8) EncodeError!void {
        try self.bytes(&.{value});
    }

    fn putU16(self: *Writer, value: u16) EncodeError!void {
        var raw: [2]u8 = undefined;
        std.mem.writeInt(u16, &raw, value, .little);
        try self.bytes(&raw);
    }

    fn putU32(self: *Writer, value: u32) EncodeError!void {
        var raw: [4]u8 = undefined;
        std.mem.writeInt(u32, &raw, value, .little);
        try self.bytes(&raw);
    }

    fn putU64(self: *Writer, value: u64) EncodeError!void {
        var raw: [8]u8 = undefined;
        std.mem.writeInt(u64, &raw, value, .little);
        try self.bytes(&raw);
    }

    fn putI32(self: *Writer, value: i32) EncodeError!void {
        try self.putU32(@bitCast(value));
    }

    fn putI64(self: *Writer, value: i64) EncodeError!void {
        try self.putU64(@bitCast(value));
    }

    fn putBool(self: *Writer, value: bool) EncodeError!void {
        try self.putU8(@intFromBool(value));
    }

    fn putString(self: *Writer, value: []const u8) EncodeError!void {
        const length = std.math.cast(u32, value.len) orelse return error.OutputTooLarge;
        try self.putU32(length);
        try self.bytes(value);
    }
};

const DecodeError = error{
    CorruptEntry,
    OutOfMemory,
};

const Reader = struct {
    data: []const u8,
    pos: usize = 0,

    fn remaining(self: *const Reader) usize {
        return self.data.len - self.pos;
    }

    fn take(self: *Reader, count: usize) DecodeError![]const u8 {
        if (count > self.remaining()) return error.CorruptEntry;
        const result = self.data[self.pos..][0..count];
        self.pos += count;
        return result;
    }

    fn readU8(self: *Reader) DecodeError!u8 {
        return (try self.take(1))[0];
    }

    fn readU16(self: *Reader) DecodeError!u16 {
        return std.mem.readInt(u16, (try self.take(2))[0..2], .little);
    }

    fn readU32(self: *Reader) DecodeError!u32 {
        return std.mem.readInt(u32, (try self.take(4))[0..4], .little);
    }

    fn readU64(self: *Reader) DecodeError!u64 {
        return std.mem.readInt(u64, (try self.take(8))[0..8], .little);
    }

    fn readI32(self: *Reader) DecodeError!i32 {
        return @bitCast(try self.readU32());
    }

    fn readI64(self: *Reader) DecodeError!i64 {
        return @bitCast(try self.readU64());
    }

    fn readBool(self: *Reader) DecodeError!bool {
        return switch (try self.readU8()) {
            0 => false,
            1 => true,
            else => error.CorruptEntry,
        };
    }

    fn readString(self: *Reader, allocator: std.mem.Allocator) DecodeError![]const u8 {
        const length = try self.readU32();
        const bytes = try self.take(length);
        return try allocator.dupe(u8, bytes);
    }
};

pub fn encode(
    gpa: std.mem.Allocator,
    key: Key,
    code: []const u8,
    relocs: []const Reloc,
    traps: []const TrapInfo,
    sites: []const runtime_stackmap.Site,
    unwind: UnwindInfo,
    limit: usize,
) EncodeError![]u8 {
    if (limit < entry_header_len) return error.OutputTooLarge;
    if (unwind.saved_count > object_types.max_saved_regs) return error.OutputTooLarge;
    if (relocs.len > std.math.maxInt(u32)) return error.OutputTooLarge;
    if (traps.len > std.math.maxInt(u32)) return error.OutputTooLarge;
    if (sites.len > std.math.maxInt(u32)) return error.OutputTooLarge;
    if (code.len > std.math.maxInt(u32)) return error.OutputTooLarge;

    var writer = Writer.init(gpa, limit);
    errdefer writer.deinit();
    try writer.grow(entry_header_len);
    writer.buf.appendNTimesAssumeCapacity(0, entry_header_len);

    try writer.putString(code);
    try writer.putU32(@intCast(relocs.len));
    for (relocs) |reloc| {
        try writer.putU32(reloc.offset);
        try writer.putString(reloc.symbol);
        try writer.putU32(@intCast(@backingInt(reloc.kind)));
        try writer.putI64(reloc.addend);
        if (reloc.anchor) |anchor| {
            try writer.putBool(true);
            try writer.putU32(anchor);
        } else {
            try writer.putBool(false);
        }
    }
    try writer.putU32(@intCast(traps.len));
    for (traps) |trap| {
        try writer.putU32(trap.offset);
        try writer.putU16(trap.code);
        try writer.putU32(trap.file);
        try writer.putU32(trap.line);
        try writer.putU32(trap.column);
    }
    try writer.putU32(@intCast(sites.len));
    for (sites) |site| {
        if (site.roots.len > std.math.maxInt(u32) or site.derived.len > std.math.maxInt(u32)) {
            return error.OutputTooLarge;
        }
        try writer.putU32(site.text_offset);
        try writer.putU32(site.frame_size);
        try writer.putU32(@intCast(site.roots.len));
        for (site.roots) |root| try writer.putI32(root);
        try writer.putU32(@intCast(site.derived.len));
        for (site.derived) |pair| {
            try writer.putI32(pair.derived_slot);
            try writer.putI32(pair.base_slot);
        }
    }
    try writer.putU32(unwind.ra_signed_from);
    try writer.putU32(unwind.prologue_end);
    try writer.putU32(unwind.cfa_offset);
    try writer.putU32(unwind.frame_size);
    try writer.putU32(unwind.alloc_end);
    if (unwind.anchor_slot) |slot| {
        try writer.putBool(true);
        try writer.putU32(slot);
    } else {
        try writer.putBool(false);
    }
    try writer.putU32(unwind.anchor_bias);
    if (unwind.cfa_register) |register| {
        try writer.putBool(true);
        try writer.putU16(register);
    } else {
        try writer.putBool(false);
    }
    try writer.putU32(unwind.cfa_register_end);
    try writer.putU8(unwind.saved_count);
    for (unwind.saved_regs[0..unwind.saved_count]) |saved| {
        try writer.putU16(saved.reg);
        try writer.putI32(saved.cfa_offset);
        try writer.putU32(saved.code_offset);
        try writer.putBool(saved.pushed);
    }

    const payload_len = writer.buf.items.len - entry_header_len;
    @memcpy(writer.buf.items[magic_offset..][0..4], &entry_magic);
    std.mem.writeInt(u32, writer.buf.items[version_offset..][0..4], entry_version, .little);
    @memcpy(writer.buf.items[key_offset..][0..32], key[0..]);
    std.mem.writeInt(u64, writer.buf.items[length_offset..][0..8], @intCast(payload_len), .little);
    var hasher = Sha256.init(.{});
    hasher.update(key[0..]);
    hasher.update(writer.buf.items[entry_header_len..]);
    hasher.final(writer.buf.items[hash_offset..][0..32]);
    return writer.buf.toOwnedSlice(gpa);
}

pub fn decode(
    arena: std.mem.Allocator,
    data: []const u8,
    key: Key,
    limit: usize,
) DecodeError!Fragment {
    if (limit < entry_header_len or data.len > limit or data.len < entry_header_len) {
        return error.CorruptEntry;
    }
    if (!std.mem.eql(u8, data[magic_offset..][0..4], &entry_magic)) return error.CorruptEntry;
    if (std.mem.readInt(u32, data[version_offset..][0..4], .little) != entry_version) {
        return error.CorruptEntry;
    }
    if (!std.mem.eql(u8, data[key_offset..][0..32], key[0..])) return error.CorruptEntry;
    const payload_len_raw = std.mem.readInt(u64, data[length_offset..][0..8], .little);
    if (payload_len_raw > std.math.maxInt(usize)) return error.CorruptEntry;
    const payload_len: usize = @intCast(payload_len_raw);
    if (data.len - entry_header_len != payload_len) return error.CorruptEntry;

    const payload = data[entry_header_len..];
    var hasher = Sha256.init(.{});
    hasher.update(key[0..]);
    hasher.update(payload);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    if (!std.mem.eql(u8, data[hash_offset..][0..32], &digest)) return error.CorruptEntry;
    return decodePayload(arena, payload);
}

fn decodePayload(arena: std.mem.Allocator, payload: []const u8) DecodeError!Fragment {
    var reader = Reader{ .data = payload };

    const code_length = try reader.readU32();
    const code = try arena.dupe(u8, try reader.take(code_length));

    const reloc_count_raw = try reader.readU32();
    const reloc_count: usize = @intCast(reloc_count_raw);
    if (reloc_count > reader.remaining() / 21) return error.CorruptEntry;
    const relocs = try arena.alloc(Reloc, reloc_count);
    for (relocs) |*dest| {
        const offset = try reader.readU32();
        const symbol = try reader.readString(arena);
        const kind = try decodeRelocKind(try reader.readU32());
        const addend = try reader.readI64();
        const anchor = if (try reader.readBool()) try reader.readU32() else null;
        dest.* = .{
            .offset = offset,
            .symbol = symbol,
            .kind = kind,
            .addend = addend,
            .anchor = anchor,
        };
    }

    const trap_count_raw = try reader.readU32();
    const trap_count: usize = @intCast(trap_count_raw);
    if (trap_count > reader.remaining() / 18) return error.CorruptEntry;
    const traps = try arena.alloc(TrapInfo, trap_count);
    for (traps) |*dest| {
        dest.* = .{
            .offset = try reader.readU32(),
            .code = try reader.readU16(),
            .file = try reader.readU32(),
            .line = try reader.readU32(),
            .column = try reader.readU32(),
        };
    }

    const site_count_raw = try reader.readU32();
    const site_count: usize = @intCast(site_count_raw);
    if (site_count > reader.remaining() / 16) return error.CorruptEntry;
    const sites = try arena.alloc(runtime_stackmap.Site, site_count);
    for (sites) |*dest| {
        const text_offset = try reader.readU32();
        const frame_size = try reader.readU32();
        const root_count_raw = try reader.readU32();
        const root_count: usize = @intCast(root_count_raw);
        if (root_count > reader.remaining() / @sizeOf(i32)) return error.CorruptEntry;
        const roots = try arena.alloc(i32, root_count);
        for (roots) |*root| root.* = try reader.readI32();
        const derived_count_raw = try reader.readU32();
        const derived_count: usize = @intCast(derived_count_raw);
        if (derived_count > reader.remaining() / (2 * @sizeOf(i32))) return error.CorruptEntry;
        const derived = try arena.alloc(runtime_stackmap.DerivedPair, derived_count);
        for (derived) |*pair| {
            pair.* = .{
                .derived_slot = try reader.readI32(),
                .base_slot = try reader.readI32(),
            };
        }
        dest.* = .{
            .text_offset = text_offset,
            .frame_size = frame_size,
            .roots = roots,
            .derived = derived,
        };
    }

    var unwind = UnwindInfo{};
    unwind.ra_signed_from = try reader.readU32();
    unwind.prologue_end = try reader.readU32();
    unwind.cfa_offset = try reader.readU32();
    unwind.frame_size = try reader.readU32();
    unwind.alloc_end = try reader.readU32();
    unwind.anchor_slot = if (try reader.readBool()) try reader.readU32() else null;
    unwind.anchor_bias = try reader.readU32();
    unwind.cfa_register = if (try reader.readBool()) try reader.readU16() else null;
    unwind.cfa_register_end = try reader.readU32();
    const saved_count = try reader.readU8();
    if (saved_count > object_types.max_saved_regs) return error.CorruptEntry;
    if (reader.remaining() < @as(usize, saved_count) * 11) return error.CorruptEntry;
    unwind.saved_count = saved_count;
    for (0..saved_count) |index| {
        unwind.saved_regs[index] = .{
            .reg = try reader.readU16(),
            .cfa_offset = try reader.readI32(),
            .code_offset = try reader.readU32(),
            .pushed = try reader.readBool(),
        };
    }
    if (reader.remaining() != 0) return error.CorruptEntry;

    return .{
        .code = code,
        .relocs = relocs,
        .traps = traps,
        .sites = sites,
        .unwind = unwind,
    };
}

fn decodeRelocKind(raw: u32) DecodeError!object_types.RelocKind {
    inline for (@typeInfo(object_types.RelocKind).@"enum".field_values) |field_value| {
        if (field_value == raw) return @fromBackingInt(@intCast(raw));
    }
    return error.CorruptEntry;
}
