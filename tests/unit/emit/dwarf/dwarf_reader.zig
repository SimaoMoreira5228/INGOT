const std = @import("std");

const form_addr: u64 = 0x01;
const form_data2: u64 = 0x05;
const form_data8: u64 = 0x07;
const form_data1: u64 = 0x0b;
const form_sdata: u64 = 0x0d;
const form_strp: u64 = 0x0e;
const form_udata: u64 = 0x0f;
const form_ref4: u64 = 0x13;
const form_sec_offset: u64 = 0x17;
const form_exprloc: u64 = 0x18;
const form_flag_present: u64 = 0x19;

const at_name: u64 = 0x03;

const rela_size = 24;
const symbol_size = 24;
const unit_header_size = 12;

pub fn readInt(comptime T: type, bytes: []const u8, offset: usize) T {
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
}

pub const SectionHeader = struct {
    section_type: u32,
    flags: u64,
    offset: usize,
    size: usize,
    link: u32,
    info: u32,
    entsize: u64,
};

pub fn sectionHeader(obj: []const u8, index: usize) SectionHeader {
    const base = @as(usize, @intCast(readInt(u64, obj, 40))) + index * 64;
    return .{
        .section_type = readInt(u32, obj, base + 4),
        .flags = readInt(u64, obj, base + 8),
        .offset = @intCast(readInt(u64, obj, base + 24)),
        .size = @intCast(readInt(u64, obj, base + 32)),
        .link = readInt(u32, obj, base + 40),
        .info = readInt(u32, obj, base + 44),
        .entsize = readInt(u64, obj, base + 56),
    };
}

fn stringIn(table: []const u8, offset: usize) []const u8 {
    const end = std.mem.indexOfScalarPos(u8, table, offset, 0) orelse table.len;
    return table[offset..end];
}

fn contents(obj: []const u8, header: SectionHeader) []const u8 {
    return obj[header.offset..][0..header.size];
}

pub fn findSection(obj: []const u8, name: []const u8) ?usize {
    const count = readInt(u16, obj, 60);
    const names = contents(obj, sectionHeader(obj, readInt(u16, obj, 62)));
    const table: usize = @intCast(readInt(u64, obj, 40));
    for (0..count) |index| {
        const name_offset = readInt(u32, obj, table + index * 64);
        if (std.mem.eql(u8, stringIn(names, name_offset), name)) return index;
    }
    return null;
}

pub fn sectionBytes(obj: []const u8, name: []const u8) ?[]const u8 {
    const index = findSection(obj, name) orelse return null;
    return contents(obj, sectionHeader(obj, index));
}

pub const Relocation = struct {
    offset: u64,
    symbol: u32,
    rel_type: u32,
    addend: i64,
};

pub fn relocation(obj: []const u8, section: usize, entry: usize) Relocation {
    const base = sectionHeader(obj, section).offset + entry * rela_size;
    const info = readInt(u64, obj, base + 8);
    return .{
        .offset = readInt(u64, obj, base),
        .symbol = @intCast(info >> 32),
        .rel_type = @truncate(info),
        .addend = readInt(i64, obj, base + 16),
    };
}

// NOTE: empty for a section symbol.
pub fn symbolName(obj: []const u8, index: u32) []const u8 {
    const symbols = sectionHeader(obj, findSection(obj, ".symtab").?);
    const names = contents(obj, sectionHeader(obj, symbols.link));
    return stringIn(names, readInt(u32, obj, symbols.offset + @as(usize, index) * symbol_size));
}

fn readUleb(bytes: []const u8, pos: *usize) !u64 {
    var value: u64 = 0;
    var shift: u6 = 0;
    while (pos.* < bytes.len) {
        const byte = bytes[pos.*];
        pos.* += 1;
        value |= @as(u64, byte & 0x7f) << shift;
        if ((byte & 0x80) == 0) return value;
        if (shift > 56) return error.InvalidLeb;
        shift += 7;
    }
    return error.UnexpectedEnd;
}

pub fn readSleb(bytes: []const u8, pos: *usize) !i64 {
    var value: i64 = 0;
    var shift: u6 = 0;
    while (pos.* < bytes.len) {
        const byte = bytes[pos.*];
        pos.* += 1;
        value |= @as(i64, byte & 0x7f) << shift;
        if ((byte & 0x80) == 0) {
            if ((byte & 0x40) != 0 and shift + 7 < 64) {
                value |= @as(i64, -1) << @intCast(shift + 7);
            }
            return value;
        }
        if (shift > 56) return error.InvalidLeb;
        shift += 7;
    }
    return error.UnexpectedEnd;
}

pub const Value = union(enum) {
    number: u64,
    signed: i64,
    string: []const u8,
    reference: u32,
    expression: struct {
        bytes: []const u8,
        offset: usize,
    },
    flag,
};

