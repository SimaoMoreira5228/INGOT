const std = @import("std");
const coff = @import("coff.zig");
const object = @import("object.zig");
const object_types = @import("object_types.zig");
const codegen = @import("../target/x86_64/codegen.zig");
const ir = @import("../ir/ir.zig");
const text_mod = @import("../ir/text.zig");

const ParsedSection = struct {
    name_raw: [8]u8,
    virtual_size: u32,
    virtual_address: u32,
    size_of_raw_data: u32,
    pointer_to_raw_data: u32,
    pointer_to_relocations: u32,
    pointer_to_linenumbers: u32,
    number_of_relocations: u16,
    number_of_linenumbers: u16,
    characteristics: u32,
};

const ParsedSymbol = struct {
    name: []const u8,
    value: u32,
    section: u16,
    sym_type: u16,
    storage_class: u8,
    aux_count: u8,
};

const ParsedReloc = struct {
    offset: u32,
    symbol_index: u32,
    rel_type: u16,
};

fn readU16(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn readU32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn readU64(bytes: []const u8, offset: usize) u64 {
    return std.mem.readInt(u64, bytes[offset..][0..8], .little);
}

fn readI32(bytes: []const u8, offset: usize) i32 {
    return std.mem.readInt(i32, bytes[offset..][0..4], .little);
}

fn readCString(bytes: []const u8, offset: usize) []const u8 {
    const end = std.mem.indexOfScalarPos(u8, bytes, offset, 0) orelse bytes.len;
    return bytes[offset..end];
}

fn symbolTableOffset(bytes: []const u8) usize {
    return @intCast(readU32(bytes, 8));
}

fn symbolCount(bytes: []const u8) u32 {
    return readU32(bytes, 12);
}

fn stringTableOffset(bytes: []const u8) usize {
    return symbolTableOffset(bytes) + @as(usize, symbolCount(bytes)) * 18;
}

fn parseSection(bytes: []const u8, index: usize) ParsedSection {
    const base = 20 + index * 40;
    var section: ParsedSection = undefined;
    @memcpy(&section.name_raw, bytes[base..][0..8]);
    section.virtual_size = readU32(bytes, base + 8);
    section.virtual_address = readU32(bytes, base + 12);
    section.size_of_raw_data = readU32(bytes, base + 16);
    section.pointer_to_raw_data = readU32(bytes, base + 20);
    section.pointer_to_relocations = readU32(bytes, base + 24);
    section.pointer_to_linenumbers = readU32(bytes, base + 28);
    section.number_of_relocations = readU16(bytes, base + 32);
    section.number_of_linenumbers = readU16(bytes, base + 34);
    section.characteristics = readU32(bytes, base + 36);
    return section;
}

fn sectionName(bytes: []const u8, section: ParsedSection) []const u8 {
    const end = std.mem.indexOfScalar(u8, &section.name_raw, 0) orelse section.name_raw.len;
    if (section.name_raw[0] != '/') return section.name_raw[0..end];

    const offset = std.fmt.parseInt(u32, section.name_raw[1..end], 10) catch return "";
    return readCString(bytes, stringTableOffset(bytes) + @as(usize, offset));
}

fn parseSymbol(bytes: []const u8, index: usize) ParsedSymbol {
    const base = symbolTableOffset(bytes) + index * 18;
    const name_first = readU32(bytes, base);
    const name_second = readU32(bytes, base + 4);

    var name: []const u8 = undefined;
    if (name_first == 0) {
        name = readCString(bytes, stringTableOffset(bytes) + @as(usize, name_second));
    } else {
        const raw = bytes[base..][0..8];
        const end = std.mem.indexOfScalar(u8, raw, 0) orelse raw.len;
        name = raw[0..end];
    }

    return .{
        .name = name,
        .value = readU32(bytes, base + 8),
        .section = readU16(bytes, base + 12),
        .sym_type = readU16(bytes, base + 14),
        .storage_class = bytes[base + 16],
        .aux_count = bytes[base + 17],
    };
}

fn parseReloc(bytes: []const u8, base: usize) ParsedReloc {
    return .{
        .offset = readU32(bytes, base + 0),
        .symbol_index = readU32(bytes, base + 4),
        .rel_type = readU16(bytes, base + 8),
    };
}

test "COFF object header, sections, symbols, relocations, and trap table" {
    const text = [_]u8{
        0x55, 0x48, 0x89, 0xE5, 0xE8, 0x00, 0x00, 0x00, 0x00,
        0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0xE9, 0x00,
        0x00, 0x00, 0x00, 0x48, 0x8D, 0x05, 0x00, 0x00, 0x00,
        0x00, 0x90, 0x90, 0xE8, 0x00, 0x00, 0x00, 0x00,
    };
    const functions = [_]codegen.FunctionInfo{
        .{ .name = "alpha", .offset = 0, .size = 16 },
        .{ .name = "beta_function", .offset = 16, .size = 19 },
    };
    const data = [_]u8{
        7, 0, 0, 0, 0, 0, 0, 0,
        9, 0, 0, 0, 0, 0, 0, 0,
    };
    const globals = [_]codegen.GlobalInfo{
        .{ .name = "counter", .offset = 0, .size = 8, .alignment = 8 },
        .{ .name = "counter_long_name", .offset = 8, .size = 8, .alignment = 8 },
    };
    const relocs = [_]codegen.Reloc{
        .{ .offset = 5, .symbol = "beta_function", .kind = .call32, .addend = -4 },
        .{ .offset = 17, .symbol = "external_jump", .kind = .jump32, .addend = -4 },
        .{ .offset = 24, .symbol = "counter", .kind = .pc32, .addend = -4 },
        .{ .offset = 31, .symbol = "external_jump", .kind = .call32, .addend = -4 },
    };
    const traps = [_]codegen.TrapInfo{
        .{ .offset = 1, .code = 42, .line = 7, .column = 9 },
        .{ .offset = 15, .code = 3 },
    };

    const bytes = try coff.emitCoff64(
        std.testing.allocator,
        &text,
        &functions,
        &relocs,
        &data,
        &globals,
        &traps,
    );
    defer std.testing.allocator.free(bytes);

    try std.testing.expectEqualSlices(u8, &.{ 0x64, 0x86 }, bytes[0..2]);
    try std.testing.expectEqual(@as(u16, 0x8664), readU16(bytes, 0));
    try std.testing.expectEqual(@as(u16, 3), readU16(bytes, 2));
    try std.testing.expectEqual(@as(u32, 0), readU32(bytes, 4));
    try std.testing.expectEqual(@as(u32, 6), symbolCount(bytes));
    try std.testing.expectEqual(@as(u16, 0), readU16(bytes, 16));
    try std.testing.expectEqual(@as(u16, 0), readU16(bytes, 18));

    const strtab_offset = stringTableOffset(bytes);
    try std.testing.expectEqual(@as(u32, 63), readU32(bytes, strtab_offset));
    try std.testing.expectEqualStrings(".ingot_traps", readCString(bytes, strtab_offset + 4));
    try std.testing.expectEqualStrings("beta_function", readCString(bytes, strtab_offset + 17));
    try std.testing.expectEqualStrings("counter_long_name", readCString(bytes, strtab_offset + 31));
    try std.testing.expectEqualStrings("external_jump", readCString(bytes, strtab_offset + 49));
    try std.testing.expectEqual(bytes.len, strtab_offset + 63);

    const text_section = parseSection(bytes, 0);
    try std.testing.expectEqualStrings(".text", sectionName(bytes, text_section));
    try std.testing.expectEqual(@as(u32, text.len), text_section.virtual_size);
    try std.testing.expectEqual(@as(u32, 0), text_section.virtual_address);
    try std.testing.expectEqual(@as(u32, text.len), text_section.size_of_raw_data);
    try std.testing.expectEqual(@as(u32, 0), text_section.pointer_to_raw_data % 16);
    try std.testing.expect(text_section.pointer_to_raw_data >= 140);
    try std.testing.expectEqual(@as(u32, 4), text_section.number_of_relocations);
    try std.testing.expect(text_section.pointer_to_relocations != 0);
    try std.testing.expectEqual(@as(u32, 0), text_section.pointer_to_linenumbers);
    try std.testing.expectEqual(@as(u16, 0), text_section.number_of_linenumbers);
    try std.testing.expectEqual(@as(u32, 0x60500020), text_section.characteristics);
    try std.testing.expectEqualSlices(u8, &text, bytes[text_section.pointer_to_raw_data..][0..text.len]);

    const data_section = parseSection(bytes, 1);
    try std.testing.expectEqualStrings(".data", sectionName(bytes, data_section));
    try std.testing.expectEqual(@as(u32, data.len), data_section.virtual_size);
    try std.testing.expectEqual(@as(u32, data.len), data_section.size_of_raw_data);
    try std.testing.expectEqual(@as(u32, 0), data_section.pointer_to_raw_data % 16);
    try std.testing.expect(data_section.pointer_to_raw_data >= text_section.pointer_to_raw_data + text.len);
    try std.testing.expectEqual(@as(u32, 0), data_section.pointer_to_relocations);
    try std.testing.expectEqual(@as(u16, 0), data_section.number_of_relocations);
    try std.testing.expectEqual(@as(u32, 0xC0500040), data_section.characteristics);
    try std.testing.expectEqualSlices(u8, &data, bytes[data_section.pointer_to_raw_data..][0..data.len]);

    const traps_section = parseSection(bytes, 2);
    try std.testing.expectEqual(@as(u8, '/'), traps_section.name_raw[0]);
    try std.testing.expectEqual(@as(u32, 0), traps_section.pointer_to_raw_data % 8);
    try std.testing.expectEqualStrings(".ingot_traps", sectionName(bytes, traps_section));
    try std.testing.expectEqual(@as(u32, 48), traps_section.virtual_size);
    try std.testing.expectEqual(@as(u32, 48), traps_section.size_of_raw_data);
    try std.testing.expect(traps_section.pointer_to_relocations != 0);
    try std.testing.expectEqual(@as(u16, 2), traps_section.number_of_relocations);
    try std.testing.expectEqual(@as(u32, 0x40400040), traps_section.characteristics);

    const expected_symbols = [_]struct {
        name: []const u8,
        value: u32,
        section: u16,
        sym_type: u16,
        storage: u8,
    }{
        .{ .name = ".text", .value = 0, .section = 1, .sym_type = 0, .storage = 3 },
        .{ .name = "alpha", .value = 0, .section = 1, .sym_type = 0x20, .storage = 2 },
        .{ .name = "beta_function", .value = 16, .section = 1, .sym_type = 0x20, .storage = 2 },
        .{ .name = "counter", .value = 0, .section = 2, .sym_type = 0, .storage = 2 },
        .{ .name = "counter_long_name", .value = 8, .section = 2, .sym_type = 0, .storage = 2 },
        .{ .name = "external_jump", .value = 0, .section = 0, .sym_type = 0, .storage = 2 },
    };
    for (expected_symbols, 0..) |expected, i| {
        const symbol = parseSymbol(bytes, i);
        try std.testing.expectEqualStrings(expected.name, symbol.name);
        try std.testing.expectEqual(expected.value, symbol.value);
        try std.testing.expectEqual(expected.section, symbol.section);
        try std.testing.expectEqual(expected.sym_type, symbol.sym_type);
        try std.testing.expectEqual(expected.storage, symbol.storage_class);
        try std.testing.expectEqual(@as(u8, 0), symbol.aux_count);
    }
    try std.testing.expectEqual(@as(u32, 0), readU32(bytes, symbolTableOffset(bytes) + 2 * 18));
    try std.testing.expectEqual(@as(u32, 17), readU32(bytes, symbolTableOffset(bytes) + 2 * 18 + 4));
    try std.testing.expectEqual(@as(u32, 0), readU32(bytes, symbolTableOffset(bytes) + 4 * 18));
    try std.testing.expectEqual(@as(u32, 31), readU32(bytes, symbolTableOffset(bytes) + 4 * 18 + 4));
    try std.testing.expectEqual(@as(u32, 0), readU32(bytes, symbolTableOffset(bytes) + 5 * 18));
    try std.testing.expectEqual(@as(u32, 49), readU32(bytes, symbolTableOffset(bytes) + 5 * 18 + 4));

    const expected_relocs = [_]ParsedReloc{
        .{ .offset = 5, .symbol_index = 2, .rel_type = 4 },
        .{ .offset = 17, .symbol_index = 5, .rel_type = 4 },
        .{ .offset = 24, .symbol_index = 3, .rel_type = 4 },
        .{ .offset = 31, .symbol_index = 5, .rel_type = 4 },
    };
    for (expected_relocs, 0..) |expected, i| {
        const reloc = parseReloc(bytes, text_section.pointer_to_relocations + i * 10);
        try std.testing.expectEqual(expected.offset, reloc.offset);
        try std.testing.expectEqual(expected.symbol_index, reloc.symbol_index);
        try std.testing.expectEqual(expected.rel_type, reloc.rel_type);
        try std.testing.expectEqual(@as(i32, 0), readI32(bytes, text_section.pointer_to_raw_data + expected.offset));
    }

    const traps_offset = traps_section.pointer_to_raw_data;
    try std.testing.expectEqual(@as(u64, 1), readU64(bytes, traps_offset));
    try std.testing.expectEqual(@as(u16, 42), readU16(bytes, traps_offset + 8));
    try std.testing.expectEqual(@as(u16, 0), readU16(bytes, traps_offset + 10));
    try std.testing.expectEqual(@as(u32, 7), readU32(bytes, traps_offset + 12));
    try std.testing.expectEqual(@as(u32, 9), readU32(bytes, traps_offset + 16));
    try std.testing.expectEqual(@as(u32, 0), readU32(bytes, traps_offset + 20));
    try std.testing.expectEqual(@as(u64, 15), readU64(bytes, traps_offset + 24));
    try std.testing.expectEqual(@as(u16, 3), readU16(bytes, traps_offset + 32));
    try std.testing.expectEqual(@as(u16, 0), readU16(bytes, traps_offset + 34));
    try std.testing.expectEqual(@as(u32, 0), readU32(bytes, traps_offset + 36));
    try std.testing.expectEqual(@as(u32, 0), readU32(bytes, traps_offset + 40));
    try std.testing.expectEqual(@as(u32, 0), readU32(bytes, traps_offset + 44));

    for (0..2) |i| {
        const reloc = parseReloc(bytes, traps_section.pointer_to_relocations + i * 10);
        try std.testing.expectEqual(@as(u32, @intCast(i * 24)), reloc.offset);
        try std.testing.expectEqual(@as(u32, 0), reloc.symbol_index);
        try std.testing.expectEqual(@as(u16, 1), reloc.rel_type);
    }
}

test "COFF empty object has fixed layout" {
    const bytes = try coff.emitCoff64(std.testing.allocator, &.{}, &.{}, &.{}, &.{}, &.{}, &.{});
    defer std.testing.allocator.free(bytes);

    try std.testing.expectEqual(@as(u16, 0x8664), readU16(bytes, 0));
    try std.testing.expectEqual(@as(u16, 3), readU16(bytes, 2));
    try std.testing.expectEqual(@as(u32, 0), readU32(bytes, 4));
    try std.testing.expectEqual(@as(u32, 144), readU32(bytes, 8));
    try std.testing.expectEqual(@as(u32, 1), readU32(bytes, 12));
    try std.testing.expectEqual(@as(u16, 0), readU16(bytes, 16));
    try std.testing.expectEqual(@as(u16, 0), readU16(bytes, 18));

    const text_section = parseSection(bytes, 0);
    try std.testing.expectEqualStrings(".text", sectionName(bytes, text_section));
    try std.testing.expectEqual(@as(u32, 0), text_section.virtual_size);
    try std.testing.expectEqual(@as(u32, 0), text_section.size_of_raw_data);
    try std.testing.expectEqual(@as(u32, 144), text_section.pointer_to_raw_data);
    try std.testing.expectEqual(@as(u32, 0), text_section.pointer_to_relocations);
    try std.testing.expectEqual(@as(u16, 0), text_section.number_of_relocations);
    try std.testing.expectEqual(@as(u32, 0x60500020), text_section.characteristics);

    const data_section = parseSection(bytes, 1);
    try std.testing.expectEqualStrings(".data", sectionName(bytes, data_section));
    try std.testing.expectEqual(@as(u32, 0), data_section.size_of_raw_data);
    try std.testing.expectEqual(@as(u32, 144), data_section.pointer_to_raw_data);
    try std.testing.expectEqual(@as(u32, 0xC0500040), data_section.characteristics);

    const traps_section = parseSection(bytes, 2);
    try std.testing.expectEqualStrings(".ingot_traps", sectionName(bytes, traps_section));
    try std.testing.expectEqual(@as(u32, 0), traps_section.size_of_raw_data);
    try std.testing.expectEqual(@as(u32, 0), traps_section.pointer_to_relocations);
    try std.testing.expectEqual(@as(u16, 0), traps_section.number_of_relocations);
    try std.testing.expectEqual(@as(u32, 0x40400040), traps_section.characteristics);

    const symbol = parseSymbol(bytes, 0);
    try std.testing.expectEqualStrings(".text", symbol.name);
    try std.testing.expectEqual(@as(u32, 0), symbol.value);
    try std.testing.expectEqual(@as(u16, 1), symbol.section);
    try std.testing.expectEqual(@as(u16, 0), symbol.sym_type);
    try std.testing.expectEqual(@as(u8, 3), symbol.storage_class);

    try std.testing.expectEqual(@as(u32, 17), readU32(bytes, 162));
    try std.testing.expectEqualStrings(".ingot_traps", readCString(bytes, 166));
    try std.testing.expectEqual(@as(usize, 179), bytes.len);
}

test "COFF encodes REL32 addends and rejects invalid input" {
    const text = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    const functions = [_]codegen.FunctionInfo{
        .{ .name = "f", .offset = 0, .size = text.len },
    };
    const relocs = [_]codegen.Reloc{
        .{ .offset = 0, .symbol = "ext_a", .kind = .call32, .addend = -8 },
        .{ .offset = 4, .symbol = "ext_b", .kind = .jump32, .addend = 0 },
        .{ .offset = 8, .symbol = "ext_a", .kind = .pc32, .addend = -4 },
    };

    const bytes = try coff.emitCoff64(
        std.testing.allocator,
        &text,
        &functions,
        &relocs,
        &.{},
        &.{},
        &.{},
    );
    defer std.testing.allocator.free(bytes);

    try std.testing.expectEqual(@as(u32, 4), symbolCount(bytes));
    const text_section = parseSection(bytes, 0);
    const base = text_section.pointer_to_raw_data;
    try std.testing.expectEqual(@as(i32, -4), readI32(bytes, base));
    try std.testing.expectEqual(@as(i32, 4), readI32(bytes, base + 4));
    try std.testing.expectEqual(@as(i32, 0), readI32(bytes, base + 8));

    const expected_symbols = [_][]const u8{ ".text", "f", "ext_a", "ext_b" };
    for (expected_symbols, 0..) |name, i| {
        try std.testing.expectEqualStrings(name, parseSymbol(bytes, i).name);
    }
    const expected_symbols_by_reloc = [_]u32{ 2, 3, 2 };
    for (expected_symbols_by_reloc, 0..) |symbol_index, i| {
        const reloc = parseReloc(bytes, text_section.pointer_to_relocations + i * 10);
        try std.testing.expectEqual(@as(u32, @intCast(i * 4)), reloc.offset);
        try std.testing.expectEqual(symbol_index, reloc.symbol_index);
        try std.testing.expectEqual(@as(u16, 4), reloc.rel_type);
    }

    const again = try coff.emitCoff64(
        std.testing.allocator,
        &text,
        &functions,
        &relocs,
        &.{},
        &.{},
        &.{},
    );
    defer std.testing.allocator.free(again);
    try std.testing.expectEqualSlices(u8, bytes, again);

    try std.testing.expectError(
        error.UnsupportedArch,
        coff.emitCoff64ForArch(std.testing.allocator, .aarch64, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}),
    );
    try std.testing.expectError(
        error.UnsupportedArch,
        coff.emitCoff64ForArch(std.testing.allocator, .riscv64, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}),
    );

    const wrong_kind = [_]codegen.Reloc{
        .{ .offset = 0, .symbol = "ext", .kind = .call26, .addend = 0 },
    };
    try std.testing.expectError(
        error.RelocationArchMismatch,
        coff.emitCoff64(std.testing.allocator, &text, &functions, &wrong_kind, &.{}, &.{}, &.{}),
    );

    const past_end = [_]codegen.Reloc{
        .{ .offset = 9, .symbol = "ext", .kind = .call32, .addend = -4 },
    };
    try std.testing.expectError(
        error.InvalidRelocation,
        coff.emitCoff64(std.testing.allocator, &text, &functions, &past_end, &.{}, &.{}, &.{}),
    );

    const addend_overflow = [_]codegen.Reloc{
        .{ .offset = 0, .symbol = "ext", .kind = .call32, .addend = 0x7fffffff },
    };
    try std.testing.expectError(
        error.InvalidRelocation,
        coff.emitCoff64(std.testing.allocator, &text, &functions, &addend_overflow, &.{}, &.{}, &.{}),
    );

    const duplicate_functions = [_]codegen.FunctionInfo{
        .{ .name = "dup", .offset = 0, .size = 4 },
        .{ .name = "dup", .offset = 4, .size = 4 },
    };
    try std.testing.expectError(
        error.DuplicateSymbol,
        coff.emitCoff64(std.testing.allocator, &text, &duplicate_functions, &.{}, &.{}, &.{}, &.{}),
    );

    const globals = [_]codegen.GlobalInfo{
        .{ .name = "f", .offset = 0, .size = 4, .alignment = 4 },
    };
    try std.testing.expectError(
        error.DuplicateSymbol,
        coff.emitCoff64(std.testing.allocator, &text, &functions, &.{}, &.{}, &globals, &.{}),
    );

    const too_many_relocs = try std.testing.allocator.alloc(codegen.Reloc, 65536);
    defer std.testing.allocator.free(too_many_relocs);
    for (too_many_relocs) |*reloc| {
        reloc.* = .{ .offset = 0, .symbol = "ext", .kind = .call32, .addend = -4 };
    }
    try std.testing.expectError(
        error.OutputTooLarge,
        coff.emitCoff64(std.testing.allocator, &text, &functions, too_many_relocs, &.{}, &.{}, &.{}),
    );
}

