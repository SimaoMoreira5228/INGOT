const std = @import("std");
const ir = @import("../../ir/mod.zig");
const object_types = @import("../types.zig");

pub const DebugLine = object_types.DebugLine;
pub const DebugInfo = object_types.DebugInfo;
pub const DebugLocation = object_types.DebugLocation;
pub const DebugFunctionLocations = object_types.DebugFunctionLocations;

pub const Recorder = struct {
    gpa: std.mem.Allocator,
    lines: ?*std.ArrayList(DebugLine) = null,
    locations: ?*DebugFunctionLocations = null,

    pub fn record(self: Recorder, offset: usize, loc: ?ir.SourceLoc) !void {
        const list = self.lines orelse return;
        const source = loc orelse return;
        if (offset > std.math.maxInt(u32)) return error.OutputTooLarge;
        const line_offset: u32 = @intCast(offset);
        if (list.items.len > 0) {
            const last = &list.items[list.items.len - 1];
            if (last.offset == line_offset) {
                last.* = .{
                    .offset = line_offset,
                    .file = source.file,
                    .line = source.line,
                    .column = source.column,
                };
                return;
            }
        }
        try list.append(self.gpa, .{
            .offset = line_offset,
            .file = source.file,
            .line = source.line,
            .column = source.column,
        });
    }
};

pub fn ownFunctionLocations(gpa: std.mem.Allocator, locations: *DebugFunctionLocations) !void {
    const values = locations.values;
    locations.values = &.{};
    if (values.len > 0) locations.values = try gpa.dupe(object_types.DebugValueLocation, values);
}

pub fn freeFunctionLocations(gpa: std.mem.Allocator, locations: []DebugFunctionLocations) void {
    for (locations) |entry| {
        if (entry.values.len > 0) gpa.free(entry.values);
    }
    gpa.free(locations);
}

test "function locations outlive their scratch arena" {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const locations = try std.testing.allocator.alloc(DebugFunctionLocations, 1);
    defer freeFunctionLocations(std.testing.allocator, locations);
    locations[0] = .{ .values = try scratch.allocator().dupe(object_types.DebugValueLocation, &.{
        .{ .value_id = 7, .location = .{ .reg = 3 } },
    }) };

    try ownFunctionLocations(std.testing.allocator, &locations[0]);
    _ = scratch.reset(.free_all);
    try std.testing.expectEqual(@as(usize, 1), locations[0].values.len);
    try std.testing.expectEqual(@as(u32, 7), locations[0].values[0].value_id);
    try std.testing.expectEqual(@as(u16, 3), locations[0].values[0].location.reg);
}

pub fn copySourceFiles(gpa: std.mem.Allocator, module: *ir.Module) ![]const []const u8 {
    if (module.source_files.items.len == 0) return &.{};
    const out = try gpa.alloc([]const u8, module.source_files.items.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |path| gpa.free(path);
        gpa.free(out);
    }
    for (module.source_files.items) |path| {
        out[built] = try gpa.dupe(u8, path);
        built += 1;
    }
    return out;
}

pub fn freeSourceFiles(gpa: std.mem.Allocator, files: []const []const u8) void {
    if (files.len == 0) return;
    for (files) |path| gpa.free(path);
    gpa.free(files);
}

pub fn freeDebug(gpa: std.mem.Allocator, debug: *const object_types.DebugInfo) void {
    const arena = debug.arena orelse return;
    arena.deinit();
    gpa.destroy(arena);
}

const TypeIndexBuilder = struct {
    arena: std.mem.Allocator,
    types: std.ArrayList(object_types.DebugType) = .empty,
    map: std.AutoHashMap(*const ir.Type, u32),

    fn indexFor(self: *TypeIndexBuilder, ty: *const ir.Type) !?u32 {
        if (ty.isVoid()) return null;
        if (self.map.get(ty)) |index| return index;
        if (ty.bits == 0 and (ty.kind == .int or ty.kind == .float)) return null;

        const kind: object_types.DebugTypeKind = switch (ty.kind) {
            .int => .signed_int,
            .float, .bf16, .x87 => .float,
            .ptr, .ref => .pointer,
            else => return null,
        };
        const byte_size: u32 = switch (ty.kind) {
            .int, .float, .bf16 => (@as(u32, ty.bits) + 7) / 8,
            .x87 => 16,
            .ptr, .ref => 8,
            else => return null,
        };
        if (byte_size == 0) return null;

        const name = switch (ty.kind) {
            .int => try std.fmt.allocPrint(self.arena, "i{d}", .{ty.bits}),
            .float, .bf16 => try std.fmt.allocPrint(self.arena, "f{d}", .{ty.bits}),
            .ptr => try self.arena.dupe(u8, "ptr"),
            .ref => try self.arena.dupe(u8, "ref"),
            .x87 => try self.arena.dupe(u8, "long double"),
            else => return null,
        };
        if (self.types.items.len > std.math.maxInt(u32)) return error.OutputTooLarge;
        const index: u32 = @intCast(self.types.items.len);
        try self.types.append(self.arena, .{
            .name = name,
            .byte_size = byte_size,
            .kind = kind,
        });
        try self.map.put(ty, index);
        return index;
    }
};

