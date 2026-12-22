const std = @import("std");
const object_types = @import("object_types.zig");
const rdi_format = @import("rdi_format.zig");
const rdi_names = @import("rdi_names.zig");

const CompiledModule = object_types.CompiledModule;
const DebugLine = object_types.DebugLine;
const DebugLocation = object_types.DebugLocation;
const DebugType = object_types.DebugType;
const SectionKind = rdi_format.SectionKind;
const Writer = rdi_format.Writer;
const IndexedName = rdi_names.IndexedName;
const VMapRange = rdi_format.VMapRange;

pub const Sections = struct {
    bufs: [rdi_format.section_count]std.ArrayList(u8),

    pub fn init() Sections {
        var sections: Sections = undefined;
        for (&sections.bufs) |*buf| buf.* = .empty;
        return sections;
    }

    pub fn writer(self: *Sections, alloc: std.mem.Allocator, kind: SectionKind) Writer {
        return .{
            .alloc = alloc,
            .list = &self.bufs[@backingInt(kind)],
        };
    }

    pub fn slice(self: *const Sections, kind: SectionKind) []const u8 {
        return self.bufs[@backingInt(kind)].items;
    }
};

const LineFileEntry = struct {
    line: u32,
    offset: u32,
};

fn debugLineLessThan(_: void, a: DebugLine, b: DebugLine) bool {
    if (a.offset != b.offset) return a.offset < b.offset;
    if (a.file != b.file) return a.file < b.file;
    if (a.line != b.line) return a.line < b.line;
    return a.column < b.column;
}

fn lineFileLessThan(_: void, a: LineFileEntry, b: LineFileEntry) bool {
    if (a.line != b.line) return a.line < b.line;
    return a.offset < b.offset;
}

