const std = @import("std");
const elf = @import("../../../src/emit/elf/mod.zig");
const object_types = @import("../../../src/emit/types.zig");
const codegen = @import("../../../src/backend/x86_64/mod.zig");
const ir = @import("../../../src/ir/mod.zig");
const ir_text = @import("../../../src/ir/text/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const binary = @import("../../../src/ir/binary/mod.zig");
const jit_mod = @import("../../../src/jit/mod.zig");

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
    const bytes = try elf.emitElf64(std.testing.allocator, &.{}, &.{}, &.{}, &.{}, &.{}, &.{});
    defer std.testing.allocator.free(bytes);

    try std.testing.expectEqualSlices(u8, "\x7fELF", bytes[0..4]);
    try std.testing.expectEqual(@as(u8, 2), bytes[4]);
    try std.testing.expectEqual(@as(u8, 1), bytes[5]);
    try std.testing.expectEqual(@as(u16, 1), readU16(bytes, 16));
    try std.testing.expectEqual(@as(u16, 62), readU16(bytes, 18));
    try std.testing.expectEqual(@as(u16, 64), readU16(bytes, 52));
    try std.testing.expectEqual(@as(u16, 64), readU16(bytes, 58));
    try std.testing.expectEqual(@as(u16, 12), readU16(bytes, 60));
    try std.testing.expectEqual(@as(u16, 8), readU16(bytes, 62));

    const shoff: usize = @intCast(readU64(bytes, 40));
    try std.testing.expectEqualStrings(".text", sectionName(bytes, shoff, 8, 1));
    try std.testing.expectEqualStrings(".rela.text", sectionName(bytes, shoff, 8, 2));
    try std.testing.expectEqualStrings(".data", sectionName(bytes, shoff, 8, 3));
    try std.testing.expectEqualStrings(".ingot_traps", sectionName(bytes, shoff, 8, 4));
    try std.testing.expectEqualStrings(".rela.ingot_traps", sectionName(bytes, shoff, 8, 5));
    try std.testing.expectEqualStrings(".symtab", sectionName(bytes, shoff, 8, 6));
    try std.testing.expectEqualStrings(".strtab", sectionName(bytes, shoff, 8, 7));
    try std.testing.expectEqualStrings(".shstrtab", sectionName(bytes, shoff, 8, 8));

    const traps = parseSection(bytes, shoff, 4);
    try std.testing.expectEqual(@as(u32, 1), traps.section_type);
    try std.testing.expectEqual(@as(u64, 0x2), traps.flags);
    try std.testing.expectEqual(@as(u64, 0), traps.size);
    try std.testing.expectEqual(@as(u64, 4), traps.addralign);
    try std.testing.expectEqual(@as(u64, 20), traps.entsize);
    try std.testing.expectEqualStrings(".eh_frame", sectionName(bytes, shoff, 8, 9));
    try std.testing.expectEqualStrings(".rela.eh_frame", sectionName(bytes, shoff, 8, 10));

    const rela_traps = parseSection(bytes, shoff, 5);
    try std.testing.expectEqual(@as(u32, 4), rela_traps.section_type);
    try std.testing.expectEqual(@as(u64, 0x40), rela_traps.flags);
    try std.testing.expectEqual(@as(u32, 6), rela_traps.link);
    try std.testing.expectEqual(@as(u32, 4), rela_traps.info);
    try std.testing.expectEqual(@as(u64, 0), rela_traps.size);
    try std.testing.expectEqual(@as(u64, 8), rela_traps.addralign);
    try std.testing.expectEqual(@as(u64, 24), rela_traps.entsize);

    const symtab = parseSection(bytes, shoff, 6);
    try std.testing.expectEqual(@as(u64, 48), symtab.size);
    try std.testing.expectEqual(@as(u32, 7), symtab.link);
    try std.testing.expectEqual(@as(u32, 2), symtab.info);
    const symtab_offset: usize = @intCast(symtab.offset);
    const text_symbol = symtab_offset + 24;
    try std.testing.expectEqual(@as(u32, 0), readU32(bytes, text_symbol));
    try std.testing.expectEqual(@as(u8, 0x03), bytes[text_symbol + 4]);
    try std.testing.expectEqual(@as(u8, 0), bytes[text_symbol + 5]);
    try std.testing.expectEqual(@as(u16, 1), readU16(bytes, text_symbol + 6));
    try std.testing.expectEqual(@as(u64, 0), readU64(bytes, text_symbol + 8));
    try std.testing.expectEqual(@as(u64, 0), readU64(bytes, text_symbol + 16));

    const strtab = parseSection(bytes, shoff, 7);
    try std.testing.expectEqual(@as(u64, 1), strtab.size);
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

    const bytes = try elf.emitElf64(std.testing.allocator, &text, &functions, &relocs, &.{}, &.{}, &.{});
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
    try std.testing.expectEqual(@as(u16, 12), readU16(bytes, 60));
    try std.testing.expectEqual(@as(u16, 8), readU16(bytes, 62));
    try std.testing.expect(shoff + 9 * 64 <= bytes.len);

    const text_section = parseSection(bytes, shoff, 1);
    try std.testing.expectEqualStrings(".text", sectionName(bytes, shoff, 8, 1));
    try std.testing.expectEqual(@as(u32, 1), text_section.section_type);
    try std.testing.expectEqual(@as(u64, 0x6), text_section.flags);
    try std.testing.expectEqual(@as(u64, 64), text_section.addralign);
    try std.testing.expectEqual(@as(u64, 0), text_section.offset % 16);
    try std.testing.expectEqual(@as(u64, text.len), text_section.size);
    const text_offset: usize = @intCast(text_section.offset);
    try std.testing.expectEqualSlices(u8, &text, bytes[text_offset..][0..text.len]);

    const rela_section = parseSection(bytes, shoff, 2);
    try std.testing.expectEqualStrings(".rela.text", sectionName(bytes, shoff, 8, 2));
    try std.testing.expectEqual(@as(u32, 4), rela_section.section_type);
    try std.testing.expectEqual(@as(u32, 6), rela_section.link);
    try std.testing.expectEqual(@as(u32, 1), rela_section.info);
    try std.testing.expectEqual(@as(u64, 8), rela_section.addralign);
    try std.testing.expectEqual(@as(u64, 24), rela_section.entsize);
    try std.testing.expectEqual(@as(u64, relocs.len * 24), rela_section.size);

    const symtab_section = parseSection(bytes, shoff, 6);
    try std.testing.expectEqualStrings(".symtab", sectionName(bytes, shoff, 8, 6));
    try std.testing.expectEqual(@as(u32, 2), symtab_section.section_type);
    try std.testing.expectEqual(@as(u32, 7), symtab_section.link);
    try std.testing.expectEqual(@as(u32, 2), symtab_section.info);
    try std.testing.expectEqual(@as(u64, 8), symtab_section.addralign);
    try std.testing.expectEqual(@as(u64, 24), symtab_section.entsize);
    try std.testing.expectEqual(@as(u64, 6 * 24), symtab_section.size);

    const strtab_section = parseSection(bytes, shoff, 7);
    const shstrtab_section = parseSection(bytes, shoff, 8);
    try std.testing.expectEqualStrings(".strtab", sectionName(bytes, shoff, 8, 7));
    try std.testing.expectEqualStrings(".shstrtab", sectionName(bytes, shoff, 8, 8));
    try std.testing.expectEqual(@as(u32, 3), strtab_section.section_type);
    try std.testing.expectEqual(@as(u32, 3), shstrtab_section.section_type);

    const symtab_offset: usize = @intCast(symtab_section.offset);
    const strtab_offset: usize = @intCast(strtab_section.offset);
    try std.testing.expectEqual(@as(u8, 0), bytes[strtab_offset]);
    for (0..24) |i| {
        try std.testing.expectEqual(@as(u8, 0), bytes[symtab_offset + i]);
    }

    const text_symbol = symtab_offset + 24;
    try std.testing.expectEqual(@as(u32, 0), readU32(bytes, text_symbol));
    try std.testing.expectEqual(@as(u8, 0x03), bytes[text_symbol + 4]);
    try std.testing.expectEqual(@as(u8, 0), bytes[text_symbol + 5]);
    try std.testing.expectEqual(@as(u16, 1), readU16(bytes, text_symbol + 6));
    try std.testing.expectEqual(@as(u64, 0), readU64(bytes, text_symbol + 8));
    try std.testing.expectEqual(@as(u64, 0), readU64(bytes, text_symbol + 16));

    const sym1 = symtab_offset + 48;
    try std.testing.expectEqualStrings("alpha", symbolName(bytes, strtab_offset, readU32(bytes, sym1)));
    try std.testing.expectEqual(@as(u8, 0x12), bytes[sym1 + 4]);
    try std.testing.expectEqual(@as(u16, 1), readU16(bytes, sym1 + 6));
    try std.testing.expectEqual(@as(u64, 0), readU64(bytes, sym1 + 8));
    try std.testing.expectEqual(@as(u64, 16), readU64(bytes, sym1 + 16));

    const sym2 = symtab_offset + 72;
    try std.testing.expectEqualStrings("beta", symbolName(bytes, strtab_offset, readU32(bytes, sym2)));
    try std.testing.expectEqual(@as(u8, 0x12), bytes[sym2 + 4]);
    try std.testing.expectEqual(@as(u16, 1), readU16(bytes, sym2 + 6));
    try std.testing.expectEqual(@as(u64, 16), readU64(bytes, sym2 + 8));
    try std.testing.expectEqual(@as(u64, 8), readU64(bytes, sym2 + 16));

    const sym3 = symtab_offset + 96;
    try std.testing.expectEqualStrings("puts", symbolName(bytes, strtab_offset, readU32(bytes, sym3)));
    try std.testing.expectEqual(@as(u8, 0x10), bytes[sym3 + 4]);
    try std.testing.expectEqual(@as(u16, 0), readU16(bytes, sym3 + 6));
    try std.testing.expectEqual(@as(u64, 0), readU64(bytes, sym3 + 8));
    try std.testing.expectEqual(@as(u64, 0), readU64(bytes, sym3 + 16));

    const sym4 = symtab_offset + 120;
    try std.testing.expectEqualStrings("gamma_missing", symbolName(bytes, strtab_offset, readU32(bytes, sym4)));
    try std.testing.expectEqual(@as(u8, 0x10), bytes[sym4 + 4]);
    try std.testing.expectEqual(@as(u16, 0), readU16(bytes, sym4 + 6));

    const rela_offset: usize = @intCast(rela_section.offset);
    const expected_syms = [_]u32{ 2, 4, 4, 5 };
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
    try std.testing.expectError(
        error.DuplicateSymbol,
        elf.emitElf64(std.testing.allocator, &.{}, &duplicates, &.{}, &.{}, &.{}, &.{}),
    );
}

