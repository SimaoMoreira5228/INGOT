const std = @import("std");
const ir = @import("../ir/mod.zig");

const ambiguous_symbol = std.math.maxInt(u32);

pub const Effects = struct {
    reads_memory: bool = false,
    writes_memory: bool = false,
    may_trap: bool = false,
    may_allocate: bool = false,
    may_collect: bool = false,
    unknown_call: bool = false,
    may_return: bool = false,

    pub fn merge(self: Effects, other: Effects) Effects {
        return .{
            .reads_memory = self.reads_memory or other.reads_memory,
            .writes_memory = self.writes_memory or other.writes_memory,
            .may_trap = self.may_trap or other.may_trap,
            .may_allocate = self.may_allocate or other.may_allocate,
            .may_collect = self.may_collect or other.may_collect,
            .unknown_call = self.unknown_call or other.unknown_call,
            .may_return = self.may_return or other.may_return,
        };
    }

    pub fn unknown() Effects {
        return .{
            .reads_memory = true,
            .writes_memory = true,
            .may_trap = true,
            .may_allocate = true,
            .may_collect = true,
            .unknown_call = true,
            .may_return = true,
        };
    }

    pub fn isPure(self: Effects) bool {
        return !self.reads_memory and !self.writes_memory and !self.may_trap and
            !self.may_allocate and !self.may_collect and !self.unknown_call;
    }
};

pub const Entry = struct {
    function: *const ir.Function,
    module_index: u32,
    name: []const u8,
    linkage: ir.Linkage,
    visibility: ir.Visibility,
    address_taken: bool = false,
    bodyless: bool = false,
    local_effects: Effects = .{},
    effects: Effects = .{},
    direct_callees: []const *const ir.Function = &.{},
    unresolved_calls: u32 = 0,
    instructions: u32 = 0,
    blocks: u32 = 0,
    calls: u32 = 0,
    scc: u32 = 0,
};

pub const Index = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    entries: []Entry,
    by_function: std.AutoHashMapUnmanaged(*const ir.Function, u32) = .empty,
    by_symbol: std.StringHashMapUnmanaged(u32) = .empty,

    pub fn build(gpa: std.mem.Allocator, modules: []const *ir.Module) !Index {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();

        var total: usize = 0;
        for (modules) |module| total = std.math.add(usize, total, module.functions.items.len) catch return error.OutOfMemory;
        const entries = try arena.alloc(Entry, total);

        var by_function: std.AutoHashMapUnmanaged(*const ir.Function, u32) = .empty;
        var by_symbol: std.StringHashMapUnmanaged(u32) = .empty;

        var next: usize = 0;
        for (modules, 0..) |module, module_index| {
            for (module.functions.items) |func| {
                const index: u32 = @intCast(next);
                entries[next] = .{
                    .function = func,
                    .module_index = @intCast(module_index),
                    .name = func.name,
                    .linkage = func.linkage,
                    .visibility = func.visibility,
                };
                try by_function.put(arena, func, index);
                const slot = try by_symbol.getOrPut(arena, func.name);
                if (slot.found_existing) {
                    slot.value_ptr.* = ambiguous_symbol;
                } else {
                    slot.value_ptr.* = index;
                }
                next += 1;
            }
        }

        for (entries) |*entry| {
            try scanEntry(arena, entry, entries, &by_function, &by_symbol);
        }
        markAddressTaken(entries, modules, &by_symbol);

        const adjacency = try arena.alloc(std.ArrayList(u32), entries.len);
        const reverse = try arena.alloc(std.ArrayList(u32), entries.len);
        for (adjacency) |*list| list.* = .empty;
        for (reverse) |*list| list.* = .empty;
        for (entries, 0..) |entry, caller_index| {
            for (entry.direct_callees) |callee| {
                const callee_index = by_function.get(callee) orelse continue;
                try adjacency[caller_index].append(arena, callee_index);
                try reverse[callee_index].append(arena, @intCast(caller_index));
            }
        }

        const components = try computeComponents(arena, adjacency, reverse);
        for (entries, 0..) |*entry, index| entry.scc = components[index];

        try resolveEffects(entries, &by_function, components);

        return .{
            .gpa = gpa,
            .arena = arena_state,
            .entries = entries,
            .by_function = by_function,
            .by_symbol = by_symbol,
        };
    }

    pub fn deinit(self: *Index) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn find(self: *const Index, func: *const ir.Function) ?*const Entry {
        const index = self.by_function.get(func) orelse return null;
        return &self.entries[index];
    }

    pub fn findSymbol(self: *const Index, name: []const u8) ?*const Entry {
        const index = symbolIndex(&self.by_symbol, name) orelse return null;
        return &self.entries[index];
    }

    pub fn effects(self: *const Index, func: *const ir.Function) ?Effects {
        const entry = self.find(func) orelse return null;
        return entry.effects;
    }
};

