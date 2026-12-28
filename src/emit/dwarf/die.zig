const std = @import("std");
const debug = @import("../../ir/debug.zig");

const Allocator = std.mem.Allocator;

pub const tag = struct {
    pub const array_type: u32 = 0x01;
    pub const enumeration_type: u32 = 0x04;
    pub const formal_parameter: u32 = 0x05;
    pub const lexical_block: u32 = 0x0b;
    pub const member: u32 = 0x0d;
    pub const pointer_type: u32 = 0x0f;
    pub const compile_unit: u32 = 0x11;
    pub const structure_type: u32 = 0x13;
    pub const subroutine_type: u32 = 0x15;
    pub const typedef: u32 = 0x16;
    pub const union_type: u32 = 0x17;
    pub const unspecified_parameters: u32 = 0x18;
    pub const subrange_type: u32 = 0x21;
    pub const base_type: u32 = 0x24;
    pub const const_type: u32 = 0x26;
    pub const enumerator: u32 = 0x28;
    pub const subprogram: u32 = 0x2e;
    pub const variable: u32 = 0x34;
    pub const volatile_type: u32 = 0x35;
    pub const restrict_type: u32 = 0x37;
    pub const atomic_type: u32 = 0x47;
};

pub const at = struct {
    pub const location: u32 = 0x02;
    pub const name: u32 = 0x03;
    pub const byte_size: u32 = 0x0b;
    pub const bit_size: u32 = 0x0d;
    pub const stmt_list: u32 = 0x10;
    pub const low_pc: u32 = 0x11;
    pub const high_pc: u32 = 0x12;
    pub const language: u32 = 0x13;
    pub const comp_dir: u32 = 0x1b;
    pub const const_value: u32 = 0x1c;
    pub const producer: u32 = 0x25;
    pub const prototyped: u32 = 0x27;
    pub const count: u32 = 0x37;
    pub const data_member_location: u32 = 0x38;
    pub const decl_column: u32 = 0x39;
    pub const decl_file: u32 = 0x3a;
    pub const decl_line: u32 = 0x3b;
    pub const declaration: u32 = 0x3c;
    pub const encoding: u32 = 0x3e;
    pub const external: u32 = 0x3f;
    pub const frame_base: u32 = 0x40;
    pub const type_: u32 = 0x49;
    pub const data_bit_offset: u32 = 0x6b;
    pub const linkage_name: u32 = 0x6e;
    pub const gnu_vector: u32 = 0x2107;
};

const form = struct {
    const addr: u32 = 0x01;
    const data2: u32 = 0x05;
    const data8: u32 = 0x07;
    const data1: u32 = 0x0b;
    const sdata: u32 = 0x0d;
    const strp: u32 = 0x0e;
    const udata: u32 = 0x0f;
    const ref4: u32 = 0x13;
    const sec_offset: u32 = 0x17;
    const exprloc: u32 = 0x18;
    const flag_present: u32 = 0x19;
};

pub const RelocTarget = union(enum) {
    text,
    debug_abbrev,
    debug_str,
    debug_line,
    symbol: []const u8,
};

pub const Reloc = struct {
    offset: u32,
    target: RelocTarget,
    addend: i64,
    // NOTE: an address of eight bytes, and otherwise an offset of four.
    address: bool,
};