test "ELF maps jump32 relocation to PLT32" {
    const text = [_]u8{ 0xE9, 0, 0, 0, 0 };
    const functions = [_]codegen.FunctionInfo{
        .{ .name = "caller", .offset = 0, .size = 5 },
    };
    const relocs = [_]codegen.Reloc{
        .{ .offset = 1, .symbol = "target", .kind = .jump32, .addend = -4 },
    };

    const bytes = try elf.emitElf64(std.testing.allocator, &text, &functions, &relocs, &.{}, &.{}, &.{});
    defer std.testing.allocator.free(bytes);

    const shoff: usize = @intCast(readU64(bytes, 40));
    const rela_section = parseSection(bytes, shoff, 2);
    const base: usize = @intCast(rela_section.offset);
    try std.testing.expectEqual(@as(u64, 1), readU64(bytes, base));
    const info = readU64(bytes, base + 8);
    try std.testing.expectEqual(@as(u64, 4), info & 0xffffffff);
    try std.testing.expectEqual(@as(u64, 3) << 32, info & 0xffffffff00000000);
    try std.testing.expectEqual(@as(i64, -4), readI64(bytes, base + 16));
}

test "ELF emits trap table entries and relative relocations" {
    const text = [_]u8{ 0x90, 0x0F, 0x0B, 0x90, 0x90, 0x0F, 0x0B };
    const functions = [_]codegen.FunctionInfo{
        .{ .name = "guarded", .offset = 0, .size = text.len },
    };
    const traps = [_]codegen.TrapInfo{
        .{ .offset = 1, .code = 42, .line = 7, .column = 9 },
        .{ .offset = 5, .code = 3 },
    };

    const bytes = try elf.emitElf64(
        std.testing.allocator,
        &text,
        &functions,
        &.{},
        &.{},
        &.{},
        &traps,
    );
    defer std.testing.allocator.free(bytes);

    const shoff: usize = @intCast(readU64(bytes, 40));
    try std.testing.expectEqual(@as(u16, 12), readU16(bytes, 60));
    try std.testing.expectEqual(@as(u16, 8), readU16(bytes, 62));

    const traps_section = parseSection(bytes, shoff, 4);
    try std.testing.expectEqualStrings(".ingot_traps", sectionName(bytes, shoff, 8, 4));
    try std.testing.expectEqual(@as(u32, 1), traps_section.section_type);
    try std.testing.expectEqual(@as(u64, 0x2), traps_section.flags);
    try std.testing.expectEqual(@as(u64, 0), traps_section.offset % 4);
    try std.testing.expectEqual(@as(u64, 40), traps_section.size);
    try std.testing.expectEqual(@as(u64, 4), traps_section.addralign);
    try std.testing.expectEqual(@as(u64, 20), traps_section.entsize);

    const rela_section = parseSection(bytes, shoff, 5);
    try std.testing.expectEqualStrings(".rela.ingot_traps", sectionName(bytes, shoff, 8, 5));
    try std.testing.expectEqual(@as(u32, 4), rela_section.section_type);
    try std.testing.expectEqual(@as(u64, 0x40), rela_section.flags);
    try std.testing.expectEqual(@as(u32, 6), rela_section.link);
    try std.testing.expectEqual(@as(u32, 4), rela_section.info);
    try std.testing.expectEqual(@as(u64, 48), rela_section.size);
    try std.testing.expectEqual(@as(u64, 8), rela_section.addralign);
    try std.testing.expectEqual(@as(u64, 24), rela_section.entsize);

    const traps_offset: usize = @intCast(traps_section.offset);
    const rela_offset: usize = @intCast(rela_section.offset);
    for (traps, 0..) |trap, i| {
        const entry = traps_offset + i * 20;
        try std.testing.expectEqual(@as(u32, 0), readU32(bytes, entry));
        try std.testing.expectEqual(trap.code, readU16(bytes, entry + 4));
        try std.testing.expectEqual(@as(u16, 0), readU16(bytes, entry + 6));
        try std.testing.expectEqual(trap.line, readU32(bytes, entry + 8));
        try std.testing.expectEqual(trap.column, readU32(bytes, entry + 12));
        try std.testing.expectEqual(@as(u32, 0), readU32(bytes, entry + 16));

        const rela_entry = rela_offset + i * 24;
        try std.testing.expectEqual(@as(u64, i * 20), readU64(bytes, rela_entry));
        try std.testing.expectEqual((@as(u64, 1) << 32) | 2, readU64(bytes, rela_entry + 8));
        try std.testing.expectEqual(@as(i64, trap.offset), readI64(bytes, rela_entry + 16));
    }
}

