const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const object = @import("../../../../src/emit/mod.zig");
const object_types = @import("../../../../src/emit/types.zig");
const codegen = @import("../../../../src/backend/x86_64/mod.zig");
const debug_info = @import("../../../../src/emit/dwarf/debug_info.zig");
const rdi_format = @import("../../../../src/emit/rdi/format.zig");

const debug_source =
    \\file @0 "src/foo.c"
    \\debug_type 1 base "long" 8 signed
    \\debug_type 2 pointer 0
    \\func @work(%a: i64, %b: i64) -> i64 {
    \\debug_function 1 loc 0:9:6 prototyped
    \\debug_scope 1 in 0 loc 0:13:3
    \\debug_variable "a" 1 loc 0:9:16 parameter 1 %pa
    \\debug_variable "b" 1 loc 0:9:24 parameter 2 %pb
    \\debug_variable "slot" 1 loc 0:10:8 %slot
    \\debug_variable "sum" 1 loc 0:13:10 in 1 %sum
    \\entry:
    \\  %pa = alloca.i64, align 8, loc 0:10:3
    \\  %pb = alloca.i64, align 8, loc 0:10:3
    \\  %slot = alloca.i64, align 8, loc 0:10:3
    \\  %sum = alloca.i64, align 8, loc 0:10:3
    \\  store.i64 %pa, %a, align 8, loc 0:10:3
    \\  store.i64 %pb, %b, align 8, loc 0:10:3
    \\  store.i64 %slot, %a, align 8, loc 0:11:3
    \\  %v = load.i64 %slot, align 8, loc 0:12:3
    \\  %s = add.i64 %v, %b, loc 0:13:5 scope 1
    \\  store.i64 %sum, %s, align 8, loc 0:13:10 scope 1
    \\  ret %s, loc 0:14:3
    \\}
    \\func @leaf(%x: i64) -> i64 {
    \\debug_function 1 loc 0:19:6 prototyped
    \\debug_variable "x" 1 loc 0:19:16 parameter 1 %px
    \\debug_variable "one" 1 loc 0:20:8 %slot
    \\entry:
    \\  %px = alloca.i64, align 8, loc 0:20:3
    \\  %slot = alloca.i64, align 8, loc 0:20:3
    \\  store.i64 %px, %x, align 8, loc 0:20:3
    \\  %one = const.i64 1, loc 0:20:3
    \\  store.i64 %slot, %one, align 8, loc 0:20:8
    \\  %r = add.i64 %x, %one, loc 0:21:3
    \\  ret %r, loc 0:22:3
    \\}
    \\func @caller(%x: ptr) -> ptr {
    \\debug_function 2 loc 0:29:7 prototyped
    \\debug_variable "x" 2 loc 0:29:20 parameter 1 %px
    \\entry:
    \\  %px = alloca.ptr, align 8, loc 0:30:3
    \\  store.ptr %px, %x, align 8, loc 0:30:3
    \\  ret %x, loc 0:30:3
    \\}
    \\
;

