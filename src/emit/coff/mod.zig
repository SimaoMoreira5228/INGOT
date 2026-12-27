const std = @import("std");
const unwind_x64 = @import("unwind_x64.zig");
const ir = @import("../../ir/mod.zig");
const object_types = @import("../types.zig");

const Arch = object_types.Arch;
const FunctionInfo = object_types.FunctionInfo;
const Reloc = object_types.Reloc;
const RelocKind = object_types.RelocKind;
const GlobalInfo = object_types.GlobalInfo;
const TrapInfo = object_types.TrapInfo;

pub const Error = error{
    DuplicateSymbol,
    InvalidRelocation,
    OutputTooLarge,
    RelocationArchMismatch,
    UnsupportedArch,
    Unsupported,
} || std.mem.Allocator.Error;

const CoffSymbol = struct {
    name: []const u8,
    value: u32,
    section: u16,
    sym_type: u16,
    storage_class: u8,
    name_offset: u32 = 0,
};

const coff_header_size: usize = 20;
const section_header_size: usize = 40;
const reloc_entry_size: usize = 10;
const symbol_entry_size: usize = 18;
const trap_entry_size: usize = 20;
const section_count: usize = 3;

const section_text: u16 = 1;
const section_data: u16 = 2;
const section_traps: u16 = 3;
const section_xdata: u16 = 4;
const text_section_symbol_index: u32 = 0;

const machine_amd64: u16 = 0x8664;
const machine_arm64: u16 = 0xAA64;

const image_scn_cnt_code: u32 = 0x00000020;
const image_scn_cnt_initialized_data: u32 = 0x00000040;
const image_scn_mem_execute: u32 = 0x20000000;
const image_scn_mem_read: u32 = 0x40000000;
const image_scn_mem_write: u32 = 0x80000000;
const image_scn_align_4bytes: u32 = 0x00300000;
const image_scn_align_8bytes: u32 = 0x00400000;
const image_scn_align_16bytes: u32 = 0x00500000;
const image_scn_align_64bytes: u32 = 0x00700000;

const characteristics_text_x86_64: u32 =
    image_scn_cnt_code |
    image_scn_mem_execute |
    image_scn_mem_read |
    image_scn_align_64bytes;

const characteristics_text_aarch64: u32 =
    image_scn_cnt_code |
    image_scn_mem_execute |
    image_scn_mem_read |
    image_scn_align_4bytes;

const characteristics_unwind: u32 =
    image_scn_cnt_initialized_data |
    image_scn_mem_read |
    image_scn_align_4bytes;

const characteristics_data: u32 =
    image_scn_cnt_initialized_data |
    image_scn_mem_read |
    image_scn_mem_write |
    image_scn_align_16bytes;

const characteristics_traps: u32 =
    image_scn_cnt_initialized_data |
    image_scn_mem_read |
    image_scn_align_8bytes;

const image_rel_amd64_rel32: u16 = 0x0004;
const image_rel_amd64_addr32nb: u16 = 0x0003;
const image_rel_arm64_branch26: u16 = 0x0003;
const image_rel_arm64_pagebase_rel21: u16 = 0x0004;
const image_rel_arm64_pageoffset_12a: u16 = 0x0006;
const image_rel_arm64_rel32: u16 = 0x0011;

const image_sym_class_external: u8 = 2;
const image_sym_class_static: u8 = 3;

// TODO: COFF weak symbols need an auxiliary record naming a fallback, which is not written yet.
fn storageClass(linkage: ir.Linkage) error{Unsupported}!u8 {
    return switch (linkage) {
        .exported => image_sym_class_external,
        .local => image_sym_class_static,
        .weak => error.Unsupported,
        .available => unreachable,
    };
}
const image_sym_type_function: u16 = 0x20;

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

fn u32Value(value: usize) Error!u32 {
    if (value > std.math.maxInt(u32)) return error.OutputTooLarge;
    return @intCast(value);
}

fn u16Count(value: usize) Error!u16 {
    if (value > std.math.maxInt(u16)) return error.OutputTooLarge;
    return @intCast(value);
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

fn readU32(buf: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, buf[offset..][0..4], .little);
}