test "symbol linkage survives text, binary and the elf symbol table" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const source =
        \\local global @cell: i64 = 5
        \\local func @hidden() -> i64 {
        \\entry:
        \\  %v = const.i64 1
        \\  ret %v
        \\}
        \\weak func @replaceable() -> i64 {
        \\entry:
        \\  %v = const.i64 2
        \\  ret %v
        \\}
    ;
    const module = try ir_text.parseModule(std.testing.allocator, &ctx, source);
    const encoded = try binary.encodeModule(std.testing.allocator, module);
    defer std.testing.allocator.free(encoded);
    var other = try ir.Context.init(std.testing.allocator);
    defer other.deinit();
    const decoded = try binary.decodeModule(std.testing.allocator, &other, encoded);
    const printed = try ir_text.printModule(std.testing.allocator, decoded);
    defer std.testing.allocator.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "local func @hidden") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "weak func @replaceable") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "local global @cell") != null);

    var jit = jit_mod.Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(decoded, .{});
    try std.testing.expect(jit.lookup("hidden") == null);
    try std.testing.expect(jit.lookup("cell") == null);
    try std.testing.expect(jit.lookup("replaceable") != null);
}

test "the data section takes the alignment of its most aligned global" {
    const data: [72]u8 = @splat(1);
    const bytes = try elf.emitElf64(std.testing.allocator, &.{0xC3}, &.{}, &.{}, &data, &.{.{
        .name = "wide",
        .linkage = .exported,
        .is_extern = false,
        .offset = 8,
        .size = 64,
        .alignment = 64,
    }}, &.{});
    defer std.testing.allocator.free(bytes);

    const section = parseSection(bytes, @intCast(readU64(bytes, 40)), 3);
    try std.testing.expectEqual(@as(u64, 64), section.addralign);
}

