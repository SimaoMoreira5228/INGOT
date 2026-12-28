const std = @import("std");
const object_types = @import("../types.zig");
const eh_frame = @import("../dwarf/eh_frame.zig");
const debug_line_builder = @import("../dwarf/debug_line.zig");
const debug_info_builder = @import("../dwarf/sections.zig");
const elf_sections = @import("sections.zig");
const gnu_property = @import("gnu_property.zig");
const elf_stackmaps = @import("stackmaps.zig");
const elf_data_relocs = @import("data_relocs.zig");
const elf_data_sections = @import("data_sections.zig");
const code_sections = @import("code_sections.zig");
const elf_relocations = @import("relocations.zig");
const target = @import("target.zig");
const symbols_mod = @import("symbols.zig");
const ElfSym = symbols_mod.ElfSym;
const appendDefinedSymbols = symbols_mod.appendDefinedSymbols;
const appendName = symbols_mod.appendName;
const appendSectionSymbol = symbols_mod.appendSectionSymbol;

const Arch = object_types.Arch;
const FunctionInfo = object_types.FunctionInfo;
const Reloc = object_types.Reloc;
const GlobalInfo = object_types.GlobalInfo;
const SymbolAlias = @import("../../ir/mod.zig").symbol_alias.SymbolAlias;
const TrapInfo = object_types.TrapInfo;
const DebugLine = object_types.DebugLine;

pub const Error = error{
    DuplicateSymbol,
    InvalidCodeSection,
    InvalidStackMap,
    InvalidSymbolAlias,
    OutputTooLarge,
    RelocationArchMismatch,
} || std.mem.Allocator.Error;

const elf_header_size: usize = 64;
const section_header_size: usize = elf_sections.section_header_size;
const symbol_size: usize = 24;
const rela_size: usize = elf_relocations.entry_size;
const trap_entry_size: usize = 20;
const shn_loreserve: u16 = 0xff00;

const section_index = elf_sections.section_index;

fn addSize(a: usize, b: usize) Error!usize {
    return std.math.add(usize, a, b) catch return error.OutputTooLarge;
}

fn mulSize(a: usize, b: usize) Error!usize {
    return std.math.mul(usize, a, b) catch return error.OutputTooLarge;
}

fn alignUp(value: usize, alignment: usize) Error!usize {
    const rounded = try addSize(value, alignment - 1);
    return rounded & ~(alignment - 1);
}

fn putU8(buf: []u8, offset: usize, value: u8) void {
    buf[offset] = value;
}

fn putU16(buf: []u8, offset: usize, value: u16) void {
    var bytes: [2]u8 = undefined;
    std.mem.writeInt(u16, &bytes, value, .little);
    @memcpy(buf[offset..][0..2], &bytes);
}

fn putU32(buf: []u8, offset: usize, value: u32) void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    @memcpy(buf[offset..][0..4], &bytes);
}

fn putU64(buf: []u8, offset: usize, value: u64) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .little);
    @memcpy(buf[offset..][0..8], &bytes);
}

pub fn emitElf64(
    gpa: std.mem.Allocator,
    text: []const u8,
    functions: []const FunctionInfo,
    relocs: []const Reloc,
    data: []const u8,
    globals: []const GlobalInfo,
    traps: []const TrapInfo,
) Error![]u8 {
    return emitElf64ForArchDebug(gpa, .x86_64, text, functions, relocs, data, globals, traps, &.{}, &.{}, .{});
}

pub fn emitElf64ForArch(
    gpa: std.mem.Allocator,
    arch: Arch,
    text: []const u8,
    functions: []const FunctionInfo,
    relocs: []const Reloc,
    data: []const u8,
    globals: []const GlobalInfo,
    traps: []const TrapInfo,
) Error![]u8 {
    return emitElf64ForArchDebug(gpa, arch, text, functions, relocs, data, globals, traps, &.{}, &.{}, .{});
}