fn validLoc(loc: ?ir.SourceLoc, file_count: usize) ?ir.SourceLoc {
    const source = loc orelse return null;
    if (source.file >= file_count) return null;
    if (source.line == 0) return null;
    return source;
}

fn firstBlockLoc(block: *const ir.Block) ?ir.SourceLoc {
    var current = block.first;
    while (current) |value| : (current = value.next) {
        if (value.source_loc) |loc| return loc;
    }
    return null;
}

fn findFunctionLoc(func: *const ir.Function) ?ir.SourceLoc {
    if (func.entry) |entry| {
        if (firstBlockLoc(entry)) |loc| return loc;
    }
    for (func.blocks.items) |block| {
        if (func.entry) |entry| {
            if (block == entry) continue;
        }
        if (firstBlockLoc(block)) |loc| return loc;
    }
    return null;
}

fn findLocation(
    entries: []const object_types.DebugValueLocation,
    value_id: u32,
) object_types.DebugLocation {
    var low: usize = 0;
    var high: usize = entries.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        const entry = entries[mid];
        if (entry.value_id == value_id) return entry.location;
        if (entry.value_id < value_id) {
            low = mid + 1;
        } else {
            high = mid;
        }
    }
    return .none;
}

fn appendLocal(
    locals: *std.ArrayList(object_types.DebugLocal),
    arena: std.mem.Allocator,
    type_builder: *TypeIndexBuilder,
    value: *const ir.Value,
    fallback: ?ir.SourceLoc,
    file_count: usize,
    locations: []const object_types.DebugValueLocation,
) !void {
    const name = value.name orelse return;
    const loc = validLoc(value.source_loc, file_count) orelse fallback;
    try locals.append(arena, .{
        .name = try arena.dupe(u8, name),
        .type_index = try type_builder.indexFor(value.ty),
        .has_loc = loc != null,
        .decl_file = if (loc) |source| source.file else 0,
        .decl_line = if (loc) |source| source.line else 0,
        .decl_column = if (loc) |source| source.column else 0,
        .location = findLocation(locations, value.id),
    });
}

pub fn collect(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    functions: []const object_types.FunctionInfo,
    function_locations: []const object_types.DebugFunctionLocations,
) !object_types.DebugInfo {
    const arena_holder = try gpa.create(std.heap.ArenaAllocator);
    arena_holder.* = std.heap.ArenaAllocator.init(gpa);
    errdefer {
        arena_holder.deinit();
        gpa.destroy(arena_holder);
    }
    const arena = arena_holder.allocator();

    var type_builder = TypeIndexBuilder{
        .arena = arena,
        .map = std.AutoHashMap(*const ir.Type, u32).init(arena),
    };
    var out_functions: std.ArrayList(object_types.DebugFunction) = .empty;
    const file_count = module.source_files.items.len;

    for (module.functions.items, 0..) |func, index| {
        const info = functions[index];
        if (info.linkage == .available) continue;
        const decl = validLoc(findFunctionLoc(func), file_count);
        const ret_type_index = try type_builder.indexFor(func.ret_type);
        const locations: []const object_types.DebugValueLocation = if (index < function_locations.len)
            function_locations[index].values
        else
            &.{};

        const params = try arena.alloc(object_types.DebugParam, func.params.items.len);
        for (func.params.items, 0..) |param, param_index| {
            const name = if (param.name) |text| try arena.dupe(u8, text) else null;
            params[param_index] = .{
                .name = name,
                .type_index = try type_builder.indexFor(param.ty),
                .has_loc = decl != null,
                .decl_file = if (decl) |loc| loc.file else 0,
                .decl_line = if (decl) |loc| loc.line else 0,
                .decl_column = if (decl) |loc| loc.column else 0,
                .location = if (name != null) findLocation(locations, param.id) else .none,
            };
        }

        var locals: std.ArrayList(object_types.DebugLocal) = .empty;
        for (func.blocks.items) |block| {
            for (block.params.items) |value| {
                try appendLocal(&locals, arena, &type_builder, value, decl, file_count, locations);
            }
            var current = block.first;
            while (current) |value| : (current = value.next) {
                try appendLocal(&locals, arena, &type_builder, value, decl, file_count, locations);
            }
        }

        try out_functions.append(arena, .{
            .name = try arena.dupe(u8, func.name),
            .offset = info.offset,
            .size = info.size,
            .ret_type_index = ret_type_index,
            .has_decl = decl != null,
            .decl_file = if (decl) |loc| loc.file else 0,
            .decl_line = if (decl) |loc| loc.line else 0,
            .decl_column = if (decl) |loc| loc.column else 0,
            .params = params,
            .locals = try locals.toOwnedSlice(arena),
        });
    }

    return .{
        .arena = arena_holder,
        .types = try type_builder.types.toOwnedSlice(arena),
        .functions = out_functions.items,
    };
}