test "globals are placed by whether they are written, relocated or zero" {
    var data: [32]u8 = @splat(0);
    data[0] = 1;
    data[8] = 2;
    const bytes = try elf.emitElf64(std.testing.allocator, &.{0xC3}, &.{}, &.{}, &data, &.{
        .{ .name = "written", .offset = 0, .size = 8, .alignment = 8 },
        .{ .name = "table", .is_const = true, .offset = 8, .size = 8, .alignment = 8 },
        .{ .name = "names", .is_const = true, .offset = 16, .size = 8, .alignment = 8, .relocs = &.{
            .{ .offset = 0, .symbol = "table", .addend = 0 },
        } },
        .{ .name = "zeros", .offset = 24, .size = 8, .alignment = 8 },
    }, &.{});
    defer std.testing.allocator.free(bytes);

    const shoff: usize = @intCast(readU64(bytes, 40));
    const count = readU16(bytes, 60);
    const names = readU16(bytes, 62);
    const expected = [_]struct { name: []const u8, section_type: u32, flags: u64 }{
        .{ .name = ".data", .section_type = 1, .flags = 3 },
        .{ .name = ".rodata", .section_type = 1, .flags = 2 },
        .{ .name = ".data.rel.ro", .section_type = 1, .flags = 3 },
        .{ .name = ".bss", .section_type = 8, .flags = 3 },
    };
    for (expected) |wanted| {
        const index = for (0..count) |index| {
            if (std.mem.eql(u8, sectionName(bytes, shoff, names, index), wanted.name)) break index;
        } else return error.MissingSection;
        const section = parseSection(bytes, shoff, index);
        try std.testing.expectEqual(wanted.section_type, section.section_type);
        try std.testing.expectEqual(wanted.flags, section.flags);
        try std.testing.expectEqual(@as(u64, 8), section.size);
    }
}

