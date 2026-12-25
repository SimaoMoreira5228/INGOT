const std = @import("std");

pub const Barrier = struct {
    function: []const u8,
    flag: []const u8,
};

pub const Strategy = struct {
    name: []const u8,
    poll: ?[]const u8 = null,
    load: ?Barrier = null,
    store: ?Barrier = null,
};

pub const AddError = error{
    DuplicateGcStrategy,
    InvalidGcStrategy,
    OutOfMemory,
};

pub fn find(strategies: []const *Strategy, name: []const u8) ?*const Strategy {
    for (strategies) |strategy| {
        if (std.mem.eql(u8, strategy.name, name)) return strategy;
    }
    return null;
}

fn dupeSymbol(alloc: std.mem.Allocator, symbol: []const u8) AddError![]const u8 {
    if (symbol.len == 0) return error.InvalidGcStrategy;
    return alloc.dupe(u8, symbol);
}

fn dupeBarrier(alloc: std.mem.Allocator, barrier: ?Barrier) AddError!?Barrier {
    const hooks = barrier orelse return null;
    return .{
        .function = try dupeSymbol(alloc, hooks.function),
        .flag = try dupeSymbol(alloc, hooks.flag),
    };
}

pub fn add(
    alloc: std.mem.Allocator,
    strategies: *std.ArrayList(*Strategy),
    desc: Strategy,
) AddError!*Strategy {
    if (find(strategies.items, desc.name) != null) return error.DuplicateGcStrategy;

    const owned = try alloc.create(Strategy);
    owned.* = .{
        .name = try dupeSymbol(alloc, desc.name),
        .poll = if (desc.poll) |symbol| try dupeSymbol(alloc, symbol) else null,
        .load = try dupeBarrier(alloc, desc.load),
        .store = try dupeBarrier(alloc, desc.store),
    };
    try strategies.append(alloc, owned);
    return owned;
}