const Builder = struct {
    arena: std.mem.Allocator,
    compiled: *const CompiledModule,
    exe_name: ?[]const u8,
    sections: Sections,
    strings: rdi_names.StringInterner,
    path_tree: rdi_names.PathTree,
    lines: []const DebugLine = &.{},
    source_nodes: []u32 = &.{},
    normalized_paths: [][]const u8 = &.{},
    source_line_map_idx: []u32 = &.{},
    type_nodes_written: u32 = 0,
    index_runs: std.ArrayList(u32) = .empty,
    type_entries: std.ArrayList(IndexedName) = .empty,
    procedure_entries: std.ArrayList(IndexedName) = .empty,
    path_entries: std.ArrayList(IndexedName) = .empty,
    unit_entries: std.ArrayList(IndexedName) = .empty,
    scope_ranges: std.ArrayList(VMapRange) = .empty,

    fn init(
        arena: std.mem.Allocator,
        compiled: *const CompiledModule,
        exe_name: ?[]const u8,
    ) !Builder {
        const strings = try rdi_names.StringInterner.init(arena);
        const path_tree = try rdi_names.PathTree.init(arena);
        return .{
            .arena = arena,
            .compiled = compiled,
            .exe_name = exe_name,
            .sections = Sections.init(),
            .strings = strings,
            .path_tree = path_tree,
        };
    }

    fn sectionWriter(self: *Builder, kind: SectionKind) Writer {
        return self.sections.writer(self.arena, kind);
    }

    fn exeName(self: *const Builder) []const u8 {
        if (self.exe_name) |name| {
            if (name.len != 0) return name;
        }
        if (self.compiled.source_files.len != 0 and self.compiled.source_files[0].len != 0) {
            return self.compiled.source_files[0];
        }
        return "ingot";
    }

    fn unitName(self: *const Builder) []const u8 {
        if (self.compiled.source_files.len != 0 and self.compiled.source_files[0].len != 0) {
            return self.compiled.source_files[0];
        }
        return self.exeName();
    }

    fn debugTypeIndex(self: *const Builder, index: ?u32) ?u32 {
        const value = index orelse return null;
        if (value >= self.compiled.debug.types.len) return null;
        return value + 2;
    }

    fn run(self: *Builder) !void {
        try self.prepareLines();
        try self.buildPathTree();
        try self.buildLineTables();
        try self.buildSourceLineMaps();
        try self.writeSourceFiles();
        try self.buildTypes();
        try self.buildSymbols();
        try self.buildUnit();
        try self.buildNameMaps();
        try self.writeIndexRuns();
        try self.writeBinarySections();
        try self.writeTopLevelInfo();
        try self.writeEmptyTables();
        try self.writeStrings();
    }

    fn prepareLines(self: *Builder) !void {
        var collected: std.ArrayList(DebugLine) = .empty;
        for (self.compiled.debug_lines) |line| {
            if (line.file >= self.compiled.source_files.len) continue;
            try collected.append(self.arena, line);
        }
        std.mem.sort(DebugLine, collected.items, {}, debugLineLessThan);
        var unique: std.ArrayList(DebugLine) = .empty;
        for (collected.items) |line| {
            if (unique.items.len > 0 and unique.items[unique.items.len - 1].offset == line.offset) {
                unique.items[unique.items.len - 1] = line;
            } else {
                try unique.append(self.arena, line);
            }
        }
        self.lines = try unique.toOwnedSlice(self.arena);
    }

    fn buildPathTree(self: *Builder) !void {
        const files = self.compiled.source_files;
        self.source_nodes = try self.arena.alloc(u32, files.len);
        self.normalized_paths = try self.arena.alloc([]const u8, files.len);
        for (files, 0..) |path, index| {
            const node = try self.path_tree.insert(path);
            self.source_nodes[index] = node;
            if (node != 0) {
                if (index >= std.math.maxInt(u32)) return error.OutputTooLarge;
                self.path_tree.nodes.items[node].source_file_idx = @intCast(index + 1);
            }
            const normalized = try rdi_names.normalizePath(self.arena, path);
            self.normalized_paths[index] = normalized;
            if (normalized.len != 0) {
                if (index >= std.math.maxInt(u32)) return error.OutputTooLarge;
                try self.path_entries.append(self.arena, .{
                    .name = normalized,
                    .idx = @intCast(index + 1),
                });
            }
        }

        var writer = self.sectionWriter(.file_path_nodes);
        for (self.path_tree.nodes.items) |node| {
            try writer.writeU32(try self.strings.intern(node.name));
            try writer.writeU32(node.parent);
            try writer.writeU32(node.first_child);
            try writer.writeU32(node.next_sibling);
            try writer.writeU32(node.source_file_idx);
        }
    }

    fn writeColumn(writer: *Writer, column: u32) !void {
        if (column == 0) {
            try writer.writeU16(0);
            try writer.writeU16(0);
            return;
        }
        if (column >= std.math.maxInt(u16)) {
            try writer.writeU16(std.math.maxInt(u16));
            try writer.writeU16(std.math.maxInt(u16));
            return;
        }
        const first: u16 = @intCast(column);
        try writer.writeU16(first);
        try writer.writeU16(first + 1);
    }

    fn buildLineTables(self: *Builder) !void {
        var table_writer = self.sectionWriter(.line_tables);
        try table_writer.zeros(rdi_format.sizes.line_table);

        if (self.lines.len == 0) {
            try table_writer.zeros(rdi_format.sizes.line_table);
            return;
        }
        if (self.lines.len >= std.math.maxInt(u32)) return error.OutputTooLarge;
        const lines_count: u32 = @intCast(self.lines.len + 1);
        const last_offset: u64 = self.lines[self.lines.len - 1].offset;
        const sentinel_voff = @max(@as(u64, self.compiled.text.len), last_offset);

        var voff_writer = self.sectionWriter(.line_info_voffs);
        var line_writer = self.sectionWriter(.line_info_lines);
        var column_writer = self.sectionWriter(.line_info_columns);

        for (self.lines) |line| {
            const file_idx = std.math.add(u32, line.file, 1) catch return error.OutputTooLarge;
            try voff_writer.writeU64(line.offset);
            try line_writer.writeU32(file_idx);
            try line_writer.writeU32(line.line);
            try writeColumn(&column_writer, line.column);
        }
        try voff_writer.writeU64(sentinel_voff);
        try voff_writer.writeU64(std.math.maxInt(u64));
        try line_writer.writeU32(0);
        try line_writer.writeU32(0);
        try writeColumn(&column_writer, 0);

        try table_writer.writeU32(0);
        try table_writer.writeU32(0);
        try table_writer.writeU32(0);
        try table_writer.writeU32(lines_count);
        try table_writer.writeU32(lines_count);
    }

    fn buildSourceLineMaps(self: *Builder) !void {
        const files = self.compiled.source_files;
        self.source_line_map_idx = try self.arena.alloc(u32, files.len);
        @memset(self.source_line_map_idx, 0);

        var map_writer = self.sectionWriter(.source_line_maps);
        try map_writer.zeros(rdi_format.sizes.source_line_map);
        var num_writer = self.sectionWriter(.source_line_map_numbers);
        var range_writer = self.sectionWriter(.source_line_map_ranges);
        var voff_writer = self.sectionWriter(.source_line_map_voffs);

        var map_count: u32 = 0;
        var num_count: u32 = 0;
        var range_count: u32 = 0;
        var voff_count: u32 = 0;
        for (files, 0..) |_, file_index| {
            var entries: std.ArrayList(LineFileEntry) = .empty;
            for (self.lines) |line| {
                if (line.file != file_index) continue;
                try entries.append(self.arena, .{ .line = line.line, .offset = line.offset });
            }
            if (entries.items.len == 0) continue;
            std.mem.sort(LineFileEntry, entries.items, {}, lineFileLessThan);

            const map_index = std.math.add(u32, map_count, 1) catch return error.OutputTooLarge;
            map_count = map_index;
            const base_num = num_count;
            const base_range = range_count;
            const base_voff = voff_count;
            var line_count: u32 = 0;
            var local_voff: u32 = 0;
            var index: usize = 0;
            while (index < entries.items.len) {
                const line_num = entries.items[index].line;
                try num_writer.writeU32(line_num);
                try range_writer.writeU32(local_voff);
                var last_offset: ?u32 = null;
                while (index < entries.items.len and entries.items[index].line == line_num) : (index += 1) {
                    const offset = entries.items[index].offset;
                    if (last_offset) |previous| {
                        if (previous == offset) continue;
                    }
                    try voff_writer.writeU64(offset);
                    local_voff = std.math.add(u32, local_voff, 1) catch return error.OutputTooLarge;
                    last_offset = offset;
                }
                line_count = std.math.add(u32, line_count, 1) catch return error.OutputTooLarge;
            }
            try range_writer.writeU32(local_voff);
            num_count = std.math.add(u32, num_count, line_count) catch return error.OutputTooLarge;
            range_count = std.math.add(u32, range_count, line_count) catch return error.OutputTooLarge;
            range_count = std.math.add(u32, range_count, 1) catch return error.OutputTooLarge;
            voff_count = std.math.add(u32, voff_count, local_voff) catch return error.OutputTooLarge;

            try map_writer.writeU32(line_count);
            try map_writer.writeU32(local_voff);
            try map_writer.writeU32(base_num);
            try map_writer.writeU32(base_range);
            try map_writer.writeU32(base_voff);
            self.source_line_map_idx[file_index] = map_index;
        }
    }

    fn writeSourceFiles(self: *Builder) !void {
        var writer = self.sectionWriter(.source_files);
        try writer.zeros(rdi_format.sizes.source_file);
        for (self.compiled.source_files, 0..) |_, index| {
            try writer.writeU32(self.source_nodes[index]);
            try writer.writeU32(try self.strings.intern(self.normalized_paths[index]));
            try writer.writeU32(self.source_line_map_idx[index]);
            try writer.writeU32(0);
            try writer.writeU32(0);
        }
    }

    fn nextTypeIndex(self: *Builder) !u32 {
        if (self.type_nodes_written == std.math.maxInt(u32)) return error.OutputTooLarge;
        const index = self.type_nodes_written;
        self.type_nodes_written += 1;
        return index;
    }

    fn writeBuiltinType(
        self: *Builder,
        kind: rdi_format.TypeKind,
        byte_size: u32,
    ) !void {
        const index = try self.nextTypeIndex();
        const name = rdi_format.typeKindName(kind);
        var writer = self.sectionWriter(.type_nodes);
        try writer.writeU16(@backingInt(kind));
        try writer.writeU16(0);
        try writer.writeU32(byte_size);
        try writer.writeU32(try self.strings.intern(name));
        try writer.writeU32(0);
        try writer.writeU32(0);
        try self.type_entries.append(self.arena, .{ .name = name, .idx = index });
    }

    fn writeAliasType(self: *Builder, ty: DebugType) !void {
        const index = try self.nextTypeIndex();
        var writer = self.sectionWriter(.type_nodes);
        try writer.writeU16(@backingInt(rdi_format.TypeKind.alias));
        try writer.writeU16(0);
        try writer.writeU32(ty.byte_size);
        try writer.writeU32(try self.strings.intern(ty.name));
        try writer.writeU32(1);
        try writer.writeU32(0);
        if (ty.name.len != 0) {
            try self.type_entries.append(self.arena, .{ .name = ty.name, .idx = index });
        }
    }

    fn writePointerType(self: *Builder, byte_size: u32) !void {
        _ = try self.nextTypeIndex();
        var writer = self.sectionWriter(.type_nodes);
        try writer.writeU16(@backingInt(rdi_format.TypeKind.ptr));
        try writer.writeU16(0);
        try writer.writeU32(byte_size);
        try writer.writeU32(1);
        try writer.writeU32(0);
        try writer.writeU32(0);
    }

    fn buildTypes(self: *Builder) !void {
        const type_count = self.compiled.debug.types.len;
        const function_count = self.compiled.debug.functions.len;
        if (type_count > std.math.maxInt(u32) - 2) return error.OutputTooLarge;
        if (function_count > std.math.maxInt(u32) - type_count - 2) return error.OutputTooLarge;

        var writer = self.sectionWriter(.type_nodes);
        try writer.zeros(rdi_format.sizes.type_node);
        self.type_nodes_written = 1;

        try self.writeBuiltinType(.void, 0);
        for (self.compiled.debug.types) |ty| {
            switch (ty.kind) {
                .signed_int => {
                    if (rdi_format.signedTypeKind(ty.byte_size)) |kind| {
                        try self.writeBuiltinType(kind, ty.byte_size);
                    } else {
                        try self.writeAliasType(ty);
                    }
                },
                .float => {
                    if (rdi_format.floatTypeKind(ty.byte_size, ty.name)) |kind| {
                        try self.writeBuiltinType(kind, ty.byte_size);
                    } else {
                        try self.writeAliasType(ty);
                    }
                },
                .pointer => try self.writePointerType(ty.byte_size),
            }
        }

        for (self.compiled.debug.functions) |func| {
            if (func.params.len > std.math.maxInt(u32)) return error.OutputTooLarge;
            const param_count: u32 = @intCast(func.params.len);
            var param_run_first: u32 = 0;
            if (param_count != 0) {
                if (self.index_runs.items.len > std.math.maxInt(u32) - func.params.len) {
                    return error.OutputTooLarge;
                }
                param_run_first = @intCast(self.index_runs.items.len);
                for (func.params) |param| {
                    const param_type = self.debugTypeIndex(param.type_index) orelse 1;
                    try self.index_runs.append(self.arena, param_type);
                }
            }
            const return_type = self.debugTypeIndex(func.ret_type_index) orelse 1;
            _ = try self.nextTypeIndex();
            var func_writer = self.sectionWriter(.type_nodes);
            try func_writer.writeU16(@backingInt(rdi_format.TypeKind.function));
            try func_writer.writeU16(0);
            try func_writer.writeU32(8);
            try func_writer.writeU32(return_type);
            try func_writer.writeU32(param_count);
            try func_writer.writeU32(param_run_first);
        }
    }

    fn writeSignedConst(writer: *Writer, value: i64) !void {
        if (value >= -0x80 and value <= 0x7f) {
            try writer.writeU8(@backingInt(rdi_format.EvalOp.const_u8));
            try writer.writeU8(@truncate(@as(u64, @bitCast(value))));
            try writer.writeU8(@backingInt(rdi_format.EvalOp.trunc_signed));
            try writer.writeU8(8);
        } else if (value >= -0x8000 and value <= 0x7fff) {
            try writer.writeU8(@backingInt(rdi_format.EvalOp.const_u16));
            try writer.writeU16(@truncate(@as(u64, @bitCast(value))));
            try writer.writeU8(@backingInt(rdi_format.EvalOp.trunc_signed));
            try writer.writeU8(16);
        } else if (value >= -0x80000000 and value <= 0x7fffffff) {
            try writer.writeU8(@backingInt(rdi_format.EvalOp.const_u32));
            try writer.writeU32(@truncate(@as(u64, @bitCast(value))));
            try writer.writeU8(@backingInt(rdi_format.EvalOp.trunc_signed));
            try writer.writeU8(32);
        } else {
            try writer.writeU8(@backingInt(rdi_format.EvalOp.const_u64));
            try writer.writeU64(@bitCast(value));
        }
    }

    fn encodeLocation(self: *Builder, location: DebugLocation) !u64 {
        return switch (location) {
            .none => 0,
            .reg => |reg| blk: {
                const code = rdi_format.x64RegCodeFromDwarf(reg) orelse break :blk 0;
                break :blk rdi_format.locationValReg(code);
            },
            .frame_offset => |offset| blk: {
                const byte_offset = self.sections.slice(.locations_bytecode_data).len;
                if (byte_offset > rdi_format.location_off_mask) return error.OutputTooLarge;
                var writer = self.sectionWriter(.locations_bytecode_data);
                try writer.writeU8(@backingInt(rdi_format.EvalOp.push_cfa));
                try writeSignedConst(&writer, offset);
                try writer.writeU8(@backingInt(rdi_format.EvalOp.add));
                try writer.writeU16(@backingInt(rdi_format.EvalTypeGroup.signed));
                try writer.writeU8(@backingInt(rdi_format.EvalOp.stop));
                break :blk rdi_format.locationBytecode(.addr_bytecode_stream, @intCast(byte_offset));
            },
        };
    }

    fn writeLocalSymbol(
        self: *Builder,
        name: []const u8,
        type_idx: u32,
        is_param: bool,
        location: u64,
        scope_idx: u32,
    ) !void {
        var writer = self.sectionWriter(.local_variables);
        try writer.writeU32(try self.strings.intern(name));
        try writer.writeU8(if (is_param) rdi_format.symbol_flag_is_param else 0);
        try writer.writeU8(@backingInt(rdi_format.ContainerKind.scope));
        try writer.writeU16(0);
        try writer.writeU64(location);
        try writer.writeU32(scope_idx);
        try writer.writeU32(type_idx);
        try writer.writeU32(0);
        try writer.writeU32(0);
    }

    fn buildSymbols(self: *Builder) !void {
        const functions = self.compiled.debug.functions;
        if (functions.len > (std.math.maxInt(u32) - 1) / 2) return error.OutputTooLarge;

        var proc_writer = self.sectionWriter(.procedures);
        try proc_writer.zeros(rdi_format.sizes.symbol);
        var scope_writer = self.sectionWriter(.scopes);
        try scope_writer.zeros(rdi_format.sizes.scope);
        var scope_voff_writer = self.sectionWriter(.scope_voff_data);
        try scope_voff_writer.writeU64(0);
        var local_writer = self.sectionWriter(.local_variables);
        try local_writer.zeros(rdi_format.sizes.symbol);

        var locals_written: u32 = 0;
        for (functions, 0..) |func, index| {
            if (index >= std.math.maxInt(u32)) return error.OutputTooLarge;
            const proc_idx: u32 = @intCast(index + 1);
            const local_first = std.math.add(u32, locals_written, 1) catch return error.OutputTooLarge;

            for (func.params) |param| {
                const name = param.name orelse continue;
                if (name.len == 0) continue;
                const type_idx = self.debugTypeIndex(param.type_index) orelse 0;
                const location = try self.encodeLocation(param.location);
                try self.writeLocalSymbol(name, type_idx, true, location, proc_idx);
                locals_written = std.math.add(u32, locals_written, 1) catch return error.OutputTooLarge;
            }
            for (func.locals) |local| {
                if (local.name.len == 0) continue;
                const type_idx = self.debugTypeIndex(local.type_index) orelse 0;
                const location = try self.encodeLocation(local.location);
                try self.writeLocalSymbol(local.name, type_idx, false, location, proc_idx);
                locals_written = std.math.add(u32, locals_written, 1) catch return error.OutputTooLarge;
            }
            const local_count = locals_written - (local_first - 1);

            const range_first = std.math.add(u32, @intCast(index * 2), 1) catch return error.OutputTooLarge;
            const range_opl = std.math.add(u32, range_first, 2) catch return error.OutputTooLarge;
            try scope_writer.writeU32(proc_idx);
            try scope_writer.writeU32(0);
            try scope_writer.writeU32(0);
            try scope_writer.writeU32(0);
            try scope_writer.writeU32(range_first);
            try scope_writer.writeU32(range_opl);
            try scope_writer.writeU32(local_first);
            try scope_writer.writeU32(local_count);
            try scope_writer.writeU32(0);

            const start: u64 = func.offset;
            const end = start + @as(u64, func.size);
            try scope_voff_writer.writeU64(start);
            try scope_voff_writer.writeU64(end);
            if (end > start) {
                try self.scope_ranges.append(self.arena, .{
                    .start = start,
                    .end = end,
                    .idx = proc_idx,
                });
            }

            const name_idx = try self.strings.intern(func.name);
            try proc_writer.writeU32(name_idx);
            try proc_writer.writeU8(0);
            try proc_writer.writeU8(0);
            try proc_writer.writeU16(0);
            try proc_writer.writeU64(rdi_format.locationVoff(func.offset));
            try proc_writer.writeU32(0);
            try proc_writer.writeU32(try self.functionTypeIndex(index));
            try proc_writer.writeU32(proc_idx);
            try proc_writer.writeU32(name_idx);
            if (func.name.len != 0) {
                try self.procedure_entries.append(self.arena, .{
                    .name = func.name,
                    .idx = proc_idx,
                });
            }
        }

        var vmap_writer = self.sectionWriter(.scope_vmap);
        try rdi_format.writeVMap(self.arena, self.scope_ranges.items, &vmap_writer);
    }

    fn functionTypeIndex(self: *const Builder, function_index: usize) !u32 {
        const base = std.math.add(usize, self.compiled.debug.types.len, 2) catch return error.OutputTooLarge;
        const index = std.math.add(usize, base, function_index) catch return error.OutputTooLarge;
        if (index > std.math.maxInt(u32)) return error.OutputTooLarge;
        return @intCast(index);
    }

    fn buildUnit(self: *Builder) !void {
        const function_count = self.compiled.debug.functions.len;
        if (function_count > std.math.maxInt(u32)) return error.OutputTooLarge;

        var unit_writer = self.sectionWriter(.units);
        try unit_writer.zeros(rdi_format.sizes.unit);
        try unit_writer.writeU32(try self.strings.intern(self.unitName()));
        try unit_writer.writeU32(try self.strings.intern("INGOT 0.1.0"));
        try unit_writer.writeU32(if (self.source_nodes.len > 0) self.source_nodes[0] else 0);
        try unit_writer.writeU32(0);
        try unit_writer.writeU32(0);
        try unit_writer.writeU32(0);
        try unit_writer.writeU32(rdi_format.language_c);
        try unit_writer.writeU32(1);
        try unit_writer.writeU32(1);
        try unit_writer.writeU32(@intCast(function_count));
        try unit_writer.writeU32(1);
        try unit_writer.writeU32(0);
        try unit_writer.writeU32(1);
        try unit_writer.writeU32(0);
        try unit_writer.writeU32(1);
        try unit_writer.writeU32(0);

        if (self.compiled.text.len != 0) {
            const range = [_]VMapRange{.{
                .start = 0,
                .end = @intCast(self.compiled.text.len),
                .idx = 1,
            }};
            var vmap_writer = self.sectionWriter(.unit_vmap);
            try rdi_format.writeVMap(self.arena, &range, &vmap_writer);
        }

        var namespace_writer = self.sectionWriter(.namespaces);
        try namespace_writer.zeros(rdi_format.sizes.namespace);
        try namespace_writer.writeU32(0);
        try namespace_writer.writeU8(0);
        try namespace_writer.writeU8(0);
        try namespace_writer.writeU16(0);
        try namespace_writer.writeU32(0);

        const name = self.unitName();
        if (name.len != 0) {
            try self.unit_entries.append(self.arena, .{ .name = name, .idx = 1 });
        }
    }

    fn buildNameMaps(self: *Builder) !void {
        var map_writer = self.sectionWriter(.name_maps);
        var buckets_writer = self.sectionWriter(.name_map_buckets);
        var nodes_writer = self.sectionWriter(.name_map_nodes);
        try rdi_names.writeNameMaps(
            self.arena,
            &self.strings,
            &self.index_runs,
            self.procedure_entries.items,
            self.type_entries.items,
            self.path_entries.items,
            self.unit_entries.items,
            &map_writer,
            &buckets_writer,
            &nodes_writer,
        );
    }

    fn writeIndexRuns(self: *Builder) !void {
        var writer = self.sectionWriter(.index_runs);
        for (self.index_runs.items) |value| {
            try writer.writeU32(value);
        }
    }

    fn writeBinarySection(
        self: *Builder,
        name: []const u8,
        flags: u32,
        size: u64,
    ) !void {
        var writer = self.sectionWriter(.binary_sections);
        try writer.writeU32(try self.strings.intern(name));
        try writer.writeU32(flags);
        try writer.writeU64(0);
        try writer.writeU64(size);
        try writer.writeU64(0);
        try writer.writeU64(size);
    }

    fn trapsBytes(self: *const Builder) !u64 {
        return std.math.mul(u64, @intCast(self.compiled.traps.len), 24) catch return error.OutputTooLarge;
    }

    fn writeBinarySections(self: *Builder) !void {
        var writer = self.sectionWriter(.binary_sections);
        try writer.zeros(rdi_format.sizes.binary_section);
        const text_len: u64 = @intCast(self.compiled.text.len);
        const data_len: u64 = @intCast(self.compiled.data.len);
        const trap_len = try self.trapsBytes();
        try self.writeBinarySection(
            ".text",
            rdi_format.BinarySectionFlag.read | rdi_format.BinarySectionFlag.execute,
            text_len,
        );
        try self.writeBinarySection(
            ".data",
            rdi_format.BinarySectionFlag.read | rdi_format.BinarySectionFlag.write,
            data_len,
        );
        try self.writeBinarySection(
            ".ingot_traps",
            rdi_format.BinarySectionFlag.read,
            trap_len,
        );
    }

    fn writeTopLevelInfo(self: *Builder) !void {
        const text_len: u64 = @intCast(self.compiled.text.len);
        const data_len: u64 = @intCast(self.compiled.data.len);
        const trap_len = try self.trapsBytes();
        const voff_max = @max(text_len, @max(data_len, trap_len));
        const exe_hash = if (self.compiled.text.len != 0) rdi_format.hash(self.compiled.text) else 0;

        var writer = self.sectionWriter(.top_level_info);
        try writer.writeU32(rdi_format.arch_x64);
        try writer.writeU32(try self.strings.intern(self.exeName()));
        try writer.writeU64(exe_hash);
        try writer.writeU64(voff_max);
        try writer.zeros(16);
        try writer.writeU32(try self.strings.intern("INGOT 0.1.0"));
        try writer.zeros(4);
    }

    fn writeEmptyTables(self: *Builder) !void {
        var writer = self.sectionWriter(.udts);
        try writer.zeros(rdi_format.sizes.udt);
        writer = self.sectionWriter(.members);
        try writer.zeros(rdi_format.sizes.member);
        writer = self.sectionWriter(.enum_members);
        try writer.zeros(rdi_format.sizes.enum_member);
        writer = self.sectionWriter(.inline_sites);
        try writer.zeros(rdi_format.sizes.inline_site);
        writer = self.sectionWriter(.global_variables);
        try writer.zeros(rdi_format.sizes.symbol);
        writer = self.sectionWriter(.thread_variables);
        try writer.zeros(rdi_format.sizes.symbol);
        writer = self.sectionWriter(.constants);
        try writer.zeros(rdi_format.sizes.symbol);
        writer = self.sectionWriter(.md5_checksums);
        try writer.zeros(rdi_format.sizes.md5);
        writer = self.sectionWriter(.sha1_checksums);
        try writer.zeros(rdi_format.sizes.sha1);
        writer = self.sectionWriter(.sha256_checksums);
        try writer.zeros(rdi_format.sizes.sha256);
        writer = self.sectionWriter(.timestamps);
        try writer.zeros(rdi_format.sizes.timestamp);
    }

    fn writeStrings(self: *Builder) !void {
        var data_writer = self.sectionWriter(.string_data);
        try data_writer.bytes(self.strings.data.items);
        var table_writer = self.sectionWriter(.string_table);
        for (self.strings.offsets.items) |offset| {
            try table_writer.writeU32(offset);
        }
    }
};

pub fn build(
    arena: std.mem.Allocator,
    compiled: *const CompiledModule,
    exe_name: ?[]const u8,
) !Sections {
    var builder = try Builder.init(arena, compiled, exe_name);
    try builder.run();
    return builder.sections;
}