fn putI32(buf: []u8, offset: usize, value: i32) void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(i32, &bytes, value, .little);
    @memcpy(buf[offset..][0..4], &bytes);
}

fn putU64(buf: []u8, offset: usize, value: u64) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .little);
    @memcpy(buf[offset..][0..8], &bytes);
}

fn appendString(list: *std.ArrayList(u8), alloc: std.mem.Allocator, text: []const u8) Error!u32 {
    if (list.items.len > std.math.maxInt(u32)) return error.OutputTooLarge;
    const offset: u32 = @intCast(list.items.len);
    try list.appendSlice(alloc, text);
    try list.append(alloc, 0);
    if (list.items.len > std.math.maxInt(u32)) return error.OutputTooLarge;
    return offset;
}

fn validateArch(arch: Arch) Error!void {
    switch (arch) {
        .x86_64, .aarch64 => {},
        .riscv64 => return error.UnsupportedArch,
    }
}

fn machineFor(arch: Arch) Error!u16 {
    return switch (arch) {
        .x86_64 => machine_amd64,
        .aarch64 => machine_arm64,
        .riscv64 => error.UnsupportedArch,
    };
}

fn textCharacteristicsFor(arch: Arch) Error!u32 {
    return switch (arch) {
        .x86_64 => characteristics_text_x86_64,
        .aarch64 => characteristics_text_aarch64,
        .riscv64 => error.UnsupportedArch,
    };
}

fn relocType(arch: Arch, kind: RelocKind) Error!u16 {
    return switch (arch) {
        .x86_64 => switch (kind) {
            .call32, .jump32, .pc32 => image_rel_amd64_rel32,
            else => error.RelocationArchMismatch,
        },
        .aarch64 => switch (kind) {
            .call26, .jump26 => image_rel_arm64_branch26,
            .adr_prel_pg_hi21 => image_rel_arm64_pagebase_rel21,
            .add_abs_lo12_nc => image_rel_arm64_pageoffset_12a,
            else => error.RelocationArchMismatch,
        },
        .riscv64 => error.UnsupportedArch,
    };
}

const DataReloc = struct {
    offset: u32,
    symbol_index: u32,
    addend: i64,
};

fn dataRelocType(arch: Arch) Error!u16 {
    return switch (arch) {
        .x86_64 => 0x0001,
        .aarch64 => 0x000E,
        .riscv64 => error.UnsupportedArch,
    };
}

fn trapRelocTypeFor(arch: Arch) Error!u16 {
    return switch (arch) {
        .x86_64 => image_rel_amd64_rel32,
        .aarch64 => image_rel_arm64_rel32,
        .riscv64 => error.UnsupportedArch,
    };
}

fn relocFieldValue(addend: i64) Error!i32 {
    const field = std.math.add(i64, addend, 4) catch return error.InvalidRelocation;
    if (field < std.math.minInt(i32) or field > std.math.maxInt(i32)) return error.InvalidRelocation;
    return @intCast(field);
}

fn arm64AddendBits(addend: i64) Error!u32 {
    const limit = @as(i64, 1) << 20;
    if (addend < -limit or addend >= limit) return error.InvalidRelocation;
    const signed: i32 = @intCast(addend);
    return @bitCast(signed);
}

fn validateX86Reloc(reloc: Reloc, text_len: usize) Error!void {
    _ = try relocType(.x86_64, reloc.kind);
    const end = std.math.add(usize, @as(usize, reloc.offset), 4) catch return error.InvalidRelocation;
    if (end > text_len) return error.InvalidRelocation;
    _ = try relocFieldValue(reloc.addend);
}

fn validateArm64Reloc(reloc: Reloc, text_len: usize) Error!void {
    _ = try relocType(.aarch64, reloc.kind);
    if (reloc.offset % 4 != 0) return error.InvalidRelocation;
    const end = std.math.add(usize, @as(usize, reloc.offset), 4) catch return error.InvalidRelocation;
    if (end > text_len) return error.InvalidRelocation;
    switch (reloc.kind) {
        .call26, .jump26 => {
            if (reloc.addend != 0) return error.InvalidRelocation;
        },
        .adr_prel_pg_hi21, .add_abs_lo12_nc => {
            _ = try arm64AddendBits(reloc.addend);
        },
        else => return error.RelocationArchMismatch,
    }
}