fn readU16(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn readU32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn readU64(bytes: []const u8, offset: usize) u64 {
    return std.mem.readInt(u64, bytes[offset..][0..8], .little);
}

fn sectionSlice(bytes: []const u8, kind: rdi_format.SectionKind) []const u8 {
    const table_off: usize = @intCast(readU32(bytes, 12));
    const count = readU32(bytes, 16);
    const index = @backingInt(kind);
    if (index >= count) return &.{};
    const entry = table_off + @as(usize, index) * rdi_format.section_entry_size;
    const off: usize = @intCast(readU64(bytes, entry + 8));
    const size: usize = @intCast(readU64(bytes, entry + 24));
    if (size == 0) return &.{};
    return bytes[off..][0..size];
}

fn sectionEntry(bytes: []const u8, kind: rdi_format.SectionKind) struct {
    encoding: u32,
    pad: u32,
    off: u64,
    encoded_size: u64,
    unpacked_size: u64,
} {
    const table_off: usize = @intCast(readU32(bytes, 12));
    const entry = table_off + @as(usize, @backingInt(kind)) * rdi_format.section_entry_size;
    return .{
        .encoding = readU32(bytes, entry + 0),
        .pad = readU32(bytes, entry + 4),
        .off = readU64(bytes, entry + 8),
        .encoded_size = readU64(bytes, entry + 16),
        .unpacked_size = readU64(bytes, entry + 24),
    };
}

fn stringAt(bytes: []const u8, index: u32) []const u8 {
    const table = sectionSlice(bytes, .string_table);
    const data = sectionSlice(bytes, .string_data);
    const count = table.len / 4;
    if (index >= count or count <= 1) return "";
    const start: usize = readU32(table, @as(usize, index) * 4);
    const end: usize = if (index + 1 < count)
        readU32(table, @as(usize, index + 1) * 4)
    else
        data.len;
    const opl = @min(end, data.len);
    const off = @min(start, opl);
    return data[off..opl];
}

fn findStringIndex(bytes: []const u8, needle: []const u8) ?u32 {
    const table = sectionSlice(bytes, .string_table);
    const count = table.len / 4;
    for (1..count) |index| {
        if (std.mem.eql(u8, stringAt(bytes, @intCast(index)), needle)) return @intCast(index);
    }
    return null;
}

fn freeCompiled(alloc: std.mem.Allocator, compiled: codegen.CompiledModule) void {
    alloc.free(compiled.text);
    alloc.free(compiled.functions);
    alloc.free(compiled.relocs);
    alloc.free(compiled.data);
    alloc.free(compiled.globals);
    alloc.free(compiled.traps);
    if (compiled.debug_lines.len > 0) alloc.free(compiled.debug_lines);
    if (compiled.source_files.len > 0) {
        for (compiled.source_files) |path| alloc.free(path);
        alloc.free(compiled.source_files);
    }
    debug_info.freeDebug(alloc, &compiled.debug);
}

const BinarySectionView = struct {
    name: []const u8,
    flags: u32,
    voff_first: u64,
    voff_opl: u64,
    foff_first: u64,
    foff_opl: u64,
};

fn binarySectionAt(bytes: []const u8, index: usize) BinarySectionView {
    const data = sectionSlice(bytes, .binary_sections);
    const base = index * rdi_format.sizes.binary_section;
    return .{
        .name = stringAt(bytes, readU32(data, base + 0)),
        .flags = readU32(data, base + 4),
        .voff_first = readU64(data, base + 8),
        .voff_opl = readU64(data, base + 16),
        .foff_first = readU64(data, base + 24),
        .foff_opl = readU64(data, base + 32),
    };
}

const SymbolView = struct {
    name: []const u8,
    symbol_flags: u8,
    container_flags: u8,
    location: u64,
    container_idx: u32,
    type_idx: u32,
    root_scope_idx: u32,
    link_name: []const u8,
};

fn symbolAt(bytes: []const u8, kind: rdi_format.SectionKind, index: usize) SymbolView {
    const data = sectionSlice(bytes, kind);
    const base = index * rdi_format.sizes.symbol;
    return .{
        .name = stringAt(bytes, readU32(data, base + 0)),
        .symbol_flags = data[base + 4],
        .container_flags = data[base + 5],
        .location = readU64(data, base + 8),
        .container_idx = readU32(data, base + 16),
        .type_idx = readU32(data, base + 20),
        .root_scope_idx = readU32(data, base + 24),
        .link_name = stringAt(bytes, readU32(data, base + 28)),
    };
}

const TypeView = struct {
    kind: u16,
    flags: u16,
    byte_size: u32,
    field0: u32,
    field1: u32,
    field2: u32,
};

fn typeAt(bytes: []const u8, index: usize) TypeView {
    const data = sectionSlice(bytes, .type_nodes);
    const base = index * rdi_format.sizes.type_node;
    return .{
        .kind = readU16(data, base + 0),
        .flags = readU16(data, base + 2),
        .byte_size = readU32(data, base + 4),
        .field0 = readU32(data, base + 8),
        .field1 = readU32(data, base + 12),
        .field2 = readU32(data, base + 16),
    };
}

fn nameMapLookup(bytes: []const u8, kind: rdi_format.NameMapKind, name: []const u8) ?u32 {
    const maps = sectionSlice(bytes, .name_maps);
    const map_base = @as(usize, @backingInt(kind)) * rdi_format.sizes.name_map;
    const bucket_base = readU32(maps, map_base + 0);
    const node_base = readU32(maps, map_base + 4);
    const bucket_count = readU32(maps, map_base + 8);
    if (bucket_count == 0) return null;

    const buckets = sectionSlice(bytes, .name_map_buckets);
    const nodes = sectionSlice(bytes, .name_map_nodes);
    const bucket_index: u32 = @intCast(rdi_format.hash(name) % bucket_count);
    const bucket_pos = @as(usize, bucket_base + bucket_index) * rdi_format.sizes.name_map_bucket;
    const first_node = readU32(buckets, bucket_pos + 0);
    const node_count = readU32(buckets, bucket_pos + 4);
    const runs = sectionSlice(bytes, .index_runs);
    for (0..node_count) |offset| {
        const node_pos = @as(usize, node_base + first_node + @as(u32, @intCast(offset))) *
            rdi_format.sizes.name_map_node;
        const string_idx = readU32(nodes, node_pos + 0);
        if (!std.mem.eql(u8, stringAt(bytes, string_idx), name)) continue;
        const match_count = readU32(nodes, node_pos + 4);
        const match = readU32(nodes, node_pos + 8);
        if (match_count == 1) return match;
        if (match_count == 0) return null;
        return readU32(runs, @as(usize, match) * 4);
    }
    return null;
}

test "x86-64 RDI header, section table and determinism" {
    const alloc = std.testing.allocator;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, debug_source);

    const first = try object.emitRdiBytes(alloc, module, .{});
    defer alloc.free(first);
    const second = try object.emitRdiBytes(alloc, module, .{});
    defer alloc.free(second);

    try std.testing.expectEqualSlices(u8, first, second);
    try std.testing.expectEqualStrings("raddbg\x00\x00", first[0..8]);
    try std.testing.expectEqual(rdi_format.magic, readU64(first, 0));
    try std.testing.expectEqual(rdi_format.encoding_version, readU32(first, 8));
    try std.testing.expectEqual(rdi_format.section_table_off, readU32(first, 12));
    try std.testing.expectEqual(@as(u32, rdi_format.section_count), readU32(first, 16));
    try std.testing.expect(first.len >= rdi_format.section_table_off +
        rdi_format.section_count * rdi_format.section_entry_size);

    var previous_end: usize = 0;
    for (0..rdi_format.section_count) |index| {
        const kind: rdi_format.SectionKind = @fromBackingInt(@intCast(index));
        const entry = sectionEntry(first, kind);
        try std.testing.expectEqual(@as(u32, 0), entry.encoding);
        try std.testing.expectEqual(@as(u32, 0), entry.pad);
        try std.testing.expectEqual(entry.encoded_size, entry.unpacked_size);
        if (entry.unpacked_size == 0) {
            try std.testing.expectEqual(@as(u64, 0), entry.off);
            continue;
        }
        const off: usize = @intCast(entry.off);
        const size: usize = @intCast(entry.unpacked_size);
        try std.testing.expectEqual(@as(usize, 0), off % rdi_format.section_align);
        try std.testing.expect(off >= rdi_format.section_table_off +
            rdi_format.section_count * rdi_format.section_entry_size);
        try std.testing.expect(off + size <= first.len);
        if (previous_end != 0) {
            try std.testing.expect(off >= previous_end);
            try std.testing.expect(off - previous_end < rdi_format.section_align);
        }
        previous_end = off + size;
    }

    const required = [_]rdi_format.SectionKind{
        .top_level_info,
        .string_data,
        .string_table,
        .binary_sections,
        .file_path_nodes,
        .source_files,
        .line_tables,
        .line_info_voffs,
        .line_info_lines,
        .line_info_columns,
        .source_line_maps,
        .source_line_map_numbers,
        .source_line_map_ranges,
        .source_line_map_voffs,
        .units,
        .unit_vmap,
        .namespaces,
        .type_nodes,
        .scopes,
        .scope_voff_data,
        .scope_vmap,
        .procedures,
        .local_variables,
        .name_maps,
        .name_map_buckets,
        .name_map_nodes,
    };
    for (required) |kind| {
        try std.testing.expect(sectionSlice(first, kind).len > 0);
    }
}

