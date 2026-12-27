const std = @import("std");

pub const magic: u64 = 0x0000676264646172;
pub const encoding_version: u32 = 27;
pub const section_count: usize = 43;
pub const section_table_off: u32 = 24;
pub const section_entry_size: usize = 32;
pub const section_align: usize = 8;

pub const SectionKind = enum(u32) {
    null = 0,
    top_level_info = 1,
    string_data = 2,
    string_table = 3,
    index_runs = 4,
    binary_sections = 5,
    file_path_nodes = 6,
    source_files = 7,
    line_tables = 8,
    line_info_voffs = 9,
    line_info_lines = 10,
    line_info_columns = 11,
    source_line_maps = 12,
    source_line_map_numbers = 13,
    source_line_map_ranges = 14,
    source_line_map_voffs = 15,
    units = 16,
    unit_vmap = 17,
    namespaces = 18,
    type_nodes = 19,
    udts = 20,
    members = 21,
    enum_members = 22,
    scopes = 23,
    scope_voff_data = 24,
    scope_vmap = 25,
    inline_sites = 26,
    global_variables = 27,
    global_vmap = 28,
    thread_variables = 29,
    constants = 30,
    procedures = 31,
    local_variables = 32,
    locations_bytecode_data = 33,
    locations_constant_data = 34,
    locations_set_elements = 35,
    md5_checksums = 36,
    sha1_checksums = 37,
    sha256_checksums = 38,
    timestamps = 39,
    name_maps = 40,
    name_map_buckets = 41,
    name_map_nodes = 42,
};

comptime {
    std.debug.assert(@backingInt(SectionKind.name_map_nodes) + 1 == section_count);
}

pub const sizes = struct {
    pub const top_level_info: usize = 48;
    pub const binary_section: usize = 40;
    pub const file_path_node: usize = 20;
    pub const source_file: usize = 20;
    pub const line_table: usize = 20;
    pub const line: usize = 8;
    pub const column: usize = 4;
    pub const source_line_map: usize = 20;
    pub const unit: usize = 64;
    pub const vmap_entry: usize = 16;
    pub const namespace: usize = 12;
    pub const type_node: usize = 20;
    pub const udt: usize = 32;
    pub const member: usize = 16;
    pub const enum_member: usize = 16;
    pub const scope: usize = 36;
    pub const inline_site: usize = 16;
    pub const symbol: usize = 32;
    pub const md5: usize = 16;
    pub const sha1: usize = 20;
    pub const sha256: usize = 32;
    pub const timestamp: usize = 8;
    pub const name_map: usize = 16;
    pub const name_map_bucket: usize = 8;
    pub const name_map_node: usize = 12;
};

pub const arch_x64: u32 = 1;

pub const TypeKind = enum(u16) {
    void = 0x0001,
    s8 = 0x0011,
    s16 = 0x0012,
    s32 = 0x0013,
    s64 = 0x0014,
    s128 = 0x0015,
    s256 = 0x0016,
    s512 = 0x0017,
    bf16 = 0x0019,
    f16 = 0x001a,
    f32 = 0x001b,
    f48 = 0x001d,
    f64 = 0x001e,
    f80 = 0x001f,
    f96 = 0x0020,
    f128 = 0x0021,
    ptr = 0x1001,
    function = 0x1005,
    alias = 0x2004,
};

pub const LocationKind = enum(u8) {
    null = 0,
    addr_bytecode_stream = 1,
    val_bytecode_stream = 2,
    addr_reg_plus_off = 3,
    addr_addr_reg_plus_off = 4,
    val_reg = 5,
    module_off = 6,
    tls_off = 7,
    constant_data_off = 8,
    set = 9,
};

pub const EvalOp = enum(u8) {
    stop = 0,
    mem_read = 4,
    reg_read = 5,
    frame_off = 6,
    module_off = 7,
    tls_off = 8,
    const_u8 = 11,
    const_u16 = 12,
    const_u32 = 13,
    const_u64 = 14,
    add = 21,
    trunc_signed = 42,
    push_cfa = 52,
};

pub const EvalTypeGroup = enum(u8) {
    other = 0,
    unsigned = 1,
    signed = 2,
    f32 = 3,
    f64 = 4,
    f80 = 5,
    f128 = 6,
};

pub const ContainerKind = enum(u8) {
    null = 0,
    type = 1,
    scope = 2,
    namespace = 3,
};

pub const symbol_flag_is_param: u8 = 0x1;

pub const BinarySectionFlag = struct {
    pub const read: u32 = 1 << 0;
    pub const write: u32 = 1 << 1;
    pub const execute: u32 = 1 << 2;
};

pub const language_c: u32 = 1;

pub const NameMapKind = enum(u32) {
    null = 0,
    global_variables = 1,
    thread_variables = 2,
    constants = 3,
    procedures = 4,
    types = 5,
    link_name_procedures = 6,
    normal_source_paths = 7,
    units = 8,
};

pub const name_map_count: usize = 9;

pub const location_off_mask: u64 = 0x00ffffffffffffff;

pub fn locationVoff(voff: u64) u64 {
    const kind: u64 = @backingInt(LocationKind.module_off);
    return (kind << 56) | (voff & location_off_mask);
}

pub fn locationValReg(reg_code: u8) u64 {
    const kind: u64 = @backingInt(LocationKind.val_reg);
    return (kind << 56) | (@as(u64, reg_code) << 48);
}

pub fn locationBytecode(kind: LocationKind, off: u64) u64 {
    return (@as(u64, @backingInt(kind)) << 56) | (off & location_off_mask);
}

