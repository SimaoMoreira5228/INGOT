const std = @import("std");
const ir = @import("../../ir/mod.zig");
const object_types = @import("../types.zig");
const elf_sections = @import("sections.zig");
const data_sections = @import("data_sections.zig");
const code_sections = @import("code_sections.zig");
const SymbolAlias = ir.symbol_alias.SymbolAlias;
const GlobalInfo = object_types.GlobalInfo;
const FunctionInfo = object_types.FunctionInfo;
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
    code: *const code_sections.Layout,
    split: *const data_sections.Split,
    tdata_section: u16,
    pass: SymbolPass,
) !void {
    for (code.functions) |func| {
        if (func.linkage == .available or (func.linkage == .local) != (pass == .locals)) continue;
        try appendDefinedSymbol(symbols, defined, arena, functionSymbol(code, func));
    }
    for (split.globals) |global| {
        if (global.is_extern) continue;
        if ((global.linkage == .local) != (pass == .locals)) continue;
        try appendDefinedSymbol(symbols, defined, arena, globalSymbol(global, split, tdata_section));
    }
}

fn functionSymbol(code: *const code_sections.Layout, func: FunctionInfo) ElfSym {
    const location = code.locate(func.offset);
    return .{
        .name = func.name,
        .info = symbolInfo(func.linkage, 2),
        .other = elfVisibility(func.visibility),
        .shndx = location.section.index,
        .value = location.offset,
        .size = func.size,
    };
}

fn globalSymbol(global: GlobalInfo, split: *const data_sections.Split, tdata_section: u16) ElfSym {
    var section_ndx: u16 = section_index.data;
    if (global.thread_local) {
        section_ndx = tdata_section;
    } else if (global.section) |name| {
        section_ndx = split.sectionOf(name) orelse section_index.data;
    }
    return .{
        .name = global.name,
        .info = symbolInfo(global.linkage, if (global.thread_local) 6 else 1),
        .other = elfVisibility(global.visibility),
        .shndx = section_ndx,
        .value = global.offset,
        .size = global.size,
    };
}

// NOTE: the symbol each alias repeats, found by following the chain to a definition.
pub fn aliasTargets(
    arena: std.mem.Allocator,
    code: *const code_sections.Layout,
    split: *const data_sections.Split,
    tdata_section: u16,
    aliases: []const SymbolAlias,
) Error![]const ElfSym {
    if (aliases.len == 0) return &.{};

    var definitions: std.StringHashMapUnmanaged(ElfSym) = .empty;
    for (code.functions) |func| {
        if (func.linkage == .available) continue;
        try definitions.put(arena, func.name, functionSymbol(code, func));
    }
    for (split.globals) |global| {
        if (global.is_extern) continue;
        try definitions.put(arena, global.name, globalSymbol(global, split, tdata_section));
    }
    var chain: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (aliases) |alias| {
        try chain.put(arena, alias.name, alias.target);
    }

    const targets = try arena.alloc(ElfSym, aliases.len);
    for (aliases, targets) |alias, *target| {
        var name = alias.target;
        var steps: usize = 0;
        while (chain.get(name)) |next| : (steps += 1) {
            if (steps == aliases.len) return error.InvalidSymbolAlias;
            name = next;
        }
        target.* = definitions.get(name) orelse return error.InvalidSymbolAlias;
    }
    return targets;
}

pub fn appendAliases(
    symbols: *std.ArrayList(ElfSym),
    defined: *std.StringHashMap(u32),
    arena: std.mem.Allocator,
    aliases: []const SymbolAlias,
    targets: []const ElfSym,
    pass: SymbolPass,
) !void {
    for (aliases, targets) |alias, target| {
        if ((alias.linkage == .local) != (pass == .locals)) continue;
        var symbol = target;
        symbol.name = alias.name;
        symbol.info = symbolInfo(alias.linkage, target.info & 0x0f);
        symbol.other = elfVisibility(alias.visibility);
        try appendDefinedSymbol(symbols, defined, arena, symbol);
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
