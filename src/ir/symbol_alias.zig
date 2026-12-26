const std = @import("std");
const ir = @import("mod.zig");

const Module = ir.Module;

// NOTE: a second symbol for a function or global the module defines, sharing its storage.
pub const SymbolAlias = struct {
    name: []const u8,
    target: []const u8,
    linkage: ir.Linkage = .exported,
    visibility: ir.Visibility = .default,
};

pub const Definition = union(enum) {
    function: *ir.Function,
    global: *ir.Global,
};

pub const Error = error{ DuplicateSymbol, InvalidSymbolAlias, OutOfMemory };

pub fn add(module: *Module, alias: SymbolAlias) Error!void {
    if (alias.name.len == 0 or alias.target.len == 0) return error.InvalidSymbolAlias;
    if (std.mem.eql(u8, alias.name, alias.target)) return error.InvalidSymbolAlias;
    if (module.symbol_aliases.contains(alias.name)) return error.DuplicateSymbol;

    const allocator = module.ctx.alloc;
    const name = try allocator.dupe(u8, alias.name);
    var copy = alias;
    copy.name = name;
    copy.target = try allocator.dupe(u8, alias.target);
    try module.symbol_aliases.put(allocator, name, copy);
}

// NOTE: the definition a name stands for, following chains of aliases.
pub fn resolve(module: *const Module, name: []const u8) ?Definition {
    var current = name;
    var steps: usize = 0;
    while (module.symbol_aliases.get(current)) |alias| : (steps += 1) {
        if (steps == module.symbol_aliases.count()) return null;
        current = alias.target;
    }
    if (module.func_map.get(current)) |func| return .{ .function = func };
    const global = module.global_map.get(current) orelse return null;
    if (global.is_extern) return null;
    return .{ .global = global };
}

pub fn verify(module: *const Module) Error!void {
    for (module.symbol_aliases.values()) |alias| {
        if (alias.linkage == .available) return error.InvalidSymbolAlias;
        if (alias.linkage == .local and alias.visibility != .default) return error.InvalidSymbolAlias;
        if (module.func_map.contains(alias.name)) return error.DuplicateSymbol;
        if (module.global_map.get(alias.name)) |global| {
            if (!global.is_extern) return error.DuplicateSymbol;
        }
        const definition = resolve(module, alias.target) orelse return error.InvalidSymbolAlias;
        switch (definition) {
            .function => |func| if (func.linkage == .available) return error.InvalidSymbolAlias,
            .global => |global| if (global.linkage == .available) return error.InvalidSymbolAlias,
        }
    }
}
