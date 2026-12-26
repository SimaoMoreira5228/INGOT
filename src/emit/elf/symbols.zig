const std = @import("std");
const ir = @import("../../ir/mod.zig");
const object_types = @import("../types.zig");
const elf_sections = @import("sections.zig");
const FunctionInfo = object_types.FunctionInfo;
const GlobalInfo = object_types.GlobalInfo;
const section_index = elf_sections.section_index;
const elf = @import("mod.zig");
const Error = elf.Error;

pub const ElfSym = struct {
    name: []const u8,
    name_off: u32 = 0,
    info: u8,
    other: u8 = 0,
    shndx: u16,
    value: u64,
    size: u64,
};

pub const SymbolPass = enum { locals, non_locals };

pub fn symbolInfo(linkage: ir.Linkage, symbol_type: u8) u8 {
    const binding: u8 = switch (linkage) {
        .local => 0,
        .exported => 1,
        .weak => 2,
        .available => unreachable,
    };
    return (binding << 4) | symbol_type;
}

fn elfVisibility(visibility: ir.Visibility) u8 {
    return switch (visibility) {
        .default => 0,
        .hidden => 2,
        .protected => 3,
    };
}

pub fn appendDefinedSymbol(
    symbols: *std.ArrayList(ElfSym),
    defined: *std.StringHashMap(u32),
    arena: std.mem.Allocator,
    symbol: ElfSym,
) !void {
    if (defined.contains(symbol.name)) return error.DuplicateSymbol;
    if (symbols.items.len >= std.math.maxInt(u32)) return error.OutputTooLarge;
    const index: u32 = @intCast(symbols.items.len);
    try symbols.append(arena, symbol);
    try defined.put(symbol.name, index);
}

pub fn appendDefinedSymbols(
    symbols: *std.ArrayList(ElfSym),
    defined: *std.StringHashMap(u32),
    arena: std.mem.Allocator,
    functions: []const FunctionInfo,
    globals: []const GlobalInfo,
    data_section: u16,
    tdata_section: u16,
    init_array_section: u16,
    fini_array_section: u16,
    pass: SymbolPass,
) !void {
    for (functions) |func| {
        if (func.linkage == .available or (func.linkage == .local) != (pass == .locals)) continue;
        try appendDefinedSymbol(symbols, defined, arena, .{
            .name = func.name,
            .info = symbolInfo(func.linkage, 2),
            .other = elfVisibility(func.visibility),
            .shndx = section_index.text,
            .value = func.offset,
            .size = func.size,
        });
    }
    for (globals) |global| {
        if (global.is_extern) continue;
        if ((global.linkage == .local) != (pass == .locals)) continue;
        const section_ndx: u16 = if (global.thread_local)
            tdata_section
        else if (global.section) |name|
            if (std.mem.eql(u8, name, ".init_array")) init_array_section else fini_array_section
        else
            data_section;
        try appendDefinedSymbol(symbols, defined, arena, .{
            .name = global.name,
            .info = symbolInfo(global.linkage, if (global.thread_local) 6 else 1),
            .other = elfVisibility(global.visibility),
            .shndx = section_ndx,
            .value = global.offset,
            .size = global.size,
        });
    }
}

pub fn appendName(list: *std.ArrayList(u8), alloc: std.mem.Allocator, name: []const u8) Error!u32 {
    if (list.items.len > std.math.maxInt(u32)) return error.OutputTooLarge;
    const offset: u32 = @intCast(list.items.len);
    try list.appendSlice(alloc, name);
    try list.append(alloc, 0);
    return offset;
}

pub fn appendSectionSymbol(
    symbols: *std.ArrayList(ElfSym),
    alloc: std.mem.Allocator,
    shndx: u16,
) Error!u32 {
    if (symbols.items.len >= std.math.maxInt(u32)) return error.OutputTooLarge;
    const index: u32 = @intCast(symbols.items.len);
    try symbols.append(alloc, .{
        .name = "",
        .info = 0x03,
        .shndx = shndx,
        .value = 0,
        .size = 0,
    });
    return index;
}