test "undefined weak globals keep weak ELF binding" {
    const text = [_]u8{ 0xE8, 0, 0, 0, 0 };
    const relocs = [_]object_types.Reloc{
        .{ .offset = 0, .symbol = "optional_data", .kind = .call32, .addend = -4 },
    };
    const bytes = try elf.emitElf64(
        std.testing.allocator,
        &text,
        &.{},
        &relocs,
        &.{},
        &.{.{
            .name = "optional_data",
            .linkage = .weak,
            .is_extern = true,
            .offset = 0,
            .size = 0,
            .alignment = 1,
        }},
        &.{},
    );
    defer std.testing.allocator.free(bytes);

    const shoff: usize = @intCast(readU64(bytes, 40));
    const symtab = parseSection(bytes, shoff, 6);
    const strtab = parseSection(bytes, shoff, symtab.link);
    const strtab_offset: usize = @intCast(strtab.offset);
    const count: usize = @intCast(symtab.size / symtab.entsize);
    var found: ?u32 = null;
    for (0..count) |index| {
        const symbol = @as(usize, @intCast(symtab.offset)) + index * 24;
        const name = symbolName(bytes, strtab_offset, readU32(bytes, symbol));
        if (!std.mem.eql(u8, name, "optional_data")) continue;
        try std.testing.expectEqual(@as(u8, 0x20), bytes[symbol + 4]);
        try std.testing.expectEqual(@as(u16, 0), readU16(bytes, symbol + 6));
        found = @as(u32, @intCast(index));
    }
    const symbol = found orelse return error.TestUnexpectedResult;
    const rela = parseSection(bytes, shoff, 2);
    const rela_offset: usize = @intCast(rela.offset);
    try std.testing.expectEqual(symbol, @as(u32, @intCast(readU64(bytes, rela_offset + 8) >> 32)));
}

