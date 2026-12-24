const std = @import("std");
const object_types = @import("../types.zig");
const eh_frame = @import("../dwarf/eh_frame.zig");
const debug_line_builder = @import("../dwarf/debug_line.zig");
const debug_info_builder = @import("../dwarf/sections.zig");
const elf_sections = @import("sections.zig");
const gnu_property = @import("gnu_property.zig");

const Arch = object_types.Arch;
const FunctionInfo = object_types.FunctionInfo;
const Reloc = object_types.Reloc;
const GlobalInfo = object_types.GlobalInfo;
const TrapInfo = object_types.TrapInfo;
const DebugLine = object_types.DebugLine;

pub const Error = error{
    DuplicateSymbol,
    OutputTooLarge,
    RelocationArchMismatch,
} || std.mem.Allocator.Error;

const ElfSym = struct {
    name: []const u8,
    name_off: u32 = 0,
    info: u8,
    shndx: u16,
    value: u64,
    size: u64,
};

const elf_header_size: usize = 64;
const section_header_size: usize = elf_sections.section_header_size;
const symbol_size: usize = 24;
const rela_size: usize = 24;
const trap_entry_size: usize = 24;
const text_section_symbol: u32 = 1;

const section_index = elf_sections.section_index;

const r_x86_64_64: u32 = 1;
const r_x86_64_pc32: u32 = 2;
const r_x86_64_plt32: u32 = 4;
const r_x86_64_32: u32 = 10;
const r_aarch64_abs64: u32 = 257;
const r_aarch64_abs32: u32 = 258;
const r_aarch64_prel32: u32 = 261;
const r_aarch64_adr_prel_pg_hi21: u32 = 275;
const r_aarch64_add_abs_lo12_nc: u32 = 277;
const r_aarch64_jump26: u32 = 282;
const r_aarch64_call26: u32 = 283;
const r_riscv_32: u32 = 1;
const r_riscv_64: u32 = 2;
const r_riscv_branch: u32 = 16;
const r_riscv_jal: u32 = 17;
const r_riscv_call_plt: u32 = 19;
const r_riscv_pcrel_hi20: u32 = 23;
const r_riscv_pcrel_lo12_i: u32 = 24;
const r_riscv_32_pcrel: u32 = 57;
const em_x86_64: u16 = 62;
const em_aarch64: u16 = 183;
const em_riscv: u16 = 243;
const ef_riscv_float_abi_double: u32 = 0x4;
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

fn putI64(buf: []u8, offset: usize, value: i64) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(i64, &bytes, value, .little);
    @memcpy(buf[offset..][0..8], &bytes);
}

fn appendName(list: *std.ArrayList(u8), alloc: std.mem.Allocator, name: []const u8) Error!u32 {
    if (list.items.len > std.math.maxInt(u32)) return error.OutputTooLarge;
    const offset: u32 = @intCast(list.items.len);
    try list.appendSlice(alloc, name);
    try list.append(alloc, 0);
    return offset;
}

fn appendSectionSymbol(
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

fn relocType(arch: Arch, kind: object_types.RelocKind) Error!u32 {
    return switch (arch) {
        .x86_64 => switch (kind) {
            .call32, .jump32 => r_x86_64_plt32,
            .pc32 => r_x86_64_pc32,
            else => error.RelocationArchMismatch,
        },
        .aarch64 => switch (kind) {
            .call26 => r_aarch64_call26,
            .jump26 => r_aarch64_jump26,
            .adr_prel_pg_hi21 => r_aarch64_adr_prel_pg_hi21,
            .add_abs_lo12_nc => r_aarch64_add_abs_lo12_nc,
            else => error.RelocationArchMismatch,
        },
        .riscv64 => switch (kind) {
            .riscv_64 => r_riscv_64,
            .riscv_branch => r_riscv_branch,
            .riscv_jal => r_riscv_jal,
            .riscv_call_plt => r_riscv_call_plt,
            .riscv_pcrel_hi20 => r_riscv_pcrel_hi20,
            .riscv_pcrel_lo12_i => r_riscv_pcrel_lo12_i,
            else => error.RelocationArchMismatch,
        },
    };
}

fn trapRelocType(arch: Arch) u32 {
    return switch (arch) {
        .x86_64 => r_x86_64_64,
        .aarch64 => r_aarch64_abs64,
        .riscv64 => r_riscv_64,
    };
}

fn abs32RelocType(arch: Arch) u32 {
    return switch (arch) {
        .x86_64 => r_x86_64_32,
        .aarch64 => r_aarch64_abs32,
        .riscv64 => r_riscv_32,
    };
}

fn ehFrameRelocType(arch: Arch) u32 {
    return switch (arch) {
        .x86_64 => r_x86_64_pc32,
        .aarch64 => r_aarch64_prel32,
        .riscv64 => r_riscv_32_pcrel,
    };
}

fn machineFor(arch: Arch) u16 {
    return switch (arch) {
        .x86_64 => em_x86_64,
        .aarch64 => em_aarch64,
        .riscv64 => em_riscv,
    };
}

fn flagsFor(arch: Arch) u32 {
    return switch (arch) {
        .x86_64 => 0,
        .aarch64 => 0,
        .riscv64 => ef_riscv_float_abi_double,
    };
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
        traps,
        debug_lines,
        source_files,
        debug,
        &.{},
        null,
    );
}