test "x86-64 RDI top level, strings, sections, paths, sources and unit" {
    const alloc = std.testing.allocator;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, debug_source);
    const compiled = try codegen.compileModule(alloc, module, .{ .debug_info = true });
    defer freeCompiled(alloc, compiled);

    const bytes = try object.emitRdiFromCompiled(alloc, &compiled);
    defer alloc.free(bytes);

    const top = sectionSlice(bytes, .top_level_info);
    try std.testing.expectEqual(@as(usize, rdi_format.sizes.top_level_info), top.len);
    try std.testing.expectEqual(rdi_format.arch_x64, readU32(top, 0));
    try std.testing.expectEqualStrings("src/foo.c", stringAt(bytes, readU32(top, 4)));
    try std.testing.expectEqual(@as(u64, compiled.text.len), readU64(top, 16));
    try std.testing.expectEqualStrings("INGOT 0.1.0", stringAt(bytes, readU32(top, 40)));
    for (top[24..40]) |byte| {
        try std.testing.expectEqual(@as(u8, 0), byte);
    }
    try std.testing.expect(readU64(top, 8) != 0);

    const table = sectionSlice(bytes, .string_table);
    const string_count = table.len / 4;
    try std.testing.expect(string_count > 1);
    var seen = std.StringHashMap(void).init(alloc);
    defer seen.deinit();
    for (1..string_count) |index| {
        const value = stringAt(bytes, @intCast(index));
        try std.testing.expect(value.len > 0);
        try std.testing.expect(!seen.contains(value));
        try seen.put(value, {});
    }
    for ([_][]const u8{ "INGOT 0.1.0", "src/foo.c", "Void", "long", "work", "leaf", "caller" }) |needle| {
        try std.testing.expect(findStringIndex(bytes, needle) != null);
    }

    const binary = sectionSlice(bytes, .binary_sections);
    try std.testing.expectEqual(@as(usize, 4), binary.len / rdi_format.sizes.binary_section);
    const nil_section = binarySectionAt(bytes, 0);
    try std.testing.expectEqual(@as(u32, 0), nil_section.flags);
    const text_section = binarySectionAt(bytes, 1);
    try std.testing.expectEqualStrings(".text", text_section.name);
    try std.testing.expectEqual(
        rdi_format.BinarySectionFlag.read | rdi_format.BinarySectionFlag.execute,
        text_section.flags,
    );
    try std.testing.expectEqual(@as(u64, 0), text_section.voff_first);
    try std.testing.expectEqual(@as(u64, compiled.text.len), text_section.voff_opl);
    try std.testing.expectEqual(@as(u64, compiled.text.len), text_section.foff_opl);
    const data_section = binarySectionAt(bytes, 2);
    try std.testing.expectEqualStrings(".data", data_section.name);
    try std.testing.expectEqual(
        rdi_format.BinarySectionFlag.read | rdi_format.BinarySectionFlag.write,
        data_section.flags,
    );
    try std.testing.expectEqual(@as(u64, compiled.data.len), data_section.voff_opl);
    const traps_section = binarySectionAt(bytes, 3);
    try std.testing.expectEqualStrings(".ingot_traps", traps_section.name);
    try std.testing.expectEqual(rdi_format.BinarySectionFlag.read, traps_section.flags);
    try std.testing.expectEqual(@as(u64, compiled.traps.len * 20), traps_section.voff_opl);

    const paths = sectionSlice(bytes, .file_path_nodes);
    try std.testing.expectEqual(@as(usize, 3), paths.len / rdi_format.sizes.file_path_node);
    try std.testing.expectEqualStrings("<nil>", stringAt(bytes, readU32(paths, 0)));
    try std.testing.expectEqualStrings("src", stringAt(bytes, readU32(paths, 20)));
    try std.testing.expectEqual(@as(u32, 0), readU32(paths, 24));
    try std.testing.expectEqual(@as(u32, 2), readU32(paths, 28));
    try std.testing.expectEqualStrings("foo.c", stringAt(bytes, readU32(paths, 40)));
    try std.testing.expectEqual(@as(u32, 1), readU32(paths, 44));
    try std.testing.expectEqual(@as(u32, 1), readU32(paths, 56));

    const sources = sectionSlice(bytes, .source_files);
    try std.testing.expectEqual(@as(usize, 2), sources.len / rdi_format.sizes.source_file);
    try std.testing.expectEqual(@as(u32, 2), readU32(sources, 20 + 0));
    try std.testing.expectEqualStrings("src/foo.c", stringAt(bytes, readU32(sources, 20 + 4)));
    try std.testing.expectEqual(@as(u32, 1), readU32(sources, 20 + 8));
    try std.testing.expectEqual(@as(u32, 0), readU32(sources, 20 + 12));
    try std.testing.expectEqual(@as(u32, 0), readU32(sources, 20 + 16));

    const units = sectionSlice(bytes, .units);
    try std.testing.expectEqual(@as(usize, 2), units.len / rdi_format.sizes.unit);
    const unit = units[64..128];
    try std.testing.expectEqualStrings("src/foo.c", stringAt(bytes, readU32(unit, 0)));
    try std.testing.expectEqualStrings("INGOT 0.1.0", stringAt(bytes, readU32(unit, 4)));
    try std.testing.expectEqual(@as(u32, 2), readU32(unit, 8));
    try std.testing.expectEqual(rdi_format.language_c, readU32(unit, 24));
    try std.testing.expectEqual(@as(u32, 1), readU32(unit, 28));
    try std.testing.expectEqual(@as(u32, 1), readU32(unit, 32));
    try std.testing.expectEqual(@as(u32, @intCast(compiled.debug.functions.len)), readU32(unit, 36));
    try std.testing.expectEqual(@as(u32, 0), readU32(unit, 44));

    const unit_vmap = sectionSlice(bytes, .unit_vmap);
    try std.testing.expectEqual(@as(usize, 2), unit_vmap.len / rdi_format.sizes.vmap_entry);
    try std.testing.expectEqual(@as(u64, 0), readU64(unit_vmap, 0));
    try std.testing.expectEqual(@as(u64, 1), readU64(unit_vmap, 8));
    try std.testing.expectEqual(@as(u64, compiled.text.len), readU64(unit_vmap, 16));
    try std.testing.expectEqual(@as(u64, 0), readU64(unit_vmap, 24));

    const namespaces = sectionSlice(bytes, .namespaces);
    try std.testing.expectEqual(@as(usize, 2), namespaces.len / rdi_format.sizes.namespace);
    try std.testing.expectEqual(@as(u32, 0), readU32(namespaces, 12));
    try std.testing.expectEqual(@as(u32, 0), readU32(namespaces, 20));
}