test "constructor array globals emit dedicated ELF sections and relocations" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const module = try ir_text.parseModule(std.testing.allocator, &ctx,
        \\module @m {
        \\  local func @init() -> i64 {
        \\  entry:
        \\    %v = const.i64 0
        \\    ret %v
        \\  }
        \\  local global @init_slot: i64 = 0, section ".init_array", align 8, reloc(0, @init)
        \\  local global @fini_slot: i64 = 0, section ".fini_array", align 8, reloc(0, @init)
        \\}
    );
    try verifier.verifyModule(std.testing.allocator, module);
    const bytes = try ir_text.printModule(std.testing.allocator, module);
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "section \".init_array\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "section \".fini_array\"") != null);

    var round_ctx = try ir.Context.init(std.testing.allocator);
    defer round_ctx.deinit();
    const reparsed = try ir_text.parseModule(std.testing.allocator, &round_ctx, bytes);
    try std.testing.expectEqualStrings(".init_array", reparsed.global_map.get("init_slot").?.section.?);
    const encoded = try binary.encodeModule(std.testing.allocator, module);
    defer std.testing.allocator.free(encoded);
    var binary_ctx = try ir.Context.init(std.testing.allocator);
    defer binary_ctx.deinit();
    const decoded = try binary.decodeModule(std.testing.allocator, &binary_ctx, encoded);
    try std.testing.expectEqualStrings(".fini_array", decoded.global_map.get("fini_slot").?.section.?);

    const object = try @import("../../../src/emit/mod.zig").emitObjectBytes(std.testing.allocator, module, .{});
    defer std.testing.allocator.free(object);
    const shoff: usize = @intCast(readU64(object, 40));
    const section_count: usize = readU16(object, 60);
    var init_index: ?usize = null;
    var fini_index: ?usize = null;
    var rela_init_index: ?usize = null;
    var rela_fini_index: ?usize = null;
    for (1..section_count) |index| {
        const name = sectionName(object, shoff, 8, index);
        if (std.mem.eql(u8, name, ".init_array")) init_index = index;
        if (std.mem.eql(u8, name, ".fini_array")) fini_index = index;
        if (std.mem.eql(u8, name, ".rela.init_array")) rela_init_index = index;
        if (std.mem.eql(u8, name, ".rela.fini_array")) rela_fini_index = index;
    }
    const init = parseSection(object, shoff, init_index orelse return error.TestUnexpectedResult);
    const fini = parseSection(object, shoff, fini_index orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(@as(u32, 14), init.section_type);
    try std.testing.expectEqual(@as(u32, 15), fini.section_type);
    try std.testing.expectEqual(@as(u64, 3), init.flags);
    try std.testing.expectEqual(@as(u64, 8), init.size);
    const rela_init = parseSection(object, shoff, rela_init_index orelse return error.TestUnexpectedResult);
    const rela_fini = parseSection(object, shoff, rela_fini_index orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(@as(u32, 4), rela_init.section_type);
    try std.testing.expectEqual(@as(u32, @intCast(init_index.?)), rela_init.info);
    try std.testing.expectEqual(@as(u64, 24), rela_init.size);
    try std.testing.expectEqual(@as(u32, @intCast(fini_index.?)), rela_fini.info);
}

test "named data sections keep their type, permissions and relocations" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const module = try ir_text.parseModule(std.testing.allocator, &ctx,
        \\module @named {
        \\  global @table: i64 = 5, section "my_table", align 16
        \\  global @second: i64 = 6, section "my_table", align 8
        \\  const global @frozen: i64 = 7, section "frozen", align 8
        \\  const global @pointer: i64 = 0, section "pointers", align 8, reloc(0, @table)
        \\  local global @early: i64 = 0, section ".init_array.00101", align 8, reloc(0, @table)
        \\}
    );
    const object = try @import("../../../src/emit/mod.zig").emitObjectBytes(std.testing.allocator, module, .{});
    defer std.testing.allocator.free(object);

    const shoff: usize = @intCast(readU64(object, 40));
    const expected = [_]struct { []const u8, u32, u64, u64 }{
        .{ "my_table", 1, 3, 16 },
        .{ "frozen", 1, 2, 8 },
        .{ "pointers", 1, 3, 8 },
        .{ ".init_array.00101", 14, 3, 8 },
    };
    for (expected) |entry| {
        var found = false;
        for (1..readU16(object, 60)) |index| {
            if (!std.mem.eql(u8, sectionName(object, shoff, 8, index), entry[0])) continue;
            const section = parseSection(object, shoff, index);
            try std.testing.expectEqual(entry[1], section.section_type);
            try std.testing.expectEqual(entry[2], section.flags);
            try std.testing.expectEqual(entry[3], section.size);
            found = true;
        }
        try std.testing.expect(found);
    }
}