pub fn emitElf64ForArchDebugStackmaps(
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
    stackmaps: []const u8,
    property_note: ?gnu_property.Note,
) Error![]u8 {
    for (relocs) |reloc| {
        _ = try relocType(arch, reloc.kind);
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var eh_frame_data: std.ArrayList(u8) = .empty;
    const eh_relocs = try eh_frame.build(arena, arch, functions, &eh_frame_data);
    var debug_line_data: std.ArrayList(u8) = .empty;
    const debug_address_offset = try debug_line_builder.build(
        arena,
        source_files,
        debug_lines,
        @intCast(text.len),
        &debug_line_data,
    );
    const has_debug_line = debug_address_offset != null;

    var debug_info_data: std.ArrayList(u8) = .empty;
    var debug_abbrev_data: std.ArrayList(u8) = .empty;
    var debug_str_data: std.ArrayList(u8) = .empty;
    const debug_relocs = try debug_info_builder.build(
        arena,
        &debug,
        source_files,
        @intCast(text.len),
        has_debug_line,
        &debug_info_data,
        &debug_abbrev_data,
        &debug_str_data,
    );
    const has_debug_info = debug_relocs != null;

    var next_section: u16 = 11;
    var stackmaps_section: u16 = 0;
    const has_stackmaps = stackmaps.len > 0;
    if (has_stackmaps) {
        stackmaps_section = next_section;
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
    const section_count: usize = next_section;

    var symbols: std.ArrayList(ElfSym) = .empty;
    try symbols.append(arena, .{
        .name = "",
        .info = 0,
        .shndx = 0,
        .value = 0,
        .size = 0,
    });
    try symbols.append(arena, .{
        .name = "",
        .info = 0x03,
        .shndx = section_index.text,
        .value = 0,
        .size = 0,
    });

    const reloc_symbol_indices = try arena.alloc(u32, relocs.len);
    for (relocs, 0..) |reloc, i| {
        if (reloc.anchor) |anchor| {
            if (symbols.items.len >= std.math.maxInt(u32)) return error.OutputTooLarge;
            const index: u32 = @intCast(symbols.items.len);
            try symbols.append(arena, .{
                .name = "",
                .info = 0x00,
                .shndx = section_index.text,
                .value = anchor,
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
    const first_global_symbol: u32 = @intCast(symbols.items.len);

    var defined = std.StringHashMap(u32).init(arena);
    for (functions) |func| {
        if (defined.contains(func.name)) return error.DuplicateSymbol;
        if (symbols.items.len >= std.math.maxInt(u32)) return error.OutputTooLarge;
        const index: u32 = @intCast(symbols.items.len);
        try symbols.append(arena, .{
            .name = func.name,
            .info = 0x12,
            .shndx = section_index.text,
            .value = func.offset,
            .size = func.size,
        });
        try defined.put(func.name, index);
    }
    for (globals) |global| {
        if (defined.contains(global.name)) return error.DuplicateSymbol;
        if (symbols.items.len >= std.math.maxInt(u32)) return error.OutputTooLarge;
        const index: u32 = @intCast(symbols.items.len);
        try symbols.append(arena, .{
            .name = global.name,
            .info = 0x11,
            .shndx = section_index.data,
            .value = global.offset,
            .size = global.size,
        });
        try defined.put(global.name, index);
    }

    var undefined_symbols = std.StringHashMap(u32).init(arena);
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
            .info = 0x10,
            .shndx = 0,
            .value = 0,
            .size = 0,
        });
        try undefined_symbols.put(reloc.symbol, index);
        reloc_symbol_indices[i] = index;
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
    const stackmaps_name_off = if (has_stackmaps)
        try appendName(&shstrtab, arena, ".ingot_stackmaps")
    else
        0;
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
    const rela_text_bytes = try mulSize(relocs.len, rela_size);
    const data_offset = try alignUp(try addSize(rela_text_offset, rela_text_bytes), 16);
    const traps_offset = try alignUp(try addSize(data_offset, data.len), 8);
    const traps_bytes = try mulSize(traps.len, trap_entry_size);
    const rela_traps_offset = try alignUp(try addSize(traps_offset, traps_bytes), 8);
    const rela_traps_bytes = try mulSize(traps.len, rela_size);
    const eh_frame_offset = try alignUp(try addSize(rela_traps_offset, rela_traps_bytes), 8);
    const eh_frame_bytes = eh_frame_data.items.len;
    const rela_eh_frame_offset = try alignUp(try addSize(eh_frame_offset, eh_frame_bytes), 8);
    const rela_eh_frame_bytes = try mulSize(eh_relocs.len, rela_size);
    var after_debug = try addSize(rela_eh_frame_offset, rela_eh_frame_bytes);
    var stackmaps_offset: usize = 0;
    var stackmaps_bytes: usize = 0;
    if (has_stackmaps) {
        stackmaps_offset = try alignUp(after_debug, 8);
        stackmaps_bytes = stackmaps.len;
        after_debug = try addSize(stackmaps_offset, stackmaps_bytes);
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
        rela_debug_line_bytes = rela_size;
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
    putU16(out, 18, machineFor(arch));
    putU32(out, 20, 1);
    putU64(out, 24, 0);
    putU64(out, 32, 0);
    putU64(out, 40, @intCast(section_headers_offset));
    putU32(out, 48, flagsFor(arch));
    putU16(out, 52, @intCast(elf_header_size));
    putU16(out, 54, 0);
    putU16(out, 56, 0);
    putU16(out, 58, @intCast(section_header_size));
    putU16(out, 60, @intCast(section_count));
    putU16(out, 62, section_index.shstrtab);

    if (text.len > 0) {
        @memcpy(out[text_offset..][0..text.len], text);
    }
    if (data.len > 0) {
        @memcpy(out[data_offset..][0..data.len], data);
    }
    if (eh_frame_bytes > 0) {
        @memcpy(out[eh_frame_offset..][0..eh_frame_bytes], eh_frame_data.items);
    }
    if (stackmaps_bytes > 0) {
        @memcpy(out[stackmaps_offset..][0..stackmaps_bytes], stackmaps);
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
        putU64(out, base + 0, 0);
        putU16(out, base + 8, trap.code);
        putU16(out, base + 10, 0);
        putU32(out, base + 12, trap.line);
        putU32(out, base + 16, trap.column);
        putU32(out, base + 20, 0);
    }

    for (relocs, 0..) |reloc, i| {
        const base = rela_text_offset + i * rela_size;
        putU64(out, base + 0, reloc.offset);
        const rel_type = try relocType(arch, reloc.kind);
        const info = (@as(u64, reloc_symbol_indices[i]) << 32) | @as(u64, rel_type);
        putU64(out, base + 8, info);
        putI64(out, base + 16, reloc.addend);
    }

    const trap_rel_type = trapRelocType(arch);
    for (traps, 0..) |trap, i| {
        const base = rela_traps_offset + i * rela_size;
        putU64(out, base + 0, i * trap_entry_size);
        const info = (@as(u64, text_section_symbol) << 32) | @as(u64, trap_rel_type);
        putU64(out, base + 8, info);
        putI64(out, base + 16, @intCast(trap.offset));
    }

    const eh_rel_type = ehFrameRelocType(arch);
    for (eh_relocs, 0..) |reloc, i| {
        const base = rela_eh_frame_offset + i * rela_size;
        putU64(out, base + 0, reloc.offset);
        const info = (@as(u64, text_section_symbol) << 32) | @as(u64, eh_rel_type);
        putU64(out, base + 8, info);
        putI64(out, base + 16, reloc.addend);
    }

    if (has_debug_line) {
        const base = rela_debug_line_offset;
        putU64(out, base + 0, debug_address_offset.?);
        const info = (@as(u64, text_section_symbol) << 32) | @as(u64, trap_rel_type);
        putU64(out, base + 8, info);
        putI64(out, base + 16, 0);
    }

    if (has_debug_info) {
        for (debug_relocs.?, 0..) |reloc, index| {
            const base = rela_debug_info_offset + index * rela_size;
            const symbol_index: u32 = switch (reloc.target) {
                .text => text_section_symbol,
                .debug_abbrev => debug_abbrev_symbol,
                .debug_str => debug_str_symbol,
                .debug_line => debug_line_symbol,
            };
            const rel_type = if (reloc.address) trap_rel_type else abs32RelocType(arch);
            putU64(out, base + 0, reloc.offset);
            const info = (@as(u64, symbol_index) << 32) | @as(u64, rel_type);
            putU64(out, base + 8, info);
            putI64(out, base + 16, reloc.addend);
        }
    }

    for (symbols.items, 0..) |symbol, i| {
        const base = symtab_offset + i * symbol_size;
        putU32(out, base + 0, symbol.name_off);
        putU8(out, base + 4, symbol.info);
        putU8(out, base + 5, 0);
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
        .stackmaps_name_off = stackmaps_name_off,
        .has_stackmaps = has_stackmaps,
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
        .data_bytes = data.len,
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
