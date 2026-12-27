const std = @import("std");
const ir = @import("mod.zig");

const Function = ir.Function;
const Module = ir.Module;

const Resolver = struct {
    gpa: std.mem.Allocator,
    module: *Module,
    queued: std.AutoHashMapUnmanaged(*Function, void) = .empty,
    queue: std.ArrayList(*Function) = .empty,

    fn deinit(self: *Resolver) void {
        self.queued.deinit(self.gpa);
        self.queue.deinit(self.gpa);
    }

    fn mark(self: *Resolver, func: *Function) !void {
        if (func.linkage == .available) return;
        if (self.queued.contains(func)) return;
        if (func.lazy) {
            const provider = self.module.body_provider orelse return error.MissingBodyProvider;
            try provider.materialize(provider.context, func);
            if (func.blocks.items.len == 0 or func.entry == null) return error.MissingBody;
            func.lazy = false;
        }
        try self.queued.put(self.gpa, func, {});
        try self.queue.append(self.gpa, func);
    }

    fn scan(self: *Resolver, func: *Function) !void {
        for (func.blocks.items) |block| {
            var next = block.first;
            while (next) |value| : (next = value.next) {
                switch (value.extra) {
                    .call => |info| switch (info.callee) {
                        .function => |callee| if (callee.module == self.module) try self.mark(callee),
                        .symbol => |name| if (self.module.findFunction(name)) |callee| try self.mark(callee),
                        .indirect => {},
                    },
                    .global => |global| {
                        if (self.module.findFunction(global.name)) |callee| try self.mark(callee);
                    },
                    else => {},
                }
            }
        }
    }

    // NOTE: marks what the roots reach, from every function `droppable` does not allow to go.
    fn run(self: *Resolver, comptime droppable: fn (*const Function) bool) !void {
        const module = self.module;
        for (module.functions.items) |func| {
            if (!droppable(func)) try self.mark(func);
        }
        for (module.globals.items) |global| {
            for (global.relocs) |reloc| {
                if (module.findFunction(reloc.symbol)) |target| try self.mark(target);
            }
        }
        for (module.symbol_aliases.values()) |alias| {
            const definition = ir.symbol_alias.resolve(module, alias.target) orelse continue;
            if (definition == .function) try self.mark(definition.function);
        }
        var index: usize = 0;
        while (index < self.queue.items.len) : (index += 1) {
            try self.scan(self.queue.items[index]);
        }
    }

    fn drop(self: *Resolver, comptime droppable: fn (*const Function) bool) void {
        const module = self.module;
        var kept: usize = 0;
        for (module.functions.items) |func| {
            if (droppable(func) and !self.queued.contains(func)) {
                _ = module.func_map.remove(func.name);
                continue;
            }
            func.id = @intCast(kept);
            module.functions.items[kept] = func;
            kept += 1;
        }
        module.functions.shrinkRetainingCapacity(kept);
    }
};

fn isLazyLocal(func: *const Function) bool {
    return func.lazy and func.linkage == .local;
}

fn isUnneededLocal(func: *const Function) bool {
    return func.linkage == .local and !func.used;
}

// NOTE: a module with bodies still to come is left alone, since they may refer to anything.
pub fn removeUnreferenced(gpa: std.mem.Allocator, module: *Module) std.mem.Allocator.Error!void {
    for (module.functions.items) |func| {
        if (func.lazy) return;
    }
    var resolver = Resolver{ .gpa = gpa, .module = module };
    defer resolver.deinit();
    resolver.run(isUnneededLocal) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingBodyProvider, error.MissingBody => unreachable,
        else => unreachable,
    };
    resolver.drop(isUnneededLocal);
}

pub fn materializeNeeded(gpa: std.mem.Allocator, module: *Module) !void {
    var has_lazy = false;
    for (module.functions.items) |func| {
        if (func.lazy) {
            has_lazy = true;
            break;
        }
    }
    if (!has_lazy) return;

    var resolver = Resolver{ .gpa = gpa, .module = module };
    defer resolver.deinit();
    try resolver.run(isLazyLocal);
    resolver.drop(isLazyLocal);
}