test "x86-64 RDI line tables encode lines, voffs and columns" {
    const alloc = std.testing.allocator;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, debug_source);
    const compiled = try codegen.compileModule(alloc, module, .{ .debug_info = true });
    defer freeCompiled(alloc, compiled);

    const bytes = try object.emitRdiFromCompiled(alloc, &compiled);
    defer alloc.free(bytes);

    const entries = try alloc.dupe(object_types.DebugLine, compiled.debug_lines);
    defer alloc.free(entries);
    std.mem.sort(object_types.DebugLine, entries, {}, struct {
        fn lessThan(_: void, a: object_types.DebugLine, b: object_types.DebugLine) bool {
            return a.offset < b.offset;
        }
    }.lessThan);
    var unique: std.ArrayList(object_types.DebugLine) = .empty;
    defer unique.deinit(alloc);
    for (entries) |entry| {
        if (unique.items.len > 0 and unique.items[unique.items.len - 1].offset == entry.offset) {
            unique.items[unique.items.len - 1] = entry;
        } else {
            try unique.append(alloc, entry);
        }
    }

    const tables = sectionSlice(bytes, .line_tables);
    try std.testing.expectEqual(@as(usize, 2), tables.len / rdi_format.sizes.line_table);
    const table = tables[20..40];
    const lines_count = readU32(table, 12);
    try std.testing.expectEqual(@as(u32, @intCast(unique.items.len + 1)), lines_count);
    try std.testing.expectEqual(@as(u32, 0), readU32(table, 0));
    try std.testing.expectEqual(@as(u32, 0), readU32(table, 4));
    try std.testing.expectEqual(@as(u32, 0), readU32(table, 8));
    try std.testing.expectEqual(lines_count, readU32(table, 16));

    const voffs = sectionSlice(bytes, .line_info_voffs);
    const lines = sectionSlice(bytes, .line_info_lines);
    const columns = sectionSlice(bytes, .line_info_columns);
    try std.testing.expectEqual(@as(usize, lines_count + 1), voffs.len / 8);
    try std.testing.expectEqual(@as(usize, lines_count), lines.len / 8);
    try std.testing.expectEqual(@as(usize, lines_count), columns.len / 4);
    for (unique.items, 0..) |entry, index| {
        try std.testing.expectEqual(@as(u64, entry.offset), readU64(voffs, index * 8));
        try std.testing.expectEqual(@as(u32, entry.file + 1), readU32(lines, index * 8));
        try std.testing.expectEqual(entry.line, readU32(lines, index * 8 + 4));
        const first = readU16(columns, index * 4);
        try std.testing.expectEqual(@as(u16, @intCast(entry.column)), first);
        try std.testing.expectEqual(@as(u16, first + 1), readU16(columns, index * 4 + 2));
    }
    const sentinel = unique.items.len;
    try std.testing.expectEqual(@as(u64, compiled.text.len), readU64(voffs, sentinel * 8));
    try std.testing.expectEqual(std.math.maxInt(u64), readU64(voffs, (sentinel + 1) * 8));
    try std.testing.expectEqual(@as(u32, 0), readU32(lines, sentinel * 8));
    try std.testing.expectEqual(@as(u32, 0), readU32(lines, sentinel * 8 + 4));
    try std.testing.expectEqual(@as(u16, 0), readU16(columns, sentinel * 4));
    try std.testing.expectEqual(@as(u16, 0), readU16(columns, sentinel * 4 + 2));
}

