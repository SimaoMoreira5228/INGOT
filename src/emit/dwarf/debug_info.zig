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
                last.* = lineAt(line_offset, source);
                return;
            }
        }
        try list.append(self.gpa, lineAt(line_offset, source));
    }
};

fn lineAt(offset: u32, source: ir.SourceLoc) DebugLine {
    return .{
        .offset = offset,
        .file = source.file,
        .line = source.line,
        .column = source.column,
        .scope = source.scope,
        .prologue = source.prologue,
    };
}

pub fn ownFunctionLocations(gpa: std.mem.Allocator, locations: *DebugFunctionLocations) !void {
    const values = locations.values;
    locations.values = &.{};
    if (values.len > 0) locations.values = try gpa.dupe(DebugLocation, values);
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
    locations[0] = .{ .values = try scratch.allocator().dupe(DebugLocation, &.{.{ .frame_offset = -16 }}) };

    try ownFunctionLocations(std.testing.allocator, &locations[0]);
    _ = scratch.reset(.free_all);
    try std.testing.expectEqual(@as(usize, 1), locations[0].values.len);
    try std.testing.expectEqual(@as(i64, -16), locations[0].values[0].frame_offset);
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

fn firstLine(lines: []const DebugLine, offset: u32) usize {
    var low: usize = 0;
    var high: usize = lines.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (lines[mid].offset < offset) {
            low = mid + 1;
        } else {
            high = mid;
        }
    }
    return low;
}

fn collectScopes(
    arena: std.mem.Allocator,
    described: *const ir.debug.Function,
    lines: []const DebugLine,
    info: object_types.FunctionInfo,
) ![]const object_types.DebugScope {
    const count = described.scopes.items.len;
    if (count == 0) return &.{};
    const ranges = try arena.alloc(std.ArrayList(object_types.DebugRange), count);
    @memset(ranges, .empty);

    const limit = info.offset + info.size;
    var index = firstLine(lines, info.offset);
    while (index < lines.len and lines[index].offset < limit) : (index += 1) {
        const next = if (index + 1 < lines.len) @min(lines[index + 1].offset, limit) else limit;
        const start = lines[index].offset - info.offset;
        const end = next - info.offset;
        var scope = lines[index].scope;
        while (scope != 0 and scope <= count and end > start) {
            const list = &ranges[scope - 1];
            if (list.items.len > 0 and list.items[list.items.len - 1].end == start) {
                list.items[list.items.len - 1].end = end;
            } else {
                try list.append(arena, .{ .start = start, .end = end });
            }
            scope = described.scopes.items[scope - 1].parent;
        }
    }

    const scopes = try arena.alloc(object_types.DebugScope, count);
    for (scopes, described.scopes.items, ranges) |*scope, source, list| {
        scope.* = .{ .parent = source.parent, .ranges = list.items };
    }
    return scopes;
}

fn collectFunction(
    arena: std.mem.Allocator,
    func: *const ir.Function,
    info: object_types.FunctionInfo,
    lines: []const DebugLine,
    locations: []const DebugLocation,
) !object_types.DebugFunction {
    var out = object_types.DebugFunction{
        .name = try arena.dupe(u8, func.name),
        .offset = info.offset,
        .size = info.size,
        .external = info.linkage != .local,
    };
    const described = func.debug orelse return out;
    out.decl = .{ .file = described.loc.file, .line = described.loc.line, .column = described.loc.column };
    out.result = described.result;
    out.variadic = described.variadic;
    out.prototyped = described.prototyped;
    out.scopes = try collectScopes(arena, described, lines, info);

    const variables = try arena.alloc(object_types.DebugVariable, described.variables.items.len);
    for (variables, described.variables.items, 0..) |*variable, source, index| {
        var location: DebugLocation = if (index < locations.len) locations[index] else .none;
        if (source.storage == .symbol) location = .{ .symbol = try arena.dupe(u8, source.storage.symbol) };
        variable.* = .{
            .name = try arena.dupe(u8, source.name),
            .type = source.type,
            .file = source.loc.file,
            .line = source.loc.line,
            .column = source.loc.column,
            .scope = source.scope,
            .parameter = source.parameter,
            .location = location,
        };
    }
    out.variables = variables;
    return out;
}

const Symbol = struct {
    external: bool,
    declaration: bool,
    located: bool,
};

fn globalSymbols(arena: std.mem.Allocator, module: *const ir.Module) !std.StringHashMapUnmanaged(Symbol) {
    var symbols: std.StringHashMapUnmanaged(Symbol) = .empty;
    for (module.globals.items) |global| {
        const elsewhere = global.is_extern or global.linkage == .available;
        try symbols.put(arena, global.name, .{
            .external = global.linkage != .local,
            .declaration = elsewhere,
            // NOTE: a thread local variable needs a relocation that is not emitted here.
            .located = !elsewhere and !global.thread_local,
        });
    }
    return symbols;
}

fn collectGlobals(
    arena: std.mem.Allocator,
    module: *const ir.Module,
    symbols: *const std.StringHashMapUnmanaged(Symbol),
) ![]const object_types.DebugGlobal {
    const globals = try arena.alloc(object_types.DebugGlobal, module.debug.globals.items.len);
    for (globals, module.debug.globals.items) |*global, source| {
        // NOTE: a symbol that was removed is neither here nor elsewhere.
        const symbol = symbols.get(source.symbol) orelse
            Symbol{ .external = false, .declaration = false, .located = false };
        global.* = .{
            .name = try arena.dupe(u8, source.name),
            .type = source.type,
            .file = source.loc.file,
            .line = source.loc.line,
            .column = source.loc.column,
            .symbol = try arena.dupe(u8, source.symbol),
            .external = symbol.external,
            .declaration = symbol.declaration,
            .located = symbol.located,
        };
    }
    return globals;
}

pub fn collect(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    functions: []const object_types.FunctionInfo,
    lines: []const DebugLine,
    function_locations: []const object_types.DebugFunctionLocations,
) !object_types.DebugInfo {
    const arena_holder = try gpa.create(std.heap.ArenaAllocator);
    errdefer gpa.destroy(arena_holder);
    arena_holder.* = .init(gpa);
    errdefer arena_holder.deinit();
    const arena = arena_holder.allocator();

    const types = try arena.alloc(ir.debug.Type, module.debug.types.items.len);
    for (types, module.debug.types.items) |*ty, source| {
        ty.* = try source.dupe(arena);
    }

    const symbols = try globalSymbols(arena, module);
    var out_functions: std.ArrayList(object_types.DebugFunction) = .empty;
    for (module.functions.items, 0..) |func, index| {
        const info = functions[index];
        if (info.linkage == .available) continue;
        const locations: []const DebugLocation = if (index < function_locations.len)
            function_locations[index].values
        else
            &.{};
        const function = try collectFunction(arena, func, info, lines, locations);
        // NOTE: a symbol that was removed or that lives elsewhere has no address here.
        for (@constCast(function.variables)) |*variable| {
            if (variable.location != .symbol) continue;
            const symbol = symbols.get(variable.location.symbol);
            if (symbol == null or !symbol.?.located) variable.location = .none;
        }
        try out_functions.append(arena, function);
    }

    return .{
        .arena = arena_holder,
        .types = types,
        .functions = out_functions.items,
        .globals = try collectGlobals(arena, module, &symbols),
    };
}