test "a global cannot take a section the object writer owns" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    try std.testing.expectError(
        error.InvalidSection,
        ir_text.parseModule(std.testing.allocator, &ctx, "global @x: i64 = 0, section \".symtab\"\n"),
    );
}

test "symbol aliases share the section and value of their definition" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const module = try ir_text.parseModule(std.testing.allocator, &ctx,
        \\module @aliased {
        \\  local func @real() -> i64 {
        \\  entry:
        \\    %v = const.i64 7
        \\    ret %v
        \\  }
        \\  local global @storage: i64 = 3, align 8
        \\  symbol_alias @again = @other
        \\  symbol_alias @other = @real
        \\  weak hidden symbol_alias @value = @storage
        \\}
    );
    const text = try ir_text.printModule(std.testing.allocator, module);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "weak hidden symbol_alias @value = @storage") != null);

    const encoded = try binary.encodeModule(std.testing.allocator, module);
    defer std.testing.allocator.free(encoded);
    var binary_ctx = try ir.Context.init(std.testing.allocator);
    defer binary_ctx.deinit();
    const decoded = try binary.decodeModule(std.testing.allocator, &binary_ctx, encoded);
    try std.testing.expectEqualStrings("real", decoded.symbol_aliases.get("other").?.target);

    const object = try @import("../../../src/emit/mod.zig").emitObjectBytes(std.testing.allocator, decoded, .{});
    defer std.testing.allocator.free(object);
    const shoff: usize = @intCast(readU64(object, 40));
    var symtab: ?ParsedSection = null;
    for (1..readU16(object, 60)) |index| {
        if (std.mem.eql(u8, sectionName(object, shoff, 8, index), ".symtab")) {
            symtab = parseSection(object, shoff, index);
        }
    }
    const table = symtab orelse return error.TestUnexpectedResult;
    const strings = parseSection(object, shoff, table.link);
    const names = object[@intCast(strings.offset)..][0..@intCast(strings.size)];

    var real: ?[]const u8 = null;
    var again: ?[]const u8 = null;
    var storage: ?[]const u8 = null;
    var value: ?[]const u8 = null;
    var offset: usize = @intCast(table.offset);
    while (offset < table.offset + table.size) : (offset += 24) {
        const entry = object[offset..][0..24];
        const name = std.mem.sliceTo(names[std.mem.readInt(u32, entry[0..4], .little)..], 0);
        if (std.mem.eql(u8, name, "real")) real = entry;
        if (std.mem.eql(u8, name, "again")) again = entry;
        if (std.mem.eql(u8, name, "storage")) storage = entry;
        if (std.mem.eql(u8, name, "value")) value = entry;
    }
    try std.testing.expectEqualSlices(u8, real.?[6..], again.?[6..]);
    try std.testing.expectEqualSlices(u8, storage.?[6..], value.?[6..]);
    try std.testing.expectEqual(@as(u8, 0x12), again.?[4]);
    try std.testing.expectEqual(@as(u8, 0x21), value.?[4]);
    try std.testing.expectEqual(@as(u8, 2), value.?[5]);
}