pub fn x64RegCodeFromDwarf(reg: u16) ?u8 {
    return switch (reg) {
        0 => 1,
        1 => 3,
        2 => 2,
        3 => 4,
        4 => 7,
        5 => 8,
        6 => 6,
        7 => 5,
        8...15 => |value| @intCast(value + 1),
        16 => 23,
        17...32 => |value| @intCast(value + 24),
        33...40 => |value| @intCast(value),
        49 => 24,
        50 => 17,
        51 => 18,
        52 => 19,
        53 => 20,
        54 => 21,
        55 => 22,
        58 => 82,
        59 => 83,
        else => null,
    };
}

pub fn hash(bytes: []const u8) u64 {
    if (bytes.len == 0) return 0;
    var result: u64 = 5381;
    for (bytes) |byte| {
        result = ((result << 5) +% result) +% byte;
    }
    return result;
}

pub fn putU32(out: []u8, offset: usize, value: u32) void {
    var raw: [4]u8 = undefined;
    std.mem.writeInt(u32, &raw, value, .little);
    @memcpy(out[offset..][0..4], &raw);
}

pub fn putU64(out: []u8, offset: usize, value: u64) void {
    var raw: [8]u8 = undefined;
    std.mem.writeInt(u64, &raw, value, .little);
    @memcpy(out[offset..][0..8], &raw);
}

pub const Writer = struct {
    alloc: std.mem.Allocator,
    list: *std.ArrayList(u8),

    pub fn writeU8(self: *Writer, value: u8) !void {
        try self.list.append(self.alloc, value);
    }

    pub fn writeU16(self: *Writer, value: u16) !void {
        var raw: [2]u8 = undefined;
        std.mem.writeInt(u16, &raw, value, .little);
        try self.list.appendSlice(self.alloc, &raw);
    }

    pub fn writeU32(self: *Writer, value: u32) !void {
        var raw: [4]u8 = undefined;
        std.mem.writeInt(u32, &raw, value, .little);
        try self.list.appendSlice(self.alloc, &raw);
    }

    pub fn writeU64(self: *Writer, value: u64) !void {
        var raw: [8]u8 = undefined;
        std.mem.writeInt(u64, &raw, value, .little);
        try self.list.appendSlice(self.alloc, &raw);
    }

    pub fn bytes(self: *Writer, data: []const u8) !void {
        try self.list.appendSlice(self.alloc, data);
    }

    pub fn zeros(self: *Writer, count: usize) !void {
        try self.list.appendNTimes(self.alloc, 0, count);
    }
};

pub fn signedTypeKind(byte_size: u32) ?TypeKind {
    return switch (byte_size) {
        1 => .s8,
        2 => .s16,
        4 => .s32,
        8 => .s64,
        16 => .s128,
        32 => .s256,
        64 => .s512,
        else => null,
    };
}

pub fn floatTypeKind(byte_size: u32, name: []const u8) ?TypeKind {
    if (byte_size == 2 and std.mem.indexOf(u8, name, "bf") != null) return .bf16;
    if (std.mem.eql(u8, name, "long double")) return .f80;
    return switch (byte_size) {
        2 => .f16,
        4 => .f32,
        6 => .f48,
        8 => .f64,
        10 => .f80,
        12 => .f96,
        16 => .f128,
        else => null,
    };
}

pub fn typeKindName(kind: TypeKind) []const u8 {
    return switch (kind) {
        .void => "Void",
        .s8 => "S8",
        .s16 => "S16",
        .s32 => "S32",
        .s64 => "S64",
        .s128 => "S128",
        .s256 => "S256",
        .s512 => "S512",
        .bf16 => "BF16",
        .f16 => "F16",
        .f32 => "F32",
        .f48 => "F48",
        .f64 => "F64",
        .f80 => "F80",
        .f96 => "F96",
        .f128 => "F128",
        .ptr => "Ptr",
        .function => "Function",
        .alias => "Alias",
    };
}

pub const VMapRange = struct {
    start: u64,
    end: u64,
    idx: u32,
};

const VMapEvent = struct {
    voff: u64,
    is_start: bool,
    idx: u32,
};

fn vmapEventLessThan(_: void, a: VMapEvent, b: VMapEvent) bool {
    if (a.voff != b.voff) return a.voff < b.voff;
    if (a.is_start != b.is_start) return !a.is_start;
    return a.idx < b.idx;
}

pub fn writeVMap(alloc: std.mem.Allocator, ranges: []const VMapRange, writer: *Writer) !void {
    var events: std.ArrayList(VMapEvent) = .empty;
    for (ranges) |range| {
        if (range.end <= range.start) continue;
        try events.append(alloc, .{ .voff = range.start, .is_start = true, .idx = range.idx });
        try events.append(alloc, .{ .voff = range.end, .is_start = false, .idx = range.idx });
    }
    if (events.items.len == 0) return;
    std.mem.sort(VMapEvent, events.items, {}, vmapEventLessThan);

    var active: std.ArrayList(u32) = .empty;
    var have_last = false;
    var last_idx: u32 = 0;
    var index: usize = 0;
    while (index < events.items.len) {
        const voff = events.items[index].voff;
        while (index < events.items.len and events.items[index].voff == voff) : (index += 1) {
            const event = events.items[index];
            if (event.is_start) {
                try active.append(alloc, event.idx);
            } else {
                for (active.items, 0..) |active_idx, active_pos| {
                    if (active_idx == event.idx) {
                        _ = active.swapRemove(active_pos);
                        break;
                    }
                }
            }
        }
        const idx: u32 = if (active.items.len > 0) active.items[active.items.len - 1] else 0;
        if (!have_last or idx != last_idx) {
            try writer.writeU64(voff);
            try writer.writeU64(idx);
            have_last = true;
            last_idx = idx;
        }
    }
}
