const std = @import("std");
const coff = @import("../../../../src/emit/coff/mod.zig");
const codegen = @import("../../../../src/backend/x86_64/mod.zig");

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
    try std.testing.expectEqual(@as(u32, 0x60700020), text_section.characteristics);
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
    try std.testing.expectEqual(@as(u32, 40), traps_section.virtual_size);
    try std.testing.expectEqual(@as(u32, 40), traps_section.size_of_raw_data);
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
    // NOTE: each address is stored four past the trap, which is what `REL32` needs.
    try std.testing.expectEqual(@as(u32, 5), readU32(bytes, traps_offset));
    try std.testing.expectEqual(@as(u16, 42), readU16(bytes, traps_offset + 4));
    try std.testing.expectEqual(@as(u16, 0), readU16(bytes, traps_offset + 6));
    try std.testing.expectEqual(@as(u32, 7), readU32(bytes, traps_offset + 8));
    try std.testing.expectEqual(@as(u32, 9), readU32(bytes, traps_offset + 12));
    try std.testing.expectEqual(@as(u32, 0), readU32(bytes, traps_offset + 16));
    try std.testing.expectEqual(@as(u32, 19), readU32(bytes, traps_offset + 20));
    try std.testing.expectEqual(@as(u16, 3), readU16(bytes, traps_offset + 24));
    try std.testing.expectEqual(@as(u16, 0), readU16(bytes, traps_offset + 26));
    try std.testing.expectEqual(@as(u32, 0), readU32(bytes, traps_offset + 28));
    try std.testing.expectEqual(@as(u32, 0), readU32(bytes, traps_offset + 32));
    try std.testing.expectEqual(@as(u32, 0), readU32(bytes, traps_offset + 36));

    for (0..2) |i| {
        const reloc = parseReloc(bytes, traps_section.pointer_to_relocations + i * 10);
        try std.testing.expectEqual(@as(u32, @intCast(i * 20)), reloc.offset);
        try std.testing.expectEqual(@as(u32, 0), reloc.symbol_index);
        try std.testing.expectEqual(@as(u16, 4), reloc.rel_type);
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
    try std.testing.expectEqual(@as(u32, 0x60700020), text_section.characteristics);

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

    const arm_empty = try coff.emitCoff64ForArch(std.testing.allocator, .aarch64, &.{}, &.{}, &.{}, &.{}, &.{}, &.{});
    defer std.testing.allocator.free(arm_empty);
    try std.testing.expectEqual(@as(u16, 0xAA64), readU16(arm_empty, 0));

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

    const weak_extern = [_]codegen.GlobalInfo{
        .{ .name = "optional", .linkage = .weak, .is_extern = true, .offset = 0, .size = 0, .alignment = 1 },
    };
    const unused_weak = try coff.emitCoff64(
        std.testing.allocator,
        &.{},
        &.{},
        &.{},
        &.{},
        &weak_extern,
        &.{},
    );
    defer std.testing.allocator.free(unused_weak);

    const weak_reloc = [_]codegen.Reloc{
        .{ .offset = 0, .symbol = "optional", .kind = .call32, .addend = -4 },
    };
    try std.testing.expectError(
        error.Unsupported,
        coff.emitCoff64(std.testing.allocator, &.{ 0, 0, 0, 0 }, &.{}, &weak_reloc, &.{}, &weak_extern, &.{}),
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

test "COFF ARM64 object header, sections, symbols, relocations, and trap table" {
    const text = [_]u8{
        0x09, 0x00, 0x00, 0x90,
        0x29, 0x01, 0x00, 0x91,
        0x00, 0x00, 0x00, 0x94,
        0x00, 0x00, 0x00, 0x14,
    };
    const functions = [_]codegen.FunctionInfo{
        .{ .name = "arm_function_long_name", .offset = 0, .size = 16 },
    };
    const data = [_]u8{
        7, 0, 0, 0, 0, 0, 0, 0,
        9, 0, 0, 0, 0, 0, 0, 0,
    };
    const globals = [_]codegen.GlobalInfo{
        .{ .name = "arm_counter_long_name", .offset = 0, .size = 8, .alignment = 8 },
    };
    const relocs = [_]codegen.Reloc{
        .{ .offset = 0, .symbol = "arm_counter_long_name", .kind = .adr_prel_pg_hi21, .addend = 0 },
        .{ .offset = 4, .symbol = "arm_counter_long_name", .kind = .add_abs_lo12_nc, .addend = 0 },
        .{ .offset = 8, .symbol = "external_call_long_name", .kind = .call26, .addend = 0 },
        .{ .offset = 12, .symbol = "arm_function_long_name", .kind = .jump26, .addend = 0 },
    };
    const traps = [_]codegen.TrapInfo{
        .{ .offset = 4, .code = 42, .line = 7, .column = 9 },
        .{ .offset = 12, .code = 3 },
    };

    const bytes = try coff.emitCoff64ForArch(
        std.testing.allocator,
        .aarch64,
        &text,
        &functions,
        &relocs,
        &data,
        &globals,
        &traps,
    );
    defer std.testing.allocator.free(bytes);

    try std.testing.expectEqualSlices(u8, &.{ 0x64, 0xAA }, bytes[0..2]);
    try std.testing.expectEqual(@as(u16, 0xAA64), readU16(bytes, 0));
    try std.testing.expectEqual(@as(u16, 3), readU16(bytes, 2));
    try std.testing.expectEqual(@as(u32, 0), readU32(bytes, 4));
    try std.testing.expectEqual(@as(u32, 4), symbolCount(bytes));
    try std.testing.expectEqual(@as(u16, 0), readU16(bytes, 16));
    try std.testing.expectEqual(@as(u16, 0), readU16(bytes, 18));

    const strtab_offset = stringTableOffset(bytes);
    try std.testing.expectEqual(@as(u32, @intCast(bytes.len - strtab_offset)), readU32(bytes, strtab_offset));
    try std.testing.expectEqualStrings(".ingot_traps", readCString(bytes, strtab_offset + 4));

    const text_section = parseSection(bytes, 0);
    try std.testing.expectEqualStrings(".text", sectionName(bytes, text_section));
    try std.testing.expectEqual(@as(u32, text.len), text_section.virtual_size);
    try std.testing.expectEqual(@as(u32, text.len), text_section.size_of_raw_data);
    try std.testing.expectEqual(@as(u32, 0), text_section.pointer_to_raw_data % 16);
    try std.testing.expectEqual(@as(u32, 4), text_section.number_of_relocations);
    try std.testing.expect(text_section.pointer_to_relocations != 0);
    try std.testing.expectEqual(@as(u32, 0x60300020), text_section.characteristics);
    try std.testing.expectEqualSlices(u8, &text, bytes[text_section.pointer_to_raw_data..][0..text.len]);

    const data_section = parseSection(bytes, 1);
    try std.testing.expectEqualStrings(".data", sectionName(bytes, data_section));
    try std.testing.expectEqual(@as(u32, data.len), data_section.size_of_raw_data);
    try std.testing.expectEqual(@as(u32, 0), data_section.pointer_to_raw_data % 16);
    try std.testing.expectEqual(@as(u32, 0xC0500040), data_section.characteristics);
    try std.testing.expectEqualSlices(u8, &data, bytes[data_section.pointer_to_raw_data..][0..data.len]);

    const traps_section = parseSection(bytes, 2);
    try std.testing.expectEqual(@as(u8, '/'), traps_section.name_raw[0]);
    try std.testing.expectEqual(@as(u32, 0), traps_section.pointer_to_raw_data % 8);
    try std.testing.expectEqualStrings(".ingot_traps", sectionName(bytes, traps_section));
    try std.testing.expectEqual(@as(u32, 40), traps_section.virtual_size);
    try std.testing.expectEqual(@as(u32, 40), traps_section.size_of_raw_data);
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
        .{ .name = "arm_function_long_name", .value = 0, .section = 1, .sym_type = 0x20, .storage = 2 },
        .{ .name = "arm_counter_long_name", .value = 0, .section = 2, .sym_type = 0, .storage = 2 },
        .{ .name = "external_call_long_name", .value = 0, .section = 0, .sym_type = 0, .storage = 2 },
    };
    const symtab_offset = symbolTableOffset(bytes);
    for (expected_symbols, 0..) |expected, i| {
        const symbol = parseSymbol(bytes, i);
        try std.testing.expectEqualStrings(expected.name, symbol.name);
        try std.testing.expectEqual(expected.value, symbol.value);
        try std.testing.expectEqual(expected.section, symbol.section);
        try std.testing.expectEqual(expected.sym_type, symbol.sym_type);
        try std.testing.expectEqual(expected.storage, symbol.storage_class);
        try std.testing.expectEqual(@as(u8, 0), symbol.aux_count);
    }
    for (1..4) |i| {
        const offset = readU32(bytes, symtab_offset + i * 18 + 4);
        try std.testing.expect(offset >= 4);
        try std.testing.expectEqualStrings(expected_symbols[i].name, readCString(bytes, strtab_offset + @as(usize, offset)));
    }

    const expected_relocs = [_]ParsedReloc{
        .{ .offset = 0, .symbol_index = 2, .rel_type = 4 },
        .{ .offset = 4, .symbol_index = 2, .rel_type = 6 },
        .{ .offset = 8, .symbol_index = 3, .rel_type = 3 },
        .{ .offset = 12, .symbol_index = 1, .rel_type = 3 },
    };
    const expected_words = [_]u32{ 0x90000009, 0x91000129, 0x94000000, 0x14000000 };
    for (expected_relocs, expected_words, 0..) |expected, word, i| {
        const reloc = parseReloc(bytes, text_section.pointer_to_relocations + i * 10);
        try std.testing.expectEqual(expected.offset, reloc.offset);
        try std.testing.expectEqual(expected.symbol_index, reloc.symbol_index);
        try std.testing.expectEqual(expected.rel_type, reloc.rel_type);
        try std.testing.expectEqual(word, readU32(bytes, text_section.pointer_to_raw_data + expected.offset));
    }

    const traps_offset = traps_section.pointer_to_raw_data;
    try std.testing.expectEqual(@as(u32, 8), readU32(bytes, traps_offset));
    try std.testing.expectEqual(@as(u16, 42), readU16(bytes, traps_offset + 4));
    try std.testing.expectEqual(@as(u32, 7), readU32(bytes, traps_offset + 8));
    try std.testing.expectEqual(@as(u32, 9), readU32(bytes, traps_offset + 12));
    try std.testing.expectEqual(@as(u32, 16), readU32(bytes, traps_offset + 20));
    try std.testing.expectEqual(@as(u16, 3), readU16(bytes, traps_offset + 24));
    for (0..2) |i| {
        const reloc = parseReloc(bytes, traps_section.pointer_to_relocations + i * 10);
        try std.testing.expectEqual(@as(u32, @intCast(i * 20)), reloc.offset);
        try std.testing.expectEqual(@as(u32, 0), reloc.symbol_index);
        try std.testing.expectEqual(@as(u16, 0x0011), reloc.rel_type);
    }

    const again = try coff.emitCoff64ForArch(
        std.testing.allocator,
        .aarch64,
        &text,
        &functions,
        &relocs,
        &data,
        &globals,
        &traps,
    );
    defer std.testing.allocator.free(again);
    try std.testing.expectEqualSlices(u8, bytes, again);
}

test "COFF ARM64 encodes relocation addends in instructions and rejects invalid input" {
    const text = [_]u8{
        0x09, 0x00, 0x00, 0x90,
        0x29, 0x01, 0x00, 0x91,
        0x00, 0x00, 0x00, 0x94,
        0x00, 0x00, 0x00, 0x14,
    };
    const functions = [_]codegen.FunctionInfo{
        .{ .name = "arm_fn", .offset = 0, .size = 16 },
    };
    const relocs = [_]codegen.Reloc{
        .{ .offset = 0, .symbol = "arm_counter", .kind = .adr_prel_pg_hi21, .addend = 0x1004 },
        .{ .offset = 4, .symbol = "arm_counter", .kind = .add_abs_lo12_nc, .addend = 0x1004 },
        .{ .offset = 8, .symbol = "external_fn", .kind = .call26, .addend = 0 },
        .{ .offset = 12, .symbol = "arm_fn", .kind = .jump26, .addend = 0 },
    };

    const bytes = try coff.emitCoff64ForArch(
        std.testing.allocator,
        .aarch64,
        &text,
        &functions,
        &relocs,
        &.{},
        &.{},
        &.{},
    );
    defer std.testing.allocator.free(bytes);

    const text_section = parseSection(bytes, 0);
    const base = text_section.pointer_to_raw_data;
    try std.testing.expectEqual(@as(u32, 0x90008029), readU32(bytes, base));
    try std.testing.expectEqual(@as(u32, 0x91001129), readU32(bytes, base + 4));
    try std.testing.expectEqual(@as(u32, 0x94000000), readU32(bytes, base + 8));
    try std.testing.expectEqual(@as(u32, 0x14000000), readU32(bytes, base + 12));

    const negative_reloc = [_]codegen.Reloc{
        .{ .offset = 4, .symbol = "arm_counter", .kind = .add_abs_lo12_nc, .addend = -4 },
    };
    const negative_bytes = try coff.emitCoff64ForArch(
        std.testing.allocator,
        .aarch64,
        &text,
        &functions,
        &negative_reloc,
        &.{},
        &.{},
        &.{},
    );
    defer std.testing.allocator.free(negative_bytes);
    const negative_base = parseSection(negative_bytes, 0).pointer_to_raw_data;
    try std.testing.expectEqual(@as(u32, 0x913FF129), readU32(negative_bytes, negative_base + 4));

    const call_addend = [_]codegen.Reloc{
        .{ .offset = 8, .symbol = "external_fn", .kind = .call26, .addend = 4 },
    };
    try std.testing.expectError(
        error.InvalidRelocation,
        coff.emitCoff64ForArch(std.testing.allocator, .aarch64, &text, &functions, &call_addend, &.{}, &.{}, &.{}),
    );

    const unaligned = [_]codegen.Reloc{
        .{ .offset = 2, .symbol = "arm_counter", .kind = .adr_prel_pg_hi21, .addend = 0 },
    };
    try std.testing.expectError(
        error.InvalidRelocation,
        coff.emitCoff64ForArch(std.testing.allocator, .aarch64, &text, &functions, &unaligned, &.{}, &.{}, &.{}),
    );

    const past_end = [_]codegen.Reloc{
        .{ .offset = 16, .symbol = "arm_counter", .kind = .add_abs_lo12_nc, .addend = 0 },
    };
    try std.testing.expectError(
        error.InvalidRelocation,
        coff.emitCoff64ForArch(std.testing.allocator, .aarch64, &text, &functions, &past_end, &.{}, &.{}, &.{}),
    );

    const addend_too_large = [_]codegen.Reloc{
        .{ .offset = 0, .symbol = "arm_counter", .kind = .adr_prel_pg_hi21, .addend = 1 << 20 },
    };
    try std.testing.expectError(
        error.InvalidRelocation,
        coff.emitCoff64ForArch(std.testing.allocator, .aarch64, &text, &functions, &addend_too_large, &.{}, &.{}, &.{}),
    );

    const wrong_arch_kind = [_]codegen.Reloc{
        .{ .offset = 0, .symbol = "arm_counter", .kind = .call32, .addend = -4 },
    };
    try std.testing.expectError(
        error.RelocationArchMismatch,
        coff.emitCoff64ForArch(std.testing.allocator, .aarch64, &text, &functions, &wrong_arch_kind, &.{}, &.{}, &.{}),
    );

    const x86_with_aarch64_kind = [_]codegen.Reloc{
        .{ .offset = 0, .symbol = "arm_counter", .kind = .call26, .addend = 0 },
    };
    try std.testing.expectError(
        error.RelocationArchMismatch,
        coff.emitCoff64(std.testing.allocator, &text, &functions, &x86_with_aarch64_kind, &.{}, &.{}, &.{}),
    );
}