test "an alias needs a definition and a name of its own" {
    const cases = [_]struct { []const u8, anyerror }{
        .{ "symbol_alias @a = @missing\n", error.InvalidSymbolAlias },
        .{ "extern @e: i64\nsymbol_alias @a = @e\n", error.InvalidSymbolAlias },
        .{ "symbol_alias @a = @b\nsymbol_alias @b = @a\n", error.InvalidSymbolAlias },
        .{ "global @g: i64 = 0\nglobal @a: i64 = 0\nsymbol_alias @a = @g\n", error.DuplicateSymbol },
    };
    for (cases) |entry| {
        var ctx = try ir.Context.init(std.testing.allocator);
        defer ctx.deinit();
        try std.testing.expectError(entry[1], ir_text.parseModule(std.testing.allocator, &ctx, entry[0]));
    }
}

test "extern weak globals pass IR verification" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const module = try ir_text.parseModule(std.testing.allocator, &ctx, "weak extern @optional_data: i64\n");
    try verifier.verifyModule(std.testing.allocator, module);
}

test "an extern declaration cannot be local" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    try std.testing.expectError(
        error.InvalidLinkage,
        ir_text.parseModule(std.testing.allocator, &ctx, "local extern @x: i64\n"),
    );
}

test "trap entries record where each trap came from" {
    const alloc = std.testing.allocator;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try ir_text.parseModule(alloc, &ctx,
        \\module @m {
        \\  file @0 "a.c"
        \\  file @1 "b.c"
        \\  func @f(%p: ptr) -> void {
        \\  entry:
        \\    check.null %p, trap 2, loc 1:10:3
        \\    trap 42, loc 0:40:9
        \\  }
        \\}
    );

    const compiled = try codegen.compileModule(alloc, module, .{});
    defer {
        alloc.free(compiled.text);
        alloc.free(compiled.functions);
        alloc.free(compiled.relocs);
        alloc.free(compiled.data);
        alloc.free(compiled.globals);
        alloc.free(compiled.traps);
        alloc.free(compiled.stackmaps);
    }
    try std.testing.expectEqual(@as(usize, 2), compiled.traps.len);
    for (compiled.traps) |trap| {
        const null_check = trap.code == 2;
        try std.testing.expectEqual(@as(u32, if (null_check) 1 else 0), trap.file);
        try std.testing.expectEqual(@as(u32, if (null_check) 10 else 40), trap.line);
        try std.testing.expectEqual(@as(u32, if (null_check) 3 else 9), trap.column);
    }
}

test "position independent code reaches preemptible symbols through the GOT" {
    const alloc = std.testing.allocator;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try ir_text.parseModule(alloc, &ctx,
        \\module @m {
        \\  global @shared: i64 = 1
        \\  local global @own: i64 = 2
        \\  thread_local global @slot: i64 = 3
        \\  func @sum() -> i64 {
        \\  entry:
        \\    %a = global.addr @shared
        \\    %x = load.i64 %a
        \\    %b = global.addr @own
        \\    %y = load.i64 %b
        \\    %c = global.addr @slot
        \\    %z = load.i64 %c
        \\    %xy = add.i64 %x, %y
        \\    %s = add.i64 %xy, %z
        \\    ret %s
        \\  }
        \\}
    );

    const compiled = try codegen.compileModule(alloc, module, .{ .pic = true });
    defer {
        alloc.free(compiled.text);
        alloc.free(compiled.functions);
        alloc.free(compiled.relocs);
        alloc.free(compiled.data);
        alloc.free(compiled.globals);
        alloc.free(compiled.traps);
        alloc.free(compiled.stackmaps);
    }

    for (compiled.relocs) |reloc| {
        if (std.mem.eql(u8, reloc.symbol, "shared")) {
            try std.testing.expectEqual(.x86_gotpcrel, reloc.kind);
        } else if (std.mem.eql(u8, reloc.symbol, "own")) {
            try std.testing.expectEqual(.pc32, reloc.kind);
        } else {
            try std.testing.expect(reloc.kind == .x86_tlsdesc or reloc.kind == .x86_tlsdesc_call);
        }
    }
    try std.testing.expectEqual(@as(usize, 4), compiled.relocs.len);
}