test "x86-64 RDI types, procedures, scopes, locals and name maps match debug metadata" {
    const alloc = std.testing.allocator;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, debug_source);
    const compiled = try codegen.compileModule(alloc, module, .{ .debug_info = true });
    defer freeCompiled(alloc, compiled);

    const bytes = try object.emitRdiFromCompiled(alloc, &compiled);
    defer alloc.free(bytes);

    const type_count = 1 + 1 + compiled.debug.types.len + compiled.debug.functions.len;
    try std.testing.expectEqual(@as(usize, type_count), sectionSlice(bytes, .type_nodes).len / rdi_format.sizes.type_node);
    const nil_type = typeAt(bytes, 0);
    try std.testing.expectEqual(@as(u16, 0), nil_type.kind);
    const void_type = typeAt(bytes, 1);
    try std.testing.expectEqual(@as(u16, @backingInt(rdi_format.TypeKind.void)), void_type.kind);
    try std.testing.expectEqualStrings("Void", stringAt(bytes, void_type.field0));
    try std.testing.expectEqual(@as(usize, 2), compiled.debug.types.len);
    const long_type = typeAt(bytes, 2);
    try std.testing.expectEqual(@as(u16, @backingInt(rdi_format.TypeKind.s64)), long_type.kind);
    try std.testing.expectEqual(@as(u32, 8), long_type.byte_size);
    try std.testing.expectEqualStrings("long", stringAt(bytes, long_type.field0));
    const pointer_type = typeAt(bytes, 3);
    try std.testing.expectEqual(@as(u16, @backingInt(rdi_format.TypeKind.ptr)), pointer_type.kind);
    try std.testing.expectEqual(@as(u32, 8), pointer_type.byte_size);
    try std.testing.expectEqual(@as(u32, 1), pointer_type.field0);

    const signatures = [_]struct {
        result: u32,
        params: []const u32,
    }{
        .{ .result = 2, .params = &.{ 2, 2 } },
        .{ .result = 2, .params = &.{2} },
        .{ .result = 3, .params = &.{3} },
    };
    const runs = sectionSlice(bytes, .index_runs);
    for (signatures, 0..) |signature, func_index| {
        const type_node = typeAt(bytes, 2 + compiled.debug.types.len + func_index);
        try std.testing.expectEqual(@as(u16, @backingInt(rdi_format.TypeKind.function)), type_node.kind);
        try std.testing.expectEqual(@as(u32, 8), type_node.byte_size);
        try std.testing.expectEqual(signature.result, type_node.field0);
        try std.testing.expectEqual(@as(u32, @intCast(signature.params.len)), type_node.field1);
        for (signature.params, 0..) |expected, param_index| {
            const run_index = @as(usize, type_node.field2) + param_index;
            try std.testing.expectEqual(expected, readU32(runs, run_index * 4));
        }
    }

    try std.testing.expectEqual(
        @as(usize, compiled.debug.functions.len + 1),
        sectionSlice(bytes, .procedures).len / rdi_format.sizes.symbol,
    );
    const scopes = sectionSlice(bytes, .scopes);
    const scope_voffs = sectionSlice(bytes, .scope_voff_data);
    const locals = sectionSlice(bytes, .local_variables);
    var local_cursor: usize = 1;
    for (compiled.debug.functions, 0..) |func, func_index| {
        const proc = symbolAt(bytes, .procedures, func_index + 1);
        try std.testing.expectEqualStrings(func.name, proc.name);
        try std.testing.expectEqualStrings(func.name, proc.link_name);
        try std.testing.expectEqual(@as(u8, 0), proc.symbol_flags);
        try std.testing.expectEqual(@as(u64, @backingInt(rdi_format.LocationKind.module_off)) << 56, proc.location & 0xff00000000000000);
        try std.testing.expectEqual(@as(u64, func.offset), proc.location & 0x00ffffffffffffff);
        try std.testing.expectEqual(@as(u32, @intCast(2 + compiled.debug.types.len + func_index)), proc.type_idx);
        try std.testing.expectEqual(@as(u32, @intCast(func_index + 1)), proc.root_scope_idx);

        const scope_base = (func_index + 1) * rdi_format.sizes.scope;
        try std.testing.expectEqual(@as(u32, @intCast(func_index + 1)), readU32(scopes, scope_base + 0));
        try std.testing.expectEqual(@as(u32, 0), readU32(scopes, scope_base + 4));
        try std.testing.expectEqual(@as(u32, @intCast(1 + func_index * 2)), readU32(scopes, scope_base + 16));
        try std.testing.expectEqual(@as(u32, @intCast(3 + func_index * 2)), readU32(scopes, scope_base + 20));
        const range_first = readU32(scopes, scope_base + 16);
        const range_opl = readU32(scopes, scope_base + 20);
        try std.testing.expectEqual(@as(usize, 2), range_opl - range_first);
        try std.testing.expectEqual(@as(u64, func.offset), readU64(scope_voffs, range_first * 8));
        try std.testing.expectEqual(@as(u64, func.offset + func.size), readU64(scope_voffs, (range_first + 1) * 8));

        const local_first = readU32(scopes, scope_base + 24);
        const local_count = readU32(scopes, scope_base + 28);
        try std.testing.expectEqual(@as(u32, @intCast(local_cursor)), local_first);
        local_cursor += @as(usize, local_count);
        try std.testing.expectEqual(@as(u32, @intCast(func.variables.len)), local_count);
        for (func.variables, 0..) |variable, local_index| {
            const symbol = symbolAt(bytes, .local_variables, @as(usize, local_first) + local_index);
            const flags: u8 = if (variable.parameter != 0) rdi_format.symbol_flag_is_param else 0;
            try std.testing.expectEqualStrings(variable.name, symbol.name);
            try std.testing.expectEqual(flags, symbol.symbol_flags);
            try std.testing.expectEqual(@as(u8, @backingInt(rdi_format.ContainerKind.scope)), symbol.container_flags);
            try std.testing.expectEqual(@as(u32, @intCast(func_index + 1)), symbol.container_idx);
            try std.testing.expectEqual(@as(u32, 0), symbol.root_scope_idx);
            try std.testing.expectEqual(variable.type + 1, symbol.type_idx);
        }
    }
    try std.testing.expectEqual(@as(usize, 8), local_cursor);
    try std.testing.expectEqual(@as(usize, local_cursor), locals.len / rdi_format.sizes.symbol);

    const scope_vmap = sectionSlice(bytes, .scope_vmap);
    try std.testing.expectEqual(
        @as(usize, compiled.debug.functions.len * 2),
        scope_vmap.len / rdi_format.sizes.vmap_entry,
    );

    try std.testing.expectEqual(@as(?u32, 1), nameMapLookup(bytes, .procedures, "work"));
    try std.testing.expectEqual(@as(?u32, 2), nameMapLookup(bytes, .procedures, "leaf"));
    try std.testing.expectEqual(@as(?u32, 1), nameMapLookup(bytes, .link_name_procedures, "work"));
    try std.testing.expectEqual(@as(?u32, 1), nameMapLookup(bytes, .normal_source_paths, "src/foo.c"));
    try std.testing.expectEqual(@as(?u32, 1), nameMapLookup(bytes, .units, "src/foo.c"));
    try std.testing.expect(nameMapLookup(bytes, .types, "Void") != null);
    try std.testing.expectEqual(@as(?u32, 2), nameMapLookup(bytes, .types, "long"));
    try std.testing.expect(nameMapLookup(bytes, .types, "S64") == null);
    try std.testing.expect(nameMapLookup(bytes, .types, "Ptr") == null);
}