test "object emitter selects COFF for x86_64 and keeps ELF default" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const source =
        \\global @counter: i64 = 7
        \\extern @external_fn: i64
        \\func @inc(%x: i64) -> i64 {
        \\entry:
        \\  %p = global.addr @counter
        \\  %v = load.i64 %p, align 8
        \\  %s = add.i64 %v, %x
        \\  %e = call.i64 @external_fn(%s)
        \\  store.i64 %p, %e, align 8
        \\  ret %e
        \\}
        \\func @sites(%p: ptr, %i: i64, %len: i64) -> void {
        \\entry:
        \\  check.null %p, trap 2
        \\  check.bounds %i, %len, trap 1
        \\  trap 42
        \\}
    ;
    const mod = try text_mod.parseModule(std.testing.allocator, &ctx, source);

    const coff_bytes = try object.emitObjectBytesForArchFormat(
        std.testing.allocator,
        mod,
        .{},
        .x86_64,
        .coff,
    );
    defer std.testing.allocator.free(coff_bytes);
    try std.testing.expectEqual(@as(u16, 0x8664), readU16(coff_bytes, 0));
    try std.testing.expectEqual(@as(u16, 3), readU16(coff_bytes, 2));
    try std.testing.expectEqualStrings(".ingot_traps", sectionName(coff_bytes, parseSection(coff_bytes, 2)));
    try std.testing.expect(std.mem.indexOf(u8, coff_bytes, "external_fn") != null);

    const default_bytes = try object.emitObjectBytes(std.testing.allocator, mod, .{});
    defer std.testing.allocator.free(default_bytes);
    try std.testing.expectEqualSlices(u8, "\x7fELF", default_bytes[0..4]);

    const elf_aarch64 = try object.emitObjectBytesForArchFormat(
        std.testing.allocator,
        mod,
        .{},
        .aarch64,
        .elf,
    );
    defer std.testing.allocator.free(elf_aarch64);
    try std.testing.expectEqualSlices(u8, "\x7fELF", elf_aarch64[0..4]);
    try std.testing.expectEqual(@as(u16, 183), readU16(elf_aarch64, 18));

    try std.testing.expectError(
        error.Unsupported,
        object.emitObjectBytesForArchFormat(std.testing.allocator, mod, .{}, .aarch64, .coff),
    );
    try std.testing.expectError(
        error.Unsupported,
        object.emitObjectBytesForArchFormat(std.testing.allocator, mod, .{}, .riscv64, .coff),
    );
}

