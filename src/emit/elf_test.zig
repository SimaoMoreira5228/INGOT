const std = @import("std");
const elf = @import("elf.zig");
const codegen = @import("../target/x86_64/codegen.zig");

const ParsedSection = struct {
    name_off: u32,
    section_type: u32,
    flags: u64,
    offset: u64,
    size: u64,
    link: u32,
    info: u32,
    addralign: u64,
    entsize: u64,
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

fn readI64(bytes: []const u8, offset: usize) i64 {
    return std.mem.readInt(i64, bytes[offset..][0..8], .little);
}

fn parseSection(bytes: []const u8, shoff: usize, index: usize) ParsedSection {
    const base = shoff + index * 64;
    return .{
        .name_off = readU32(bytes, base + 0),
        .section_type = readU32(bytes, base + 4),
        .flags = readU64(bytes, base + 8),
        .offset = readU64(bytes, base + 24),
        .size = readU64(bytes, base + 32),
        .link = readU32(bytes, base + 40),
        .info = readU32(bytes, base + 44),
        .addralign = readU64(bytes, base + 48),
        .entsize = readU64(bytes, base + 56),
    };
}

fn sectionName(bytes: []const u8, shoff: usize, shstrndx: usize, index: usize) []const u8 {
    const section = parseSection(bytes, shoff, index);
    const strings = parseSection(bytes, shoff, shstrndx);
    const start = @as(usize, @intCast(strings.offset)) + section.name_off;
    const end = std.mem.indexOfScalarPos(u8, bytes, start, 0).?;
    return bytes[start..end];
}

fn symbolName(bytes: []const u8, strtab_offset: usize, name_off: u32) []const u8 {
    const start = strtab_offset + name_off;
    const end = std.mem.indexOfScalarPos(u8, bytes, start, 0).?;
    return bytes[start..end];
}

test "empty ELF object has expected header and sections" {
    const bytes = try elf.emitElf64(std.testing.allocator, &.{}, &.{}, &.{}, &.{}, &.{});
    defer std.testing.allocator.free(bytes);

    try std.testing.expectEqualSlices(u8, "\x7fELF", bytes[0..4]);
    try std.testing.expectEqual(@as(u8, 2), bytes[4]);
    try std.testing.expectEqual(@as(u8, 1), bytes[5]);
    try std.testing.expectEqual(@as(u16, 1), readU16(bytes, 16));
    try std.testing.expectEqual(@as(u16, 62), readU16(bytes, 18));
    try std.testing.expectEqual(@as(u16, 64), readU16(bytes, 52));
    try std.testing.expectEqual(@as(u16, 64), readU16(bytes, 58));
    try std.testing.expectEqual(@as(u16, 7), readU16(bytes, 60));
    try std.testing.expectEqual(@as(u16, 6), readU16(bytes, 62));

    const shoff: usize = @intCast(readU64(bytes, 40));
    try std.testing.expectEqualStrings(".text", sectionName(bytes, shoff, 6, 1));
    try std.testing.expectEqualStrings(".rela.text", sectionName(bytes, shoff, 6, 2));
    try std.testing.expectEqualStrings(".data", sectionName(bytes, shoff, 6, 3));
    try std.testing.expectEqualStrings(".symtab", sectionName(bytes, shoff, 6, 4));
    try std.testing.expectEqualStrings(".strtab", sectionName(bytes, shoff, 6, 5));
    try std.testing.expectEqualStrings(".shstrtab", sectionName(bytes, shoff, 6, 6));

    const symtab = parseSection(bytes, shoff, 4);
    try std.testing.expectEqual(@as(u64, 24), symtab.size);
    const insensitive = parseSection(bytes, shoff, 5);
    try std.testing.expectEqual(@as(u64, 1), insensitive.size);
}

test "ELF object sections, symbols, strings, and relocations" {
    const text = [_]u8{
        0x11, 0x22, 0x33, 0x44, 0xE8, 0x00, 0x00, 0x00,
        0x00, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB,
        0xCC, 0xDD, 0xEE, 0xFF, 0x01, 0x02, 0xE8, 0x00,
        0x00, 0x00, 0x00, 0x03, 0x04, 0x05, 0xE8, 0x00,
        0x00, 0x00, 0x00, 0x06, 0x07, 0x08, 0x09, 0x0A,
        0xE8, 0x00, 0x00, 0x00, 0x00, 0x0B, 0x0C, 0x0D,
    };
    const functions = [_]codegen.FunctionInfo{
        .{ .name = "alpha", .offset = 0, .size = 16 },
        .{ .name = "beta", .offset = 16, .size = 8 },
    };
    const relocs = [_]codegen.Reloc{
        .{ .offset = 4, .symbol = "alpha", .kind = .call32, .addend = -4 },
        .{ .offset = 22, .symbol = "puts", .kind = .call32, .addend = -4 },
        .{ .offset = 30, .symbol = "puts", .kind = .call32, .addend = -4 },
        .{ .offset = 40, .symbol = "gamma_missing", .kind = .call32, .addend = -12 },
    };

    const bytes = try elf.emitElf64(std.testing.allocator, &text, &functions, &relocs, &.{}, &.{});
    defer std.testing.allocator.free(bytes);

    try std.testing.expectEqualSlices(u8, "\x7fELF", bytes[0..4]);
    try std.testing.expectEqual(@as(u8, 2), bytes[4]);
    try std.testing.expectEqual(@as(u8, 1), bytes[5]);
    try std.testing.expectEqual(@as(u16, 1), readU16(bytes, 16));
    try std.testing.expectEqual(@as(u16, 62), readU16(bytes, 18));
    try std.testing.expectEqual(@as(u32, 1), readU32(bytes, 20));

    const shoff: usize = @intCast(readU64(bytes, 40));
    try std.testing.expectEqual(@as(u16, 64), readU16(bytes, 52));
    try std.testing.expectEqual(@as(u16, 64), readU16(bytes, 58));
    try std.testing.expectEqual(@as(u16, 7), readU16(bytes, 60));
    try std.testing.expectEqual(@as(u16, 6), readU16(bytes, 62));
    try std.testing.expect(shoff + 7 * 64 <= bytes.len);

    const text_section = parseSection(bytes, shoff, 1);
    try std.testing.expectEqualStrings(".text", sectionName(bytes, shoff, 6, 1));
    try std.testing.expectEqual(@as(u32, 1), text_section.section_type);
    try std.testing.expectEqual(@as(u64, 0x6), text_section.flags);
    try std.testing.expectEqual(@as(u64, 16), text_section.addralign);
    try std.testing.expectEqual(@as(u64, 0), text_section.offset % 16);
    try std.testing.expectEqual(@as(u64, text.len), text_section.size);
    const text_offset: usize = @intCast(text_section.offset);
    try std.testing.expectEqualSlices(u8, &text, bytes[text_offset..][0..text.len]);

    const rela_section = parseSection(bytes, shoff, 2);
    try std.testing.expectEqualStrings(".rela.text", sectionName(bytes, shoff, 6, 2));
    try std.testing.expectEqual(@as(u32, 4), rela_section.section_type);
    try std.testing.expectEqual(@as(u32, 4), rela_section.link);
    try std.testing.expectEqual(@as(u32, 1), rela_section.info);
    try std.testing.expectEqual(@as(u64, 8), rela_section.addralign);
    try std.testing.expectEqual(@as(u64, 24), rela_section.entsize);
    try std.testing.expectEqual(@as(u64, relocs.len * 24), rela_section.size);

    const symtab_section = parseSection(bytes, shoff, 4);
    try std.testing.expectEqualStrings(".symtab", sectionName(bytes, shoff, 6, 4));
    try std.testing.expectEqual(@as(u32, 2), symtab_section.section_type);
    try std.testing.expectEqual(@as(u32, 5), symtab_section.link);
    try std.testing.expectEqual(@as(u32, 1), symtab_section.info);
    try std.testing.expectEqual(@as(u64, 8), symtab_section.addralign);
    try std.testing.expectEqual(@as(u64, 24), symtab_section.entsize);
    try std.testing.expectEqual(@as(u64, 5 * 24), symtab_section.size);

    const strtab_section = parseSection(bytes, shoff, 5);
    const shstrtab_section = parseSection(bytes, shoff, 6);
    try std.testing.expectEqualStrings(".strtab", sectionName(bytes, shoff, 6, 5));
    try std.testing.expectEqualStrings(".shstrtab", sectionName(bytes, shoff, 6, 6));
    try std.testing.expectEqual(@as(u32, 3), strtab_section.section_type);
    try std.testing.expectEqual(@as(u32, 3), shstrtab_section.section_type);

    const symtab_offset: usize = @intCast(symtab_section.offset);
    const strtab_offset: usize = @intCast(strtab_section.offset);
    try std.testing.expectEqual(@as(u8, 0), bytes[strtab_offset]);
    for (0..24) |i| {
        try std.testing.expectEqual(@as(u8, 0), bytes[symtab_offset + i]);
    }

    const sym1 = symtab_offset + 24;
    try std.testing.expectEqualStrings("alpha", symbolName(bytes, strtab_offset, readU32(bytes, sym1)));
    try std.testing.expectEqual(@as(u8, 0x12), bytes[sym1 + 4]);
    try std.testing.expectEqual(@as(u16, 1), readU16(bytes, sym1 + 6));
    try std.testing.expectEqual(@as(u64, 0), readU64(bytes, sym1 + 8));
    try std.testing.expectEqual(@as(u64, 16), readU64(bytes, sym1 + 16));

    const sym2 = symtab_offset + 48;
    try std.testing.expectEqualStrings("beta", symbolName(bytes, strtab_offset, readU32(bytes, sym2)));
    try std.testing.expectEqual(@as(u8, 0x12), bytes[sym2 + 4]);
    try std.testing.expectEqual(@as(u16, 1), readU16(bytes, sym2 + 6));
    try std.testing.expectEqual(@as(u64, 16), readU64(bytes, sym2 + 8));
    try std.testing.expectEqual(@as(u64, 8), readU64(bytes, sym2 + 16));

    const sym3 = symtab_offset + 72;
    try std.testing.expectEqualStrings("puts", symbolName(bytes, strtab_offset, readU32(bytes, sym3)));
    try std.testing.expectEqual(@as(u8, 0x10), bytes[sym3 + 4]);
    try std.testing.expectEqual(@as(u16, 0), readU16(bytes, sym3 + 6));
    try std.testing.expectEqual(@as(u64, 0), readU64(bytes, sym3 + 8));
    try std.testing.expectEqual(@as(u64, 0), readU64(bytes, sym3 + 16));

    const sym4 = symtab_offset + 96;
    try std.testing.expectEqualStrings("gamma_missing", symbolName(bytes, strtab_offset, readU32(bytes, sym4)));
    try std.testing.expectEqual(@as(u8, 0x10), bytes[sym4 + 4]);
    try std.testing.expectEqual(@as(u16, 0), readU16(bytes, sym4 + 6));

    const rela_offset: usize = @intCast(rela_section.offset);
    const expected_syms = [_]u32{ 1, 3, 3, 4 };
    const expected_offsets = [_]u64{ 4, 22, 30, 40 };
    const expected_addends = [_]i64{ -4, -4, -4, -12 };
    for (0..relocs.len) |i| {
        const base = rela_offset + i * 24;
        try std.testing.expectEqual(expected_offsets[i], readU64(bytes, base + 0));
        const info = readU64(bytes, base + 8);
        try std.testing.expectEqual((@as(u64, expected_syms[i]) << 32) | 4, info);
        try std.testing.expectEqual(expected_addends[i], readI64(bytes, base + 16));
    }

    const duplicates = [_]codegen.FunctionInfo{
        .{ .name = "dup", .offset = 0, .size = 1 },
        .{ .name = "dup", .offset = 1, .size = 1 },
    };
    try std.testing.expectError(error.DuplicateSymbol, elf.emitElf64(std.testing.allocator, &.{}, &duplicates, &.{}, &.{}, &.{}));
}

test "ELF maps jump32 relocation to PLT32" {
    const text = [_]u8{ 0xE9, 0, 0, 0, 0 };
    const functions = [_]codegen.FunctionInfo{
        .{ .name = "caller", .offset = 0, .size = 5 },
    };
    const relocs = [_]codegen.Reloc{
        .{ .offset = 1, .symbol = "target", .kind = .jump32, .addend = -4 },
    };

    const bytes = try elf.emitElf64(std.testing.allocator, &text, &functions, &relocs, &.{}, &.{});
    defer std.testing.allocator.free(bytes);

    const shoff: usize = @intCast(readU64(bytes, 40));
    const rela_section = parseSection(bytes, shoff, 2);
    const base: usize = @intCast(rela_section.offset);
    try std.testing.expectEqual(@as(u64, 1), readU64(bytes, base));
    const info = readU64(bytes, base + 8);
    try std.testing.expectEqual(@as(u64, 4), info & 0xffffffff);
    try std.testing.expectEqual(@as(u64, 2) << 32, info & 0xffffffff00000000);
    try std.testing.expectEqual(@as(i64, -4), readI64(bytes, base + 16));
}