pub const Attribute = struct {
    name: u64,
    value: Value,
};

pub const Die = struct {
    tag: u64,
    offset: u32,
    parent: ?usize,
    attributes: []const Attribute,
};

const Abbrev = struct {
    tag: u64,
    children: bool,
    specs: []const struct {
        name: u64,
        form: u64,
    },
};

fn parseAbbrevs(arena: std.mem.Allocator, bytes: []const u8) !std.AutoHashMapUnmanaged(u64, Abbrev) {
    var table: std.AutoHashMapUnmanaged(u64, Abbrev) = .empty;
    var pos: usize = 0;
    while (pos < bytes.len) {
        const code = try readUleb(bytes, &pos);
        if (code == 0) break;
        const tag = try readUleb(bytes, &pos);
        if (pos >= bytes.len) return error.UnexpectedEnd;
        const children = bytes[pos] != 0;
        pos += 1;

        var specs: std.ArrayList(std.meta.Child(@FieldType(Abbrev, "specs"))) = .empty;
        while (true) {
            const name = try readUleb(bytes, &pos);
            const form = try readUleb(bytes, &pos);
            if (name == 0 and form == 0) break;
            try specs.append(arena, .{ .name = name, .form = form });
        }
        try table.put(arena, code, .{ .tag = tag, .children = children, .specs = specs.items });
    }
    return table;
}

pub fn addressRelocType(obj: []const u8) u32 {
    return switch (readInt(u16, obj, 18)) {
        62 => 1,
        183 => 257,
        243 => 2,
        else => unreachable,
    };
}

// NOTE: the addresses of a relocatable object are only in its relocations, so they are applied first.
fn relocatedInfo(arena: std.mem.Allocator, obj: []const u8) ![]u8 {
    const info = try arena.dupe(u8, sectionBytes(obj, ".debug_info") orelse return error.MissingSection);
    const section = findSection(obj, ".rela.debug_info") orelse return info;
    const address = addressRelocType(obj);
    for (0..sectionHeader(obj, section).size / rela_size) |entry| {
        const found = relocation(obj, section, entry);
        if (found.rel_type != address or symbolName(obj, found.symbol).len != 0) continue;
        std.mem.writeInt(u64, info[@intCast(found.offset)..][0..8], @bitCast(found.addend), .little);
    }
    return info;
}

pub const Unit = struct {
    obj: []const u8,
    arena: std.heap.ArenaAllocator,
    dies: []const Die,

    pub fn parse(alloc: std.mem.Allocator, obj: []const u8) !Unit {
        var arena: std.heap.ArenaAllocator = .init(alloc);
        errdefer arena.deinit();
        const gpa = arena.allocator();

        const info = try relocatedInfo(gpa, obj);
        const strings = sectionBytes(obj, ".debug_str") orelse return error.MissingSection;
        const abbrev_bytes = sectionBytes(obj, ".debug_abbrev") orelse return error.MissingSection;
        const abbrevs = try parseAbbrevs(gpa, abbrev_bytes);

        var dies: std.ArrayList(Die) = .empty;
        const unit_end: usize = 4 + readInt(u32, info, 0);
        if (unit_end != info.len) return error.InvalidUnit;

        var pos: usize = unit_header_size;
        var parent: ?usize = null;
        while (pos < unit_end) {
            const offset: u32 = @intCast(pos);
            const code = try readUleb(info, &pos);
            if (code == 0) {
                const closed = parent orelse return error.InvalidUnit;
                parent = dies.items[closed].parent;
                continue;
            }
            const abbrev = abbrevs.get(code) orelse return error.InvalidAbbrev;
            const attributes = try gpa.alloc(Attribute, abbrev.specs.len);
            for (attributes, abbrev.specs) |*slot, spec| {
                slot.name = spec.name;
                slot.value = try readValue(info, &pos, spec.form, strings);
            }
            try dies.append(gpa, .{ .tag = abbrev.tag, .offset = offset, .parent = parent, .attributes = attributes });
            if (abbrev.children) parent = dies.items.len - 1;
        }
        if (parent != null) return error.InvalidUnit;

        return .{ .obj = obj, .arena = arena, .dies = dies.items };
    }

    pub fn deinit(self: *Unit) void {
        self.arena.deinit();
    }

    pub fn attribute(self: *const Unit, die: usize, name: u64) ?Value {
        for (self.dies[die].attributes) |found| {
            if (found.name == name) return found.value;
        }
        return null;
    }

    pub fn number(self: *const Unit, die: usize, name: u64) ?u64 {
        const found = self.attribute(die, name) orelse return null;
        return switch (found) {
            .number => |value| value,
            else => null,
        };
    }

    pub fn has(self: *const Unit, die: usize, name: u64) bool {
        return self.attribute(die, name) != null;
    }

    pub fn nameOf(self: *const Unit, die: usize) []const u8 {
        const found = self.attribute(die, at_name) orelse return "";
        return found.string;
    }

    // NOTE: the entry a `ref4` attribute points at.
    pub fn target(self: *const Unit, die: usize, name: u64) !usize {
        const found = self.attribute(die, name) orelse return error.MissingAttribute;
        for (self.dies, 0..) |other, index| {
            if (other.offset == found.reference) return index;
        }
        return error.DanglingReference;
    }

    pub fn expression(self: *const Unit, die: usize, name: u64) ![]const u8 {
        const found = self.attribute(die, name) orelse return error.MissingAttribute;
        return found.expression.bytes;
    }

    // NOTE: the symbol an address inside an expression is relocated against.
    pub fn symbolOf(self: *const Unit, die: usize, name: u64) ![]const u8 {
        const found = self.attribute(die, name) orelse return error.MissingAttribute;
        const section = findSection(self.obj, ".rela.debug_info") orelse return error.MissingSection;
        for (0..sectionHeader(self.obj, section).size / rela_size) |entry| {
            const reloc = relocation(self.obj, section, entry);
            if (reloc.offset == found.expression.offset + 1) return symbolName(self.obj, reloc.symbol);
        }
        return error.MissingRelocation;
    }

    // NOTE: the direct child of `parent` with the tag and, unless null, the name.
    pub fn child(self: *const Unit, parent: usize, tag: u64, name: ?[]const u8) !usize {
        for (self.dies, 0..) |die, index| {
            if (die.parent != parent or die.tag != tag) continue;
            if (name) |wanted| {
                if (!std.mem.eql(u8, self.nameOf(index), wanted)) continue;
            }
            return index;
        }
        return error.MissingEntry;
    }

    pub fn childCount(self: *const Unit, parent: usize, tag: u64) usize {
        var count: usize = 0;
        for (self.dies) |die| {
            if (die.parent == parent and die.tag == tag) count += 1;
        }
        return count;
    }
};