fn toolAvailable(io: std.Io, argv: []const []const u8) !bool {
    const result = std.process.run(std.testing.allocator, io, .{ .argv = argv }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    return result.term.success();
}

const link_source =
    \\global @counter: i64 = 7
    \\extern @external_fn: i64
    \\func @answer() -> i64 {
    \\entry:
    \\  %v = const.i64 42
    \\  ret %v
    \\}
    \\func @caller(%x: i64) -> i64 {
    \\entry:
    \\  %p = global.addr @counter
    \\  %v = load.i64 %p, align 8
    \\  %s = add.i64 %v, %x
    \\  %e = call.i64 @external_fn(%s)
    \\  store.i64 %p, %e, align 8
    \\  ret %e
    \\}
    \\func @sites(%p: ptr, %i: i64, %len: i64) -> void {
    \\entry:
    \\  check.null %p, trap 2
    \\  check.bounds %i, %len, trap 1
    \\  trap 42
    \\}
;

fn emitLinkObject(alloc: std.mem.Allocator) ![]u8 {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const mod = try text_mod.parseModule(alloc, &ctx, link_source);
    return object.emitObjectBytesForArchFormat(alloc, mod, .{}, .x86_64, .coff);
}

test "COFF object is accepted by llvm-readobj and llvm-objdump" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    if (!try toolAvailable(io, &.{ "llvm-readobj", "--version" })) return;

    const bytes = try emitLinkObject(alloc);
    defer alloc.free(bytes);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "case.obj", .data = bytes });
    const object_path = try tmp.dir.realPathFileAlloc(io, "case.obj", alloc);
    defer alloc.free(object_path);

    const readobj = try std.process.run(alloc, io, .{
        .argv = &.{
            "llvm-readobj",
            "--file-headers",
            "--sections",
            "--symbols",
            "--relocations",
            object_path,
        },
    });
    defer alloc.free(readobj.stdout);
    defer alloc.free(readobj.stderr);
    if (!readobj.term.success()) {
        std.debug.print("llvm-readobj failed: {s}\n", .{readobj.stderr});
        return error.TestUnexpectedResult;
    }
    const expected = [_][]const u8{
        "Format: COFF-x86-64",
        "IMAGE_FILE_MACHINE_AMD64",
        ".ingot_traps",
        "IMAGE_REL_AMD64_REL32",
        "IMAGE_REL_AMD64_ADDR64",
        "external_fn",
        "counter",
    };
    for (expected) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, readobj.stdout, needle) != null);
    }

    if (!try toolAvailable(io, &.{ "llvm-objdump", "--version" })) return;

    const objdump = try std.process.run(alloc, io, .{
        .argv = &.{ "llvm-objdump", "-d", "-r", object_path },
    });
    defer alloc.free(objdump.stdout);
    defer alloc.free(objdump.stderr);
    if (!objdump.term.success()) {
        std.debug.print("llvm-objdump failed: {s}\n", .{objdump.stderr});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(std.mem.indexOf(u8, objdump.stdout, "IMAGE_REL_AMD64_REL32") != null);
    try std.testing.expect(std.mem.indexOf(u8, objdump.stdout, "callq") != null);
}