pub fn appendInt(out: *std.ArrayList(u8), alloc: Allocator, comptime T: type, value: T) !void {
    var bytes: [@divExact(@bitSizeOf(T), 8)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    try out.appendSlice(alloc, &bytes);
}

pub fn appendUleb(out: *std.ArrayList(u8), alloc: Allocator, value: u64) !void {
    var remaining = value;
    while (true) {
        var byte: u8 = @truncate(remaining & 0x7f);
        remaining >>= 7;
        if (remaining != 0) byte |= 0x80;
        try out.append(alloc, byte);
        if (remaining == 0) return;
    }
}

pub fn appendSleb(out: *std.ArrayList(u8), alloc: Allocator, value: i64) !void {
    var remaining = value;
    while (true) {
        const byte: u8 = @truncate(@as(u64, @bitCast(remaining)) & 0x7f);
        remaining >>= 7;
        const sign = (byte & 0x40) != 0;
        if ((remaining == 0 and !sign) or (remaining == -1 and sign)) {
            return out.append(alloc, byte);
        }
        try out.append(alloc, byte | 0x80);
    }
}

const TypePatch = struct {
    offset: u32,
    type: debug.TypeRef,
};

const AttrSpec = struct {
    attr: u32,
    form: u32,
};

// NOTE: collects the attributes of one entry, whose abbreviation is only known once all are there.
pub const Writer = struct {
    alloc: Allocator,
    info: *std.ArrayList(u8),
    abbrev: *std.ArrayList(u8),
    str: *std.ArrayList(u8),
    relocs: std.ArrayList(Reloc) = .empty,
    patches: std.ArrayList(TypePatch) = .empty,
    abbrevs: std.StringHashMapUnmanaged(u32) = .empty,
    strings: std.StringHashMapUnmanaged(u32) = .empty,
    specs: std.ArrayList(AttrSpec) = .empty,
    values: std.ArrayList(u8) = .empty,
    first_reloc: usize = 0,
    first_patch: usize = 0,
    current_tag: u32 = 0,

    pub fn begin(self: *Writer, entry_tag: u32) void {
        self.current_tag = entry_tag;
        self.specs.clearRetainingCapacity();
        self.values.clearRetainingCapacity();
        self.first_reloc = self.relocs.items.len;
        self.first_patch = self.patches.items.len;
    }

    pub fn end(self: *Writer, children: bool) !void {
        var key: std.ArrayList(u8) = .empty;
        try appendUleb(&key, self.alloc, self.current_tag);
        try key.append(self.alloc, @intFromBool(children));
        for (self.specs.items) |entry| {
            try appendUleb(&key, self.alloc, entry.attr);
            try appendUleb(&key, self.alloc, entry.form);
        }

        const known = try self.abbrevs.getOrPut(self.alloc, key.items);
        if (!known.found_existing) {
            known.value_ptr.* = @intCast(self.abbrevs.count());
            try appendUleb(self.abbrev, self.alloc, known.value_ptr.*);
            try self.abbrev.appendSlice(self.alloc, key.items);
            try self.abbrev.appendSlice(self.alloc, &.{ 0, 0 });
        }

        try appendUleb(self.info, self.alloc, known.value_ptr.*);
        const base = std.math.cast(u32, self.info.items.len) orelse return error.OutputTooLarge;
        for (self.relocs.items[self.first_reloc..]) |*pending| {
            pending.offset += base;
        }
        for (self.patches.items[self.first_patch..]) |*patch| {
            patch.offset += base;
        }
        try self.info.appendSlice(self.alloc, self.values.items);
    }

    pub fn endChildren(self: *Writer) !void {
        try self.info.append(self.alloc, 0);
    }

    fn spec(self: *Writer, attr: u32, attr_form: u32) !void {
        try self.specs.append(self.alloc, .{ .attr = attr, .form = attr_form });
    }

    pub fn reloc(self: *Writer, target: RelocTarget, addend: i64, address: bool) !void {
        try self.relocs.append(self.alloc, .{
            .offset = @intCast(self.values.items.len),
            .target = target,
            .addend = addend,
            .address = address,
        });
    }

    pub fn string(self: *Writer, attr: u32, text: []const u8) !void {
        const known = try self.strings.getOrPut(self.alloc, text);
        if (!known.found_existing) {
            known.value_ptr.* = std.math.cast(u32, self.str.items.len) orelse return error.OutputTooLarge;
            try self.str.appendSlice(self.alloc, text);
            try self.str.append(self.alloc, 0);
        }
        try self.spec(attr, form.strp);
        try self.reloc(.debug_str, known.value_ptr.*, false);
        try appendInt(&self.values, self.alloc, u32, known.value_ptr.*);
    }

    pub fn name(self: *Writer, text: []const u8) !void {
        if (text.len != 0) try self.string(at.name, text);
    }

    pub fn data1(self: *Writer, attr: u32, value: u8) !void {
        try self.spec(attr, form.data1);
        try self.values.append(self.alloc, value);
    }

    pub fn data2(self: *Writer, attr: u32, value: u16) !void {
        try self.spec(attr, form.data2);
        try appendInt(&self.values, self.alloc, u16, value);
    }

    pub fn data8(self: *Writer, attr: u32, value: u64) !void {
        try self.spec(attr, form.data8);
        try appendInt(&self.values, self.alloc, u64, value);
    }

    pub fn udata(self: *Writer, attr: u32, value: u64) !void {
        try self.spec(attr, form.udata);
        try appendUleb(&self.values, self.alloc, value);
    }

    pub fn sdata(self: *Writer, attr: u32, value: i64) !void {
        try self.spec(attr, form.sdata);
        try appendSleb(&self.values, self.alloc, value);
    }

    pub fn flag(self: *Writer, attr: u32) !void {
        try self.spec(attr, form.flag_present);
    }

    pub fn textAddress(self: *Writer, attr: u32, offset: u32) !void {
        try self.spec(attr, form.addr);
        try self.reloc(.text, offset, true);
        try appendInt(&self.values, self.alloc, u64, 0);
    }

    pub fn lineOffset(self: *Writer, attr: u32) !void {
        try self.spec(attr, form.sec_offset);
        try self.reloc(.debug_line, 0, false);
        try appendInt(&self.values, self.alloc, u32, 0);
    }

    pub fn expression(self: *Writer, attr: u32, bytes: []const u8) !void {
        try self.spec(attr, form.exprloc);
        try appendUleb(&self.values, self.alloc, bytes.len);
        try self.values.appendSlice(self.alloc, bytes);
    }

    pub fn symbolAddress(self: *Writer, attr: u32, symbol: []const u8) !void {
        const op_addr: u8 = 0x03;
        try self.spec(attr, form.exprloc);
        try self.values.appendSlice(self.alloc, &.{ 9, op_addr });
        try self.reloc(.{ .symbol = symbol }, 0, true);
        try appendInt(&self.values, self.alloc, u64, 0);
    }

    // NOTE: `void` is an entry without a type.
    pub fn typeRef(self: *Writer, ref: debug.TypeRef) !void {
        if (ref == debug.void_type) return;
        try self.spec(at.type_, form.ref4);
        try self.patches.append(self.alloc, .{ .offset = @intCast(self.values.items.len), .type = ref });
        try appendInt(&self.values, self.alloc, u32, 0);
    }

    pub fn declared(self: *Writer, file: u32, line: u32, column: u32) !void {
        try self.udata(at.decl_file, file);
        try self.udata(at.decl_line, line);
        if (column != 0) try self.udata(at.decl_column, column);
    }

    pub fn patchTypes(self: *Writer, type_offsets: []const u32) void {
        for (self.patches.items) |patch| {
            std.mem.writeInt(u32, self.info.items[patch.offset..][0..4], type_offsets[patch.type - 1], .little);
        }
    }
};