fn readValue(info: []const u8, pos: *usize, form: u64, strings: []const u8) !Value {
    const start = pos.*;
    switch (form) {
        form_addr, form_data8 => {
            pos.* += 8;
            return .{ .number = readInt(u64, info, start) };
        },
        form_data2 => {
            pos.* += 2;
            return .{ .number = readInt(u16, info, start) };
        },
        form_data1 => {
            pos.* += 1;
            return .{ .number = info[start] };
        },
        form_sec_offset => {
            pos.* += 4;
            return .{ .number = readInt(u32, info, start) };
        },
        form_ref4 => {
            pos.* += 4;
            return .{ .reference = readInt(u32, info, start) };
        },
        form_strp => {
            pos.* += 4;
            return .{ .string = stringIn(strings, readInt(u32, info, start)) };
        },
        form_udata => return .{ .number = try readUleb(info, pos) },
        form_sdata => return .{ .signed = try readSleb(info, pos) },
        form_exprloc => {
            const length: usize = @intCast(try readUleb(info, pos));
            const offset = pos.*;
            if (offset + length > info.len) return error.UnexpectedEnd;
            pos.* += length;
            return .{ .expression = .{ .bytes = info[offset..][0..length], .offset = offset } };
        },
        form_flag_present => return .flag,
        else => return error.UnsupportedForm,
    }
}

// NOTE: the offset from the frame base of a plain `DW_OP_fbreg` location.
pub fn frameOffset(expression: []const u8) !i64 {
    const op_fbreg: u8 = 0x91;
    if (expression.len < 2 or expression[0] != op_fbreg) return error.UnexpectedOpcode;
    var pos: usize = 1;
    const offset = try readSleb(expression, &pos);
    if (pos != expression.len) return error.TrailingLocation;
    return offset;
}

pub fn toolAvailable(io: std.Io, argv: []const []const u8) !bool {
    const result = std.process.run(std.testing.allocator, io, .{ .argv = argv }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    return result.term.success();
}

pub fn runTool(alloc: std.mem.Allocator, io: std.Io, argv: []const []const u8) ![]u8 {
    const result = try std.process.run(alloc, io, .{ .argv = argv });
    defer alloc.free(result.stderr);
    if (!result.term.success()) {
        alloc.free(result.stdout);
        return error.TestUnexpectedResult;
    }
    return result.stdout;
}

pub fn expectVerified(alloc: std.mem.Allocator, obj: []const u8) !void {
    const io = std.testing.io;
    if (!try toolAvailable(io, &.{ "llvm-dwarfdump", "--version" })) return;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "debug.o", .data = obj });
    const path = try tmp.dir.realPathFileAlloc(io, "debug.o", alloc);
    defer alloc.free(path);

    const report = try runTool(alloc, io, &.{ "llvm-dwarfdump", "--verify", path });
    defer alloc.free(report);
    try std.testing.expect(std.mem.indexOf(u8, report, "No errors.") != null);
}