fn symbolIndex(by_symbol: *const std.StringHashMapUnmanaged(u32), name: []const u8) ?u32 {
    const index = by_symbol.get(name) orelse return null;
    if (index == ambiguous_symbol) return null;
    return index;
}

fn appendUnique(list: *std.ArrayList(*const ir.Function), arena: std.mem.Allocator, target: *const ir.Function) !void {
    for (list.items) |existing| {
        if (existing == target) return;
    }
    try list.append(arena, target);
}

fn scanEntry(
    arena: std.mem.Allocator,
    entry: *Entry,
    entries: []const Entry,
    by_function: *const std.AutoHashMapUnmanaged(*const ir.Function, u32),
    by_symbol: *const std.StringHashMapUnmanaged(u32),
) !void {
    const func = entry.function;
    entry.blocks = std.math.cast(u32, func.blocks.items.len) orelse std.math.maxInt(u32);
    var callees: std.ArrayList(*const ir.Function) = .empty;
    var effects = Effects{};

    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            entry.instructions +|= 1;
            switch (value.op) {
                .load, .atomic_load => effects.reads_memory = true,
                .store, .atomic_store => effects.writes_memory = true,
                .gc_load_ref => {
                    effects.reads_memory = true;
                    effects.may_collect = true;
                },
                .gc_store_ref => {
                    effects.writes_memory = true;
                    effects.may_collect = true;
                },
                .safepoint_poll => {
                    effects.reads_memory = true;
                    effects.writes_memory = true;
                    effects.may_collect = true;
                },
                .atomic_rmw, .atomic_cmpxchg => {
                    effects.reads_memory = true;
                    effects.writes_memory = true;
                },
                .alloca, .va_area => effects.may_allocate = true,
                .va_start => effects.writes_memory = true,
                .va_arg => effects.reads_memory = true,
                .stack_save, .stack_restore => effects.may_allocate = true,
                .trap, .check_bounds, .check_null, .add_trap_s, .add_trap_u, .sub_trap_s, .sub_trap_u, .mul_trap_s, .mul_trap_u, .udiv, .sdiv, .urem, .srem, .udiv_safe, .sdiv_safe, .urem_safe, .srem_safe => effects.may_trap = true,
                .ret => effects.may_return = true,
                .call => {
                    entry.calls +|= 1;
                    const info = switch (value.extra) {
                        .call => |call| call,
                        else => continue,
                    };
                    switch (info.callee) {
                        .function => |callee| {
                            if (by_function.contains(callee)) {
                                try appendUnique(&callees, arena, callee);
                            } else {
                                entry.unresolved_calls +|= 1;
                                effects = effects.merge(Effects.unknown());
                            }
                        },
                        .symbol => |name| {
                            if (symbolIndex(by_symbol, name)) |target| {
                                try appendUnique(&callees, arena, entries[target].function);
                            } else {
                                entry.unresolved_calls +|= 1;
                                effects = effects.merge(Effects.unknown());
                            }
                        },
                        .indirect => {
                            entry.unresolved_calls +|= 1;
                            effects = effects.merge(Effects.unknown());
                        },
                    }
                },
                else => {},
            }
        }
    }

    entry.direct_callees = try callees.toOwnedSlice(arena);
    if (func.linkage == .available or func.lazy or func.entry == null or func.blocks.items.len == 0) {
        entry.bodyless = true;
        entry.local_effects = Effects.unknown();
        entry.effects = Effects.unknown();
        return;
    }
    entry.local_effects = effects;
    entry.effects = effects;
}