fn validateReloc(arch: Arch, reloc: Reloc, text_len: usize) Error!void {
    switch (arch) {
        .x86_64 => try validateX86Reloc(reloc, text_len),
        .aarch64 => try validateArm64Reloc(reloc, text_len),
        .riscv64 => return error.UnsupportedArch,
    }
}

fn arm64InstructionWord(word: u32, reloc: Reloc) Error!u32 {
    switch (reloc.kind) {
        .call26, .jump26 => return word & 0xFC000000,
        .adr_prel_pg_hi21 => {
            const addend = try arm64AddendBits(reloc.addend);
            const immediate = addend & 0x001FFFFF;
            const mask: u32 = (@as(u32, 3) << 29) | (@as(u32, 0x1FFFFC) << 3);
            const encoded = ((immediate & 3) << 29) | ((immediate & 0x1FFFFC) << 3);
            return (word & ~mask) | encoded;
        },
        .add_abs_lo12_nc => {
            const addend = try arm64AddendBits(reloc.addend);
            const mask: u32 = @as(u32, 0xFFF) << 10;
            return (word & ~mask) | ((addend & 0xFFF) << 10);
        },
        else => return error.RelocationArchMismatch,
    }
}

fn writeRelocField(out: []u8, field_offset: usize, arch: Arch, reloc: Reloc) Error!void {
    switch (arch) {
        .x86_64 => putI32(out, field_offset, try relocFieldValue(reloc.addend)),
        .aarch64 => {
            const word = readU32(out, field_offset);
            putU32(out, field_offset, try arm64InstructionWord(word, reloc));
        },
        .riscv64 => return error.UnsupportedArch,
    }
}

fn writeSectionHeader(
    out: []u8,
    offset: usize,
    name: []const u8,
    raw_size: u32,
    raw_offset: u32,
    reloc_offset: u32,
    reloc_count: u16,
    characteristics: u32,
) void {
    @memset(out[offset..][0..8], 0);
    @memcpy(out[offset..][0..name.len], name);
    putU32(out, offset + 8, raw_size);
    putU32(out, offset + 12, 0);
    putU32(out, offset + 16, raw_size);
    putU32(out, offset + 20, raw_offset);
    putU32(out, offset + 24, reloc_offset);
    putU32(out, offset + 28, 0);
    putU16(out, offset + 32, reloc_count);
    putU16(out, offset + 34, 0);
    putU32(out, offset + 36, characteristics);
}

fn writeSymbol(out: []u8, offset: usize, symbol: CoffSymbol) void {
    @memset(out[offset..][0..8], 0);
    if (symbol.name.len > 8) {
        putU32(out, offset + 4, symbol.name_offset);
    } else {
        @memcpy(out[offset..][0..symbol.name.len], symbol.name);
    }
    putU32(out, offset + 8, symbol.value);
    putU16(out, offset + 12, symbol.section);
    putU16(out, offset + 14, symbol.sym_type);
    putU8(out, offset + 16, symbol.storage_class);
    putU8(out, offset + 17, 0);
}

pub fn emitCoff64(
    gpa: std.mem.Allocator,
    text: []const u8,
    functions: []const FunctionInfo,
    relocs: []const Reloc,
    data: []const u8,
    globals: []const GlobalInfo,
    traps: []const TrapInfo,
) Error![]u8 {
    return emitCoff64ForArch(gpa, .x86_64, text, functions, relocs, data, globals, traps);
}