test "COFF object links with a Windows toolchain" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var link_argv: []const []const u8 = &.{};
    if (try toolAvailable(io, &.{ "x86_64-w64-mingw32-gcc", "--version" })) {
        link_argv = &.{"x86_64-w64-mingw32-gcc"};
    } else if (try toolAvailable(io, &.{ "zig", "version" })) {
        link_argv = &.{ "zig", "cc", "-target", "x86_64-windows-gnu" };
    } else {
        return;
    }

    const bytes = try emitLinkObject(alloc);
    defer alloc.free(bytes);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "case.obj", .data = bytes });
    const harness =
        \\long external_fn(long x) { return x; }
        \\long answer(void);
        \\long caller(long x);
        \\int main(void) {
        \\    return answer() == 42 && caller(2) == 9 ? 0 : 1;
        \\}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "harness.c", .data = harness });

    const object_path = try tmp.dir.realPathFileAlloc(io, "case.obj", alloc);
    defer alloc.free(object_path);
    const harness_path = try tmp.dir.realPathFileAlloc(io, "harness.c", alloc);
    defer alloc.free(harness_path);
    const exe_path = try std.fmt.allocPrint(alloc, "{s}.exe", .{object_path});
    defer alloc.free(exe_path);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    try argv.appendSlice(alloc, link_argv);
    try argv.appendSlice(alloc, &.{ harness_path, object_path, "-o", exe_path });

    const link = try std.process.run(alloc, io, .{ .argv = argv.items });
    defer alloc.free(link.stdout);
    defer alloc.free(link.stderr);
    if (!link.term.success()) {
        std.debug.print("Windows link failed: {s}\n", .{link.stderr});
        return error.TestUnexpectedResult;
    }

    const linked = try std.Io.Dir.cwd().readFileAlloc(io, exe_path, alloc, .limited(64 * 1024 * 1024));
    defer alloc.free(linked);
    try std.testing.expectEqualSlices(u8, "MZ", linked[0..2]);
}