fn markAddressTaken(entries: []Entry, modules: []const *ir.Module, by_symbol: *const std.StringHashMapUnmanaged(u32)) void {
    for (modules) |module| {
        for (module.globals.items) |global| {
            if (symbolIndex(by_symbol, global.name)) |index| entries[index].address_taken = true;
            for (global.relocs) |reloc| {
                if (symbolIndex(by_symbol, reloc.symbol)) |index| entries[index].address_taken = true;
            }
        }
        for (module.functions.items) |func| {
            for (func.blocks.items) |block| {
                var current = block.first;
                while (current) |value| : (current = value.next) {
                    const global = switch (value.extra) {
                        .global => |found| found,
                        else => continue,
                    };
                    if (symbolIndex(by_symbol, global.name)) |index| entries[index].address_taken = true;
                }
            }
        }
    }
}

fn computeComponents(
    arena: std.mem.Allocator,
    adjacency: []std.ArrayList(u32),
    reverse: []std.ArrayList(u32),
) ![]u32 {
    const count = adjacency.len;
    const visited = try arena.alloc(bool, count);
    @memset(visited, false);
    var order: std.ArrayList(u32) = .empty;
    const Frame = struct { node: u32, edge: usize };
    var stack: std.ArrayList(Frame) = .empty;

    for (0..count) |start_index| {
        const start: u32 = @intCast(start_index);
        if (visited[start]) continue;
        visited[start] = true;
        try stack.append(arena, .{ .node = start, .edge = 0 });
        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            const edges = adjacency[top.node].items;
            if (top.edge < edges.len) {
                const next = edges[top.edge];
                top.edge += 1;
                if (!visited[next]) {
                    visited[next] = true;
                    try stack.append(arena, .{ .node = next, .edge = 0 });
                }
            } else {
                try order.append(arena, top.node);
                _ = stack.pop();
            }
        }
    }

    const components = try arena.alloc(u32, count);
    @memset(components, ambiguous_symbol);
    var next_component: u32 = 0;
    var work: std.ArrayList(u32) = .empty;
    var order_index = order.items.len;
    while (order_index > 0) {
        order_index -= 1;
        const start = order.items[order_index];
        if (components[start] != ambiguous_symbol) continue;
        components[start] = next_component;
        try work.append(arena, start);
        while (work.pop()) |node| {
            for (reverse[node].items) |previous| {
                if (components[previous] != ambiguous_symbol) continue;
                components[previous] = next_component;
                try work.append(arena, previous);
            }
        }
        next_component += 1;
    }
    return components;
}

fn resolveEffects(
    entries: []Entry,
    by_function: *const std.AutoHashMapUnmanaged(*const ir.Function, u32),
    components: []const u32,
) !void {
    var component_count: u32 = 0;
    for (components) |component| component_count = @max(component_count, component + 1);

    var component: u32 = component_count;
    while (component > 0) {
        component -= 1;
        var combined = Effects{};
        for (entries, 0..) |entry, index| {
            if (components[index] != component) continue;
            combined = combined.merge(entry.local_effects);
            for (entry.direct_callees) |callee| {
                const callee_index = by_function.get(callee) orelse continue;
                if (components[callee_index] == component) continue;
                combined = combined.merge(entries[callee_index].effects);
            }
        }
        for (entries, 0..) |*entry, index| {
            if (components[index] == component) entry.effects = combined;
        }
    }
}