pub fn emitCoff64ForArch(
    gpa: std.mem.Allocator,
    arch: Arch,
    text: []const u8,
    functions: []const FunctionInfo,
    relocs: []const Reloc,
    data: []const u8,
    globals: []const GlobalInfo,
    traps: []const TrapInfo,
) Error![]u8 {
    try validateArch(arch);

    var has_weak_extern = false;
    for (globals) |global| {
        has_weak_extern = has_weak_extern or (global.is_extern and global.linkage == .weak);
    }
    if (has_weak_extern) {
        var referenced = std.StringHashMap(void).init(gpa);
        defer referenced.deinit();
        for (relocs) |reloc| try referenced.put(reloc.symbol, {});
        for (globals) |global| {
            for (global.relocs) |reloc| try referenced.put(reloc.symbol, {});
        }
        for (globals) |global| {
            if (global.is_extern and global.linkage == .weak and referenced.contains(global.name)) {
                return error.Unsupported;
            }
        }
    }

    for (globals) |global| {
        if (global.is_extern) continue;
        if (global.thread_local or global.section != null) return error.Unsupported;
    }
    for (relocs) |reloc| {
        if (reloc.kind.isThreadLocal()) return error.Unsupported;
        try validateReloc(arch, reloc, text.len);
    }

    _ = try u32Value(text.len);
    _ = try u32Value(data.len);
    const reloc_count = try u16Count(relocs.len);
    const trap_count = try u16Count(traps.len);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var symbols: std.ArrayList(CoffSymbol) = .empty;
    try symbols.append(arena, .{
        .name = ".text",
        .value = 0,
        .section = section_text,
        .sym_type = 0,
        .storage_class = image_sym_class_static,
    });

    const no_tables = unwind_x64.Tables{};
    const tables = if (arch == .x86_64) try unwind_x64.build(arena, functions) else no_tables;
    const unwinds = tables.pdata.items.len != 0;
    const sections: usize = if (unwinds) section_count + 2 else section_count;

    var symbol_indices = std.StringHashMap(u32).init(arena);
    try symbol_indices.put(".text", text_section_symbol_index);

    for (functions) |func| {
        if (func.linkage == .available) continue;
        if (symbol_indices.contains(func.name)) return error.DuplicateSymbol;
        const index = try u32Value(symbols.items.len);
        try symbols.append(arena, .{
            .name = func.name,
            .value = func.offset,
            .section = section_text,
            .sym_type = image_sym_type_function,
            .storage_class = try storageClass(func.linkage),
        });
        try symbol_indices.put(func.name, index);
    }

    for (globals) |global| {
        if (global.is_extern) continue;
        if (symbol_indices.contains(global.name)) return error.DuplicateSymbol;
        const index = try u32Value(symbols.items.len);
        try symbols.append(arena, .{
            .name = global.name,
            .value = global.offset,
            .section = section_data,
            .sym_type = 0,
            .storage_class = try storageClass(global.linkage),
        });
        try symbol_indices.put(global.name, index);
    }

    var data_relocs: std.ArrayList(DataReloc) = .empty;
    for (globals) |global| {
        if (global.is_extern) continue;
        for (global.relocs) |reloc| {
            const offset = try u32Value(@as(usize, global.offset) + reloc.offset);
            if (@as(usize, offset) + 8 > data.len) return error.InvalidRelocation;
            const index = symbol_indices.get(reloc.symbol) orelse blk: {
                const index = try u32Value(symbols.items.len);
                try symbols.append(arena, .{
                    .name = reloc.symbol,
                    .value = 0,
                    .section = 0,
                    .sym_type = 0,
                    .storage_class = image_sym_class_external,
                });
                try symbol_indices.put(reloc.symbol, index);
                break :blk index;
            };
            try data_relocs.append(arena, .{ .offset = offset, .symbol_index = index, .addend = reloc.addend });
        }
    }
    const data_reloc_count = std.math.cast(u16, data_relocs.items.len) orelse return error.OutputTooLarge;

    const reloc_symbol_indices = try arena.alloc(u32, relocs.len);
    for (relocs, 0..) |reloc, i| {
        if (symbol_indices.get(reloc.symbol)) |index| {
            reloc_symbol_indices[i] = index;
            continue;
        }
        const index = try u32Value(symbols.items.len);
        try symbols.append(arena, .{
            .name = reloc.symbol,
            .value = 0,
            .section = 0,
            .sym_type = 0,
            .storage_class = image_sym_class_external,
        });
        try symbol_indices.put(reloc.symbol, index);
        reloc_symbol_indices[i] = index;
    }

    const xdata_symbol_index = try u32Value(symbols.items.len);
    if (unwinds) {
        try symbols.append(arena, .{
            .name = ".xdata",
            .value = 0,
            .section = section_xdata,
            .sym_type = 0,
            .storage_class = image_sym_class_static,
        });
    }
    const symbol_count = try u32Value(symbols.items.len);

    var strtab: std.ArrayList(u8) = .empty;
    const strtab_header = [_]u8{ 0, 0, 0, 0 };
    try strtab.appendSlice(arena, &strtab_header);
    const traps_section_name_offset = try appendString(&strtab, arena, ".ingot_traps");
    for (symbols.items) |*symbol| {
        if (symbol.name.len <= 8) continue;
        symbol.name_offset = try appendString(&strtab, arena, symbol.name);
    }
    putU32(strtab.items, 0, @intCast(strtab.items.len));

    const text_bytes = try u32Value(text.len);
    const data_bytes = try u32Value(data.len);
    const traps_bytes = try mulSize(traps.len, trap_entry_size);
    const traps_bytes_u32 = try u32Value(traps_bytes);
    const text_relocs_bytes = try mulSize(relocs.len, reloc_entry_size);
    const traps_relocs_bytes = try mulSize(traps.len, reloc_entry_size);
    const symtab_bytes = try mulSize(symbols.items.len, symbol_entry_size);

    const headers_end = try addSize(coff_header_size, try mulSize(sections, section_header_size));
    const text_offset = try alignUp(headers_end, 16);
    const data_offset = try alignUp(try addSize(text_offset, text.len), 16);
    const traps_offset = try alignUp(try addSize(data_offset, data.len), 8);
    const text_relocs_offset = try alignUp(try addSize(traps_offset, traps_bytes), 4);
    const traps_relocs_offset = try alignUp(try addSize(text_relocs_offset, text_relocs_bytes), 4);
    const data_relocs_offset = try alignUp(try addSize(traps_relocs_offset, traps_relocs_bytes), 4);
    const data_relocs_bytes = try mulSize(data_relocs.items.len, reloc_entry_size);
    const xdata_offset = try alignUp(try addSize(data_relocs_offset, data_relocs_bytes), 4);
    const pdata_offset = try alignUp(try addSize(xdata_offset, tables.xdata.items.len), 4);
    const pdata_relocs_offset = try alignUp(try addSize(pdata_offset, tables.pdata.items.len), 4);
    const pdata_relocs_bytes = try mulSize(tables.targets.items.len, reloc_entry_size);
    const symtab_offset = try alignUp(try addSize(pdata_relocs_offset, pdata_relocs_bytes), 4);
    const strtab_offset = try addSize(symtab_offset, symtab_bytes);
    const total_size = try addSize(strtab_offset, strtab.items.len);

    const text_offset_u32 = try u32Value(text_offset);
    const data_offset_u32 = try u32Value(data_offset);
    const traps_offset_u32 = try u32Value(traps_offset);
    const text_relocs_offset_u32 = try u32Value(text_relocs_offset);
    const traps_relocs_offset_u32 = try u32Value(traps_relocs_offset);
    const symtab_offset_u32 = try u32Value(symtab_offset);

    const out = try gpa.alloc(u8, total_size);
    errdefer gpa.free(out);
    @memset(out, 0);

    putU16(out, 0, try machineFor(arch));
    putU16(out, 2, @intCast(sections));
    putU32(out, 4, 0);
    putU32(out, 8, symtab_offset_u32);
    putU32(out, 12, symbol_count);
    putU16(out, 16, 0);
    putU16(out, 18, 0);

    if (text.len > 0) {
        @memcpy(out[text_offset..][0..text.len], text);
    }
    if (data.len > 0) {
        @memcpy(out[data_offset..][0..data.len], data);
    }

    for (relocs) |reloc| {
        const field_offset = text_offset + @as(usize, reloc.offset);
        try writeRelocField(out, field_offset, arch, reloc);
    }

    for (traps, 0..) |trap, i| {
        const base = traps_offset + i * trap_entry_size;
        // NOTE: a `REL32` counts from the end of its field, and the table holds offsets from the start.
        putU32(out, base + 0, try u32Value(@as(usize, trap.offset) + 4));
        putU16(out, base + 4, trap.code);
        putU16(out, base + 6, 0);
        putU32(out, base + 8, trap.line);
        putU32(out, base + 12, trap.column);
        putU32(out, base + 16, trap.file);
    }

    for (relocs, 0..) |reloc, i| {
        const base = text_relocs_offset + i * reloc_entry_size;
        putU32(out, base + 0, reloc.offset);
        putU32(out, base + 4, reloc_symbol_indices[i]);
        putU16(out, base + 8, try relocType(arch, reloc.kind));
    }

    const trap_reloc_type = try trapRelocTypeFor(arch);
    for (traps, 0..) |_, i| {
        const base = traps_relocs_offset + i * reloc_entry_size;
        putU32(out, base + 0, @intCast(i * trap_entry_size));
        putU32(out, base + 4, text_section_symbol_index);
        putU16(out, base + 8, trap_reloc_type);
    }

    for (data_relocs.items, 0..) |reloc, i| {
        const base = data_relocs_offset + i * reloc_entry_size;
        putU64(out, data_offset + reloc.offset, @bitCast(reloc.addend));
        putU32(out, base + 0, reloc.offset);
        putU32(out, base + 4, reloc.symbol_index);
        putU16(out, base + 8, try dataRelocType(arch));
    }

    if (unwinds) {
        @memcpy(out[xdata_offset..][0..tables.xdata.items.len], tables.xdata.items);
        @memcpy(out[pdata_offset..][0..tables.pdata.items.len], tables.pdata.items);
        for (tables.targets.items, 0..) |target, i| {
            const base = pdata_relocs_offset + i * reloc_entry_size;
            putU32(out, base + 0, @intCast(i * 4));
            putU32(out, base + 4, if (target == .text) text_section_symbol_index else xdata_symbol_index);
            putU16(out, base + 8, image_rel_amd64_addr32nb);
        }
    }

    for (symbols.items, 0..) |symbol, i| {
        writeSymbol(out, symtab_offset + i * symbol_entry_size, symbol);
    }

    @memcpy(out[strtab_offset..][0..strtab.items.len], strtab.items);

    var traps_name_buf: [8]u8 = @splat(0);
    const traps_name = std.fmt.bufPrint(&traps_name_buf, "/{d}", .{traps_section_name_offset}) catch return error.OutputTooLarge;

    const text_reloc_pointer: u32 = if (relocs.len == 0) 0 else text_relocs_offset_u32;
    writeSectionHeader(
        out,
        coff_header_size,
        ".text",
        text_bytes,
        text_offset_u32,
        text_reloc_pointer,
        reloc_count,
        try textCharacteristicsFor(arch),
    );

    writeSectionHeader(
        out,
        coff_header_size + section_header_size,
        ".data",
        data_bytes,
        data_offset_u32,
        if (data_relocs.items.len == 0) 0 else try u32Value(data_relocs_offset),
        data_reloc_count,
        characteristics_data,
    );

    const traps_reloc_pointer: u32 = if (traps.len == 0) 0 else traps_relocs_offset_u32;
    writeSectionHeader(
        out,
        coff_header_size + 2 * section_header_size,
        traps_name,
        traps_bytes_u32,
        traps_offset_u32,
        traps_reloc_pointer,
        trap_count,
        characteristics_traps,
    );

    if (unwinds) {
        writeSectionHeader(
            out,
            coff_header_size + 3 * section_header_size,
            ".xdata",
            try u32Value(tables.xdata.items.len),
            try u32Value(xdata_offset),
            0,
            0,
            characteristics_unwind,
        );
        writeSectionHeader(
            out,
            coff_header_size + 4 * section_header_size,
            ".pdata",
            try u32Value(tables.pdata.items.len),
            try u32Value(pdata_offset),
            try u32Value(pdata_relocs_offset),
            try u16Count(tables.targets.items.len),
            characteristics_unwind,
        );
    }

    return out;
}
