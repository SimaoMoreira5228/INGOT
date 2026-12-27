const std = @import("std");
const object_types = @import("../types.zig");
const code_sections = @import("code_sections.zig");
const debug_line = @import("../dwarf/debug_line.zig");
const eh_frame = @import("../dwarf/eh_frame.zig");
const debug_info = @import("../dwarf/sections.zig");
const target = @import("target.zig");

const Arch = object_types.Arch;

pub const entry_size: usize = 24;

fn writeEntry(table: []u8, index: usize, offset: u64, symbol: u32, kind: u32, addend: i64) void {
    const entry = table[index * entry_size ..][0..entry_size];
    std.mem.writeInt(u64, entry[0..8], offset, .little);
    std.mem.writeInt(u64, entry[8..16], (@as(u64, symbol) << 32) | kind, .little);
    std.mem.writeInt(i64, entry[16..24], addend, .little);
}

// NOTE: `symbols` holds the symbol of each relocation, in the order of `code.relocs`.
pub fn writeText(
    table: []u8,
    arch: Arch,
    code: *const code_sections.Layout,
    section: *const code_sections.Section,
    symbols: []const u32,
) !void {
    for (0..section.reloc_count) |index| {
        const at = section.first_reloc + index;
        const reloc = code.relocs[at];
        const kind = try target.relocType(arch, reloc.kind);
        writeEntry(table, index, reloc.offset - section.start, symbols[at], kind, reloc.addend);
    }
}

// NOTE: the address is relative to the field that holds it, so that the table needs no relocating once
// it is loaded and can stay read-only in a shared object.
pub fn writeTraps(table: []u8, arch: Arch, code: *const code_sections.Layout, record_size: usize) void {
    const kind = target.ehFrameRelocType(arch);
    for (code.traps, 0..) |trap, index| {
        const location = code.locate(trap.offset);
        writeEntry(table, index, index * record_size, location.section.symbol, kind, location.offset);
    }
}

pub fn writeUnwind(
    table: []u8,
    arch: Arch,
    code: *const code_sections.Layout,
    relocs: []const eh_frame.Reloc,
) void {
    const kind = target.ehFrameRelocType(arch);
    for (relocs, 0..) |reloc, index| {
        const location = code.locate(@intCast(reloc.addend));
        writeEntry(table, index, reloc.offset, location.section.symbol, kind, location.offset);
    }
}

pub fn writeLines(
    table: []u8,
    arch: Arch,
    code: *const code_sections.Layout,
    addresses: []const debug_line.Address,
) void {
    const kind = target.addressRelocType(arch);
    for (addresses, 0..) |address, index| {
        const location = code.locate(address.addend);
        writeEntry(table, index, address.offset, location.section.symbol, kind, location.offset);
    }
}

pub const DebugSymbols = struct {
    abbrev: u32,
    str: u32,
    line: u32,
};

pub fn writeDebugInfo(
    table: []u8,
    arch: Arch,
    code: *const code_sections.Layout,
    relocs: []const debug_info.DebugReloc,
    symbols: DebugSymbols,
) void {
    for (relocs, 0..) |reloc, index| {
        var addend = reloc.addend;
        const symbol: u32 = switch (reloc.target) {
            .text => blk: {
                const location = code.locate(@intCast(reloc.addend));
                addend = location.offset;
                break :blk location.section.symbol;
            },
            .debug_abbrev => symbols.abbrev,
            .debug_str => symbols.str,
            .debug_line => symbols.line,
        };
        const kind = if (reloc.address) target.addressRelocType(arch) else target.abs32RelocType(arch);
        writeEntry(table, index, reloc.offset, symbol, kind, addend);
    }
}