test "RDI path tree shares directories across source files" {
    const alloc = std.testing.allocator;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const source =
        \\file @0 "src/a.c"
        \\file @1 "src/sub/b.c"
        \\func @a(%x: i64) -> i64 {
        \\entry:
        \\  ret %x, loc 0:2:3
        \\}
        \\func @b(%y: i64) -> i64 {
        \\entry:
        \\  ret %y, loc 1:5:7
        \\}
        \\
    ;
    const module = try text.parseModule(alloc, &ctx, source);
    const bytes = try object.emitRdiBytes(alloc, module, .{});
    defer alloc.free(bytes);

    const paths = sectionSlice(bytes, .file_path_nodes);
    try std.testing.expectEqual(@as(usize, 5), paths.len / rdi_format.sizes.file_path_node);
    try std.testing.expectEqualStrings("src", stringAt(bytes, readU32(paths, 20)));
    try std.testing.expectEqual(@as(u32, 0), readU32(paths, 24));
    try std.testing.expectEqual(@as(u32, 2), readU32(paths, 28));
    try std.testing.expectEqual(@as(u32, 0), readU32(paths, 32));
    try std.testing.expectEqualStrings("a.c", stringAt(bytes, readU32(paths, 40)));
    try std.testing.expectEqual(@as(u32, 1), readU32(paths, 44));
    try std.testing.expectEqual(@as(u32, 0), readU32(paths, 48));
    try std.testing.expectEqual(@as(u32, 3), readU32(paths, 52));
    try std.testing.expectEqualStrings("sub", stringAt(bytes, readU32(paths, 60)));
    try std.testing.expectEqual(@as(u32, 1), readU32(paths, 64));
    try std.testing.expectEqual(@as(u32, 4), readU32(paths, 68));
    try std.testing.expectEqual(@as(u32, 0), readU32(paths, 72));
    try std.testing.expectEqualStrings("b.c", stringAt(bytes, readU32(paths, 80)));
    try std.testing.expectEqual(@as(u32, 3), readU32(paths, 84));
    try std.testing.expectEqual(@as(u32, 2), readU32(paths, 96));

    const sources = sectionSlice(bytes, .source_files);
    try std.testing.expectEqual(@as(u32, 2), readU32(sources, 20 + 0));
    try std.testing.expectEqual(@as(u32, 4), readU32(sources, 40 + 0));
    try std.testing.expectEqualStrings("src/a.c", stringAt(bytes, readU32(sources, 20 + 4)));
    try std.testing.expectEqualStrings("src/sub/b.c", stringAt(bytes, readU32(sources, 40 + 4)));

    const lines = sectionSlice(bytes, .line_info_lines);
    try std.testing.expectEqual(@as(u32, 1), readU32(lines, 0));
    try std.testing.expectEqual(@as(u32, 2), readU32(lines, 4));
    try std.testing.expectEqual(@as(u32, 2), readU32(lines, 8));
    try std.testing.expectEqual(@as(u32, 5), readU32(lines, 12));
}