pub fn emitElf64ForArchDebug(
    gpa: std.mem.Allocator,
    arch: Arch,
    text: []const u8,
    functions: []const FunctionInfo,
    relocs: []const Reloc,
    data: []const u8,
    globals: []const GlobalInfo,
    traps: []const TrapInfo,
    debug_lines: []const DebugLine,
    source_files: []const []const u8,
    debug: object_types.DebugInfo,
) Error![]u8 {
    return emitElf64ForArchDebugStackmaps(
        gpa,
        arch,
        text,
        functions,
        relocs,
        data,
        globals,
        &.{},
        traps,
        debug_lines,
        source_files,
        debug,
        &.{},
        null,
        &.{},
    );
}

pub fn emitElf64ForArchDebugStackmaps(
    gpa: std.mem.Allocator,
    arch: Arch,
    compiled_text: []const u8,
    compiled_functions: []const FunctionInfo,
    compiled_relocs: []const Reloc,
    data: []const u8,
    globals: []const GlobalInfo,
    aliases: []const SymbolAlias,
    compiled_traps: []const TrapInfo,
    compiled_lines: []const DebugLine,
    source_files: []const []const u8,
    compiled_debug: object_types.DebugInfo,
    stackmaps: []const u8,
    property_note: ?gnu_property.Note,
    function_sections: []const ?[]const u8,
) Error![]u8 {
    for (compiled_relocs) |reloc| {
        _ = try target.relocType(arch, reloc.kind);
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var code = try code_sections.arrange(arena, .{
        .text = compiled_text,
        .functions = compiled_functions,
        .relocs = compiled_relocs,
        .traps = compiled_traps,
        .debug_lines = compiled_lines,
        .debug = compiled_debug,
    }, function_sections, if (arch == .x86_64) 0xcc else 0);
    const text = code.text[0..code.sections[0].size];
    const functions = code.functions;
    const relocs = code.relocs;
    const traps = code.traps;

    var eh_frame_data: std.ArrayList(u8) = .empty;
    const eh_relocs = try eh_frame.build(arena, arch, functions, &eh_frame_data);
    var debug_line_data: std.ArrayList(u8) = .empty;
    const spans = try arena.alloc(debug_line_builder.Span, code.sections.len);
    for (spans, code.sections) |*span, section| {
        span.* = .{ .start = section.start, .end = section.start + section.size };
    }
    const line_addresses = try debug_line_builder.build(
        arena,
        source_files,
        code.debug_lines,
        spans,
        &debug_line_data,
    );
    const has_debug_line = line_addresses != null;

    var debug_info_data: std.ArrayList(u8) = .empty;
    var debug_abbrev_data: std.ArrayList(u8) = .empty;
    var debug_str_data: std.ArrayList(u8) = .empty;
    const debug_relocs = try debug_info_builder.build(
        arena,
        &code.debug,
        source_files,
        if (code.split()) null else @intCast(text.len),
        has_debug_line,
        &debug_info_data,
        &debug_abbrev_data,
        &debug_str_data,
    );
    const has_debug_info = debug_relocs != null;

    var next_section: u16 = section_index.gnu_stack + 1;
    var stackmaps_section: u16 = 0;
    const has_stackmaps = stackmaps.len > 0;
    if (has_stackmaps) {
        stackmaps_section = next_section;
        next_section += 2;
    }
    var split = try elf_data_sections.split(arena, data, globals);
    var tdata_section: u16 = 0;
    if (split.thread_data.len > 0) {
        tdata_section = next_section;
        next_section += 1;
    }
    const data_relocs = split.data_relocs;
    for (split.named) |*section| {
        if (next_section >= shn_loreserve - 16) return error.OutputTooLarge;
        section.index = next_section;
        next_section += 1;
        if (section.relocs.items.len > 0) {
            section.rela_index = next_section;
            next_section += 1;
        }
    }
    var rela_data_section: u16 = 0;
    if (data_relocs.len > 0) {
        rela_data_section = next_section;
        next_section += 1;
    }
    var property_section: u16 = 0;
    if (property_note != null) {
        property_section = next_section;
        next_section += 1;
    }
    var debug_line_section: u16 = 0;
    var rela_debug_line_section: u16 = 0;
    if (has_debug_line) {
        debug_line_section = next_section;
        next_section += 2;
        rela_debug_line_section = debug_line_section + 1;
    }
    var debug_info_section: u16 = 0;
    var debug_abbrev_section: u16 = 0;
    var debug_str_section: u16 = 0;
    var rela_debug_info_section: u16 = 0;
    if (has_debug_info) {
        debug_info_section = next_section;
        next_section += 4;
        debug_abbrev_section = debug_info_section + 1;
        debug_str_section = debug_info_section + 2;
        rela_debug_info_section = debug_info_section + 3;
    }
    for (code.sections[1..]) |*section| {
        if (next_section >= shn_loreserve - 16) return error.OutputTooLarge;
        if (split.sectionOf(section.name) != null) return error.InvalidCodeSection;
        section.index = next_section;
        next_section += 1;
        if (section.reloc_count > 0) {
            section.rela_index = next_section;
            next_section += 1;
        }
    }
    const section_count: usize = next_section;

    var symbols: std.ArrayList(ElfSym) = .empty;
    try symbols.append(arena, .{
        .name = "",
        .info = 0,
        .shndx = 0,
        .value = 0,
        .size = 0,
    });
    for (code.sections) |*section| {
        section.symbol = try appendSectionSymbol(&symbols, arena, section.index);
    }

    const reloc_symbol_indices = try arena.alloc(u32, relocs.len);
    for (relocs, 0..) |reloc, i| {
        if (reloc.anchor) |anchor| {
            if (symbols.items.len >= std.math.maxInt(u32)) return error.OutputTooLarge;
            const index: u32 = @intCast(symbols.items.len);
            const location = code.locate(anchor);
            try symbols.append(arena, .{
                .name = "",
                .info = 0x00,
                .shndx = location.section.index,
                .value = location.offset,
                .size = 0,
            });
            reloc_symbol_indices[i] = index;
        }
    }
    var debug_abbrev_symbol: u32 = 0;
    var debug_str_symbol: u32 = 0;
    var debug_line_symbol: u32 = 0;
    if (has_debug_info) {
        debug_abbrev_symbol = try appendSectionSymbol(&symbols, arena, debug_abbrev_section);
        debug_str_symbol = try appendSectionSymbol(&symbols, arena, debug_str_section);
        if (has_debug_line) {
            debug_line_symbol = try appendSectionSymbol(&symbols, arena, debug_line_section);
        }
    }
    var defined = std.StringHashMap(u32).init(arena);
    try appendDefinedSymbols(&symbols, &defined, arena, &code, &split, tdata_section, .locals);
    const targets = try symbols_mod.aliasTargets(arena, &code, &split, tdata_section, aliases);
    try symbols_mod.appendAliases(&symbols, &defined, arena, aliases, targets, .locals);
    const first_global_symbol: u32 = @intCast(symbols.items.len);
    try appendDefinedSymbols(&symbols, &defined, arena, &code, &split, tdata_section, .non_locals);
    try symbols_mod.appendAliases(&symbols, &defined, arena, aliases, targets, .non_locals);

    var undefined_symbols = std.StringHashMap(u32).init(arena);
    for (split.globals) |global| {
        if (!global.is_extern or global.linkage != .weak) continue;
        if (defined.contains(global.name) or undefined_symbols.contains(global.name)) continue;
        if (symbols.items.len >= std.math.maxInt(u32)) return error.OutputTooLarge;
        const index: u32 = @intCast(symbols.items.len);
        try symbols.append(arena, .{
            .name = global.name,
            .info = symbols_mod.symbolInfo(.weak, if (global.thread_local) 6 else 0),
            .shndx = 0,
            .value = 0,
            .size = 0,
        });
        try undefined_symbols.put(global.name, index);
    }
    for (relocs, 0..) |reloc, i| {
        if (reloc.anchor != null) continue;
        if (defined.get(reloc.symbol)) |index| {
            reloc_symbol_indices[i] = index;
            continue;
        }
        if (undefined_symbols.get(reloc.symbol)) |index| {
            reloc_symbol_indices[i] = index;
            continue;
        }
        if (symbols.items.len >= std.math.maxInt(u32)) return error.OutputTooLarge;
        const index: u32 = @intCast(symbols.items.len);
        try symbols.append(arena, .{
            .name = reloc.symbol,
            .info = if (reloc.kind.isThreadLocal()) 0x16 else 0x10,
            .shndx = 0,
            .value = 0,
            .size = 0,
        });
        try undefined_symbols.put(reloc.symbol, index);
        reloc_symbol_indices[i] = index;
    }

    const reloc_lists = try arena.alloc([]elf_data_relocs.DataReloc, split.named.len + 1);
    reloc_lists[0] = data_relocs;
    for (split.named, reloc_lists[1..]) |section, *list| {
        list.* = section.relocs.items;
    }
    for (reloc_lists) |reloc_list| {
        for (reloc_list) |*reloc| {
            if (defined.get(reloc.symbol) orelse undefined_symbols.get(reloc.symbol)) |index| {
                reloc.symbol_index = index;
                continue;
            }
            if (symbols.items.len >= std.math.maxInt(u32)) return error.OutputTooLarge;
            reloc.symbol_index = @intCast(symbols.items.len);
            try symbols.append(arena, .{
                .name = reloc.symbol,
                .info = 0x10,
                .shndx = 0,
                .value = 0,
                .size = 0,
            });
            try undefined_symbols.put(reloc.symbol, reloc.symbol_index);
        }
    }

    var strtab: std.ArrayList(u8) = .empty;
    try strtab.append(arena, 0);
    for (symbols.items[1..]) |*symbol| {
        if (symbol.name.len == 0) continue;
        if (strtab.items.len > std.math.maxInt(u32)) return error.OutputTooLarge;
        symbol.name_off = @intCast(strtab.items.len);
        try strtab.appendSlice(arena, symbol.name);
        try strtab.append(arena, 0);
    }

    var shstrtab: std.ArrayList(u8) = .empty;
    try shstrtab.append(arena, 0);
    const text_name_off = try appendName(&shstrtab, arena, ".text");
    const rela_text_name_off = try appendName(&shstrtab, arena, ".rela.text");
    const data_name_off = try appendName(&shstrtab, arena, ".data");
    const traps_name_off = try appendName(&shstrtab, arena, ".ingot_traps");
    const rela_traps_name_off = try appendName(&shstrtab, arena, ".rela.ingot_traps");
    const symtab_name_off = try appendName(&shstrtab, arena, ".symtab");
    const strtab_name_off = try appendName(&shstrtab, arena, ".strtab");
    const shstrtab_name_off = try appendName(&shstrtab, arena, ".shstrtab");
    const eh_frame_name_off = try appendName(&shstrtab, arena, ".eh_frame");
    const rela_eh_frame_name_off = try appendName(&shstrtab, arena, ".rela.eh_frame");
    const gnu_stack_name_off = try appendName(&shstrtab, arena, ".note.GNU-stack");
    const stackmaps_name_off = if (has_stackmaps)
        try appendName(&shstrtab, arena, elf_stackmaps.section_name)
    else
        0;
    const rela_stackmaps_name_off = if (has_stackmaps)
        try appendName(&shstrtab, arena, elf_stackmaps.rela_section_name)
    else
        0;
    const rela_data_name_off = if (data_relocs.len > 0)
        try appendName(&shstrtab, arena, elf_data_relocs.section_name)
    else
        0;
    const tdata_name_off = if (split.thread_data.len > 0)
        try appendName(&shstrtab, arena, ".tdata")
    else
        0;
    for (split.named) |*section| {
        section.name_off = try appendName(&shstrtab, arena, section.name);
        if (section.relocs.items.len > 0) {
            const rela_name = try std.mem.concat(arena, u8, &.{ ".rela", section.name });
            section.rela_name_off = try appendName(&shstrtab, arena, rela_name);
        }
    }
    for (code.sections[1..]) |*section| {
        section.name_off = try appendName(&shstrtab, arena, section.name);
        if (section.reloc_count > 0) {
            const rela_name = try std.mem.concat(arena, u8, &.{ ".rela", section.name });
            section.rela_name_off = try appendName(&shstrtab, arena, rela_name);
        }
    }
    const property_name_off = if (property_note != null)
        try appendName(&shstrtab, arena, gnu_property.section_name)
    else
        0;
    const debug_line_name_off = if (has_debug_line)
        try appendName(&shstrtab, arena, ".debug_line")
    else
        0;
    const rela_debug_line_name_off = if (has_debug_line)
        try appendName(&shstrtab, arena, ".rela.debug_line")
    else
        0;
    const debug_info_name_off = if (has_debug_info)
        try appendName(&shstrtab, arena, ".debug_info")
    else
        0;
    const debug_abbrev_name_off = if (has_debug_info)
        try appendName(&shstrtab, arena, ".debug_abbrev")
    else
        0;
    const debug_str_name_off = if (has_debug_info)
        try appendName(&shstrtab, arena, ".debug_str")
    else
        0;
    const rela_debug_info_name_off = if (has_debug_info)
        try appendName(&shstrtab, arena, ".rela.debug_info")
    else
        0;

    const text_offset = try alignUp(elf_header_size, 16);
    const rela_text_offset = try alignUp(try addSize(text_offset, text.len), 8);
    const rela_text_bytes = try mulSize(code.sections[0].reloc_count, rela_size);
    const data_offset = try alignUp(try addSize(rela_text_offset, rela_text_bytes), split.data_alignment);
    var after_data = try addSize(data_offset, split.data.len);
    for (split.named) |*section| {
        section.offset = try alignUp(after_data, section.alignment);
        if (section.section_type != elf_data_sections.sht_nobits) {
            after_data = try addSize(section.offset, section.bytes.items.len);
        }
    }
    const traps_offset = try alignUp(after_data, 8);
    const traps_bytes = try mulSize(traps.len, trap_entry_size);
    const rela_traps_offset = try alignUp(try addSize(traps_offset, traps_bytes), 8);
    const rela_traps_bytes = try mulSize(traps.len, rela_size);
    const eh_frame_offset = try alignUp(try addSize(rela_traps_offset, rela_traps_bytes), 8);
    const eh_frame_bytes = eh_frame_data.items.len;
    const rela_eh_frame_offset = try alignUp(try addSize(eh_frame_offset, eh_frame_bytes), 8);
    const rela_eh_frame_bytes = try mulSize(eh_relocs.len, rela_size);
    var after_debug = try addSize(rela_eh_frame_offset, rela_eh_frame_bytes);
    const stackmap_section = try elf_stackmaps.relocate(arena, stackmaps, &code, target.ehFrameRelocType(arch));
    var stackmaps_offset: usize = 0;
    var stackmaps_bytes: usize = 0;
    if (has_stackmaps) {
        stackmaps_offset = try alignUp(after_debug, 8);
        stackmaps_bytes = stackmap_section.data.len;
        after_debug = try addSize(stackmaps_offset, stackmaps_bytes);
    }
    var rela_stackmaps_offset: usize = 0;
    if (has_stackmaps) {
        rela_stackmaps_offset = try alignUp(after_debug, 8);
        after_debug = try addSize(rela_stackmaps_offset, stackmap_section.rela.len);
    }
    var rela_data_offset: usize = 0;
    const rela_data_bytes = try mulSize(data_relocs.len, rela_size);
    if (data_relocs.len > 0) {
        rela_data_offset = try alignUp(after_debug, 8);
        after_debug = try addSize(rela_data_offset, rela_data_bytes);
    }
    for (split.named) |*section| {
        if (section.relocs.items.len == 0) continue;
        section.rela_offset = try alignUp(after_debug, 8);
        const rela_bytes = try mulSize(section.relocs.items.len, rela_size);
        after_debug = try addSize(section.rela_offset, rela_bytes);
    }
    var tdata_offset: usize = 0;
    if (split.thread_data.len > 0) {
        tdata_offset = try alignUp(after_debug, split.thread_alignment);
        after_debug = try addSize(tdata_offset, split.thread_data.len);
    }
    for (code.sections[1..]) |*section| {
        section.offset = try alignUp(after_debug, code_sections.alignment);
        after_debug = try addSize(section.offset, section.size);
        if (section.reloc_count == 0) continue;
        section.rela_offset = try alignUp(after_debug, 8);
        after_debug = try addSize(section.rela_offset, try mulSize(section.reloc_count, rela_size));
    }
    var property_offset: usize = 0;
    var property_bytes: usize = 0;
    if (property_note != null) {
        property_offset = try alignUp(after_debug, 8);
        property_bytes = gnu_property.note_size;
        after_debug = try addSize(property_offset, property_bytes);
    }
    var debug_line_offset: usize = 0;
    var debug_line_bytes: usize = 0;
    var rela_debug_line_offset: usize = 0;
    var rela_debug_line_bytes: usize = 0;
    if (has_debug_line) {
        debug_line_offset = after_debug;
        debug_line_bytes = debug_line_data.items.len;
        rela_debug_line_offset = try alignUp(try addSize(debug_line_offset, debug_line_bytes), 8);
        rela_debug_line_bytes = try mulSize(line_addresses.?.len, rela_size);
        after_debug = try addSize(rela_debug_line_offset, rela_debug_line_bytes);
    }
    var debug_info_offset: usize = 0;
    var debug_info_bytes: usize = 0;
    var debug_abbrev_offset: usize = 0;
    var debug_abbrev_bytes: usize = 0;
    var debug_str_offset: usize = 0;
    var debug_str_bytes: usize = 0;
    var rela_debug_info_offset: usize = 0;
    var rela_debug_info_bytes: usize = 0;
    if (has_debug_info) {
        debug_info_offset = after_debug;
        debug_info_bytes = debug_info_data.items.len;
        debug_abbrev_offset = try addSize(debug_info_offset, debug_info_bytes);
        debug_abbrev_bytes = debug_abbrev_data.items.len;
        debug_str_offset = try addSize(debug_abbrev_offset, debug_abbrev_bytes);
        debug_str_bytes = debug_str_data.items.len;
        rela_debug_info_offset = try alignUp(try addSize(debug_str_offset, debug_str_bytes), 8);
        rela_debug_info_bytes = try mulSize(debug_relocs.?.len, rela_size);
        after_debug = try addSize(rela_debug_info_offset, rela_debug_info_bytes);
    }
    const symtab_offset = try alignUp(after_debug, 8);
    const symtab_bytes = try mulSize(symbols.items.len, symbol_size);
    const strtab_offset = try addSize(symtab_offset, symtab_bytes);
    const shstrtab_offset = try addSize(strtab_offset, strtab.items.len);
    const section_headers_offset = try alignUp(try addSize(shstrtab_offset, shstrtab.items.len), 8);
    const section_headers_bytes = try mulSize(section_count, section_header_size);
    const total_size = try addSize(section_headers_offset, section_headers_bytes);

    const out = try gpa.alloc(u8, total_size);
    @memset(out, 0);

    out[0] = 0x7F;
    out[1] = 'E';
    out[2] = 'L';
    out[3] = 'F';
    out[4] = 2;
    out[5] = 1;
    out[6] = 1;

    putU16(out, 16, 1);
    putU16(out, 18, target.machineFor(arch));
    putU32(out, 20, 1);
    putU64(out, 24, 0);
    putU64(out, 32, 0);
    putU64(out, 40, @intCast(section_headers_offset));
    putU32(out, 48, target.flagsFor(arch));
    putU16(out, 52, @intCast(elf_header_size));
    putU16(out, 54, 0);
    putU16(out, 56, 0);
    putU16(out, 58, @intCast(section_header_size));
    putU16(out, 60, @intCast(section_count));
    putU16(out, 62, section_index.shstrtab);

    if (text.len > 0) {
        @memcpy(out[text_offset..][0..text.len], text);
    }
    if (split.data.len > 0) {
        @memcpy(out[data_offset..][0..split.data.len], split.data);
    }
    if (split.thread_data.len > 0) {
        @memcpy(out[tdata_offset..][0..split.thread_data.len], split.thread_data);
    }
    for (split.named) |section| {
        if (section.section_type != elf_data_sections.sht_nobits) {
            @memcpy(out[section.offset..][0..section.bytes.items.len], section.bytes.items);
        }
        if (section.relocs.items.len == 0) continue;
        const rela_bytes = section.relocs.items.len * rela_size;
        elf_data_relocs.write(out[section.rela_offset..][0..rela_bytes], section.relocs.items, arch);
    }
    if (eh_frame_bytes > 0) {
        @memcpy(out[eh_frame_offset..][0..eh_frame_bytes], eh_frame_data.items);
    }
    if (rela_data_bytes > 0) {
        elf_data_relocs.write(out[rela_data_offset..][0..rela_data_bytes], data_relocs, arch);
    }
    if (stackmaps_bytes > 0) {
        @memcpy(out[stackmaps_offset..][0..stackmaps_bytes], stackmap_section.data);
        @memcpy(out[rela_stackmaps_offset..][0..stackmap_section.rela.len], stackmap_section.rela);
    }
    if (property_note) |note| {
        @memcpy(out[property_offset..][0..note.len], &note);
    }
    if (debug_line_bytes > 0) {
        @memcpy(out[debug_line_offset..][0..debug_line_bytes], debug_line_data.items);
    }
    if (debug_info_bytes > 0) {
        @memcpy(out[debug_info_offset..][0..debug_info_bytes], debug_info_data.items);
    }
    if (debug_abbrev_bytes > 0) {
        @memcpy(out[debug_abbrev_offset..][0..debug_abbrev_bytes], debug_abbrev_data.items);
    }
    if (debug_str_bytes > 0) {
        @memcpy(out[debug_str_offset..][0..debug_str_bytes], debug_str_data.items);
    }

    for (traps, 0..) |trap, i| {
        const base = traps_offset + i * trap_entry_size;
        putU32(out, base + 0, 0);
        putU16(out, base + 4, trap.code);
        putU16(out, base + 6, 0);
        putU32(out, base + 8, trap.line);
        putU32(out, base + 12, trap.column);
        putU32(out, base + 16, trap.file);
    }

    for (code.sections[1..]) |section| {
        @memcpy(out[section.offset..][0..section.size], code.text[section.start..][0..section.size]);
    }
    for (code.sections, 0..) |*section, position| {
        const offset = if (position == 0) rela_text_offset else section.rela_offset;
        const table = out[offset..][0 .. section.reloc_count * rela_size];
        try elf_relocations.writeText(table, arch, &code, section, reloc_symbol_indices);
    }
    elf_relocations.writeTraps(out[rela_traps_offset..][0..rela_traps_bytes], arch, &code, trap_entry_size);
    elf_relocations.writeUnwind(out[rela_eh_frame_offset..][0..rela_eh_frame_bytes], arch, &code, eh_relocs);
    if (has_debug_line) {
        const table = out[rela_debug_line_offset..][0..rela_debug_line_bytes];
        elf_relocations.writeLines(table, arch, &code, line_addresses.?);
    }
    if (has_debug_info) {
        const table = out[rela_debug_info_offset..][0..rela_debug_info_bytes];
        elf_relocations.writeDebugInfo(table, arch, &code, debug_relocs.?, .{
            .abbrev = debug_abbrev_symbol,
            .str = debug_str_symbol,
            .line = debug_line_symbol,
            .defined = &defined,
        });
    }

    for (symbols.items, 0..) |symbol, i| {
        const base = symtab_offset + i * symbol_size;
        putU32(out, base + 0, symbol.name_off);
        putU8(out, base + 4, symbol.info);
        putU8(out, base + 5, symbol.other);
        putU16(out, base + 6, symbol.shndx);
        putU64(out, base + 8, symbol.value);
        putU64(out, base + 16, symbol.size);
    }

    if (strtab.items.len > 0) {
        @memcpy(out[strtab_offset..][0..strtab.items.len], strtab.items);
    }
    if (shstrtab.items.len > 0) {
        @memcpy(out[shstrtab_offset..][0..shstrtab.items.len], shstrtab.items);
    }

    elf_sections.write(out, .{
        .headers_offset = section_headers_offset,
        .first_global_symbol = first_global_symbol,
        .has_debug_line = has_debug_line,
        .has_debug_info = has_debug_info,
        .text_name_off = text_name_off,
        .rela_text_name_off = rela_text_name_off,
        .data_name_off = data_name_off,
        .traps_name_off = traps_name_off,
        .rela_traps_name_off = rela_traps_name_off,
        .symtab_name_off = symtab_name_off,
        .strtab_name_off = strtab_name_off,
        .shstrtab_name_off = shstrtab_name_off,
        .eh_frame_name_off = eh_frame_name_off,
        .rela_eh_frame_name_off = rela_eh_frame_name_off,
        .gnu_stack_name_off = gnu_stack_name_off,
        .stackmaps_name_off = stackmaps_name_off,
        .has_stackmaps = has_stackmaps,
        .tdata_section = tdata_section,
        .tdata_name_off = tdata_name_off,
        .tdata_offset = tdata_offset,
        .tdata_bytes = split.thread_data.len,
        .tdata_alignment = split.thread_alignment,
        .named = split.named,
        .code = code.sections[1..],
        .rela_data_section = rela_data_section,
        .rela_data_name_off = rela_data_name_off,
        .rela_data_offset = rela_data_offset,
        .rela_data_bytes = rela_data_bytes,
        .debug_line_name_off = debug_line_name_off,
        .rela_debug_line_name_off = rela_debug_line_name_off,
        .debug_info_name_off = debug_info_name_off,
        .debug_abbrev_name_off = debug_abbrev_name_off,
        .debug_str_name_off = debug_str_name_off,
        .rela_debug_info_name_off = rela_debug_info_name_off,
        .text_offset = text_offset,
        .text_bytes = text.len,
        .rela_text_offset = rela_text_offset,
        .rela_text_bytes = rela_text_bytes,
        .data_offset = data_offset,
        .data_alignment = split.data_alignment,
        .data_bytes = split.data.len,
        .traps_offset = traps_offset,
        .traps_bytes = traps_bytes,
        .rela_traps_offset = rela_traps_offset,
        .rela_traps_bytes = rela_traps_bytes,
        .eh_frame_offset = eh_frame_offset,
        .eh_frame_bytes = eh_frame_bytes,
        .rela_eh_frame_offset = rela_eh_frame_offset,
        .rela_eh_frame_bytes = rela_eh_frame_bytes,
        .stackmaps_section = stackmaps_section,
        .stackmaps_offset = stackmaps_offset,
        .stackmaps_bytes = stackmaps_bytes,
        .rela_stackmaps_name_off = rela_stackmaps_name_off,
        .rela_stackmaps_offset = rela_stackmaps_offset,
        .rela_stackmaps_bytes = stackmap_section.rela.len,
        .property_section = property_section,
        .property_name_off = property_name_off,
        .property_offset = property_offset,
        .property_bytes = property_bytes,
        .symtab_offset = symtab_offset,
        .symtab_bytes = symtab_bytes,
        .strtab_offset = strtab_offset,
        .strtab_bytes = strtab.items.len,
        .shstrtab_offset = shstrtab_offset,
        .shstrtab_bytes = shstrtab.items.len,
        .debug_line_section = debug_line_section,
        .rela_debug_line_section = rela_debug_line_section,
        .debug_line_offset = debug_line_offset,
        .debug_line_bytes = debug_line_bytes,
        .rela_debug_line_offset = rela_debug_line_offset,
        .rela_debug_line_bytes = rela_debug_line_bytes,
        .debug_info_section = debug_info_section,
        .debug_abbrev_section = debug_abbrev_section,
        .debug_str_section = debug_str_section,
        .rela_debug_info_section = rela_debug_info_section,
        .debug_info_offset = debug_info_offset,
        .debug_info_bytes = debug_info_bytes,
        .debug_abbrev_offset = debug_abbrev_offset,
        .debug_abbrev_bytes = debug_abbrev_bytes,
        .debug_str_offset = debug_str_offset,
        .debug_str_bytes = debug_str_bytes,
        .rela_debug_info_offset = rela_debug_info_offset,
        .rela_debug_info_bytes = rela_debug_info_bytes,
    });

    return out;
}
