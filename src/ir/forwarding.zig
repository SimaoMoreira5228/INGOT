const std = @import("std");
const ir = @import("mod.zig");

const Value = ir.Value;

pub const Forwarding = struct {
    targets: std.ArrayList(?*Value) = .empty,
    count: usize = 0,

    pub fn deinit(self: *Forwarding, alloc: std.mem.Allocator) void {
        self.targets.deinit(alloc);
        self.* = undefined;
    }

    pub fn put(self: *Forwarding, alloc: std.mem.Allocator, old: *Value, new: *Value) !void {
        const target = self.resolve(new);
        if (target == old) return;

        if (old.id >= self.targets.items.len) {
            const grown = old.id + 1 - self.targets.items.len;
            try self.targets.appendNTimes(alloc, null, grown);
        }
        if (self.targets.items[old.id] == null) self.count += 1;
        self.targets.items[old.id] = target;
    }

    pub fn get(self: *const Forwarding, value: *const Value) ?*Value {
        if (value.id >= self.targets.items.len) return null;
        return self.targets.items[value.id];
    }

    pub fn contains(self: *const Forwarding, value: *const Value) bool {
        return self.get(value) != null;
    }

    pub fn resolve(self: *const Forwarding, value: *Value) *Value {
        var found = value;
        while (self.get(found)) |next| found = next;
        return found;
    }

    pub fn resolveSlots(self: *const Forwarding, slots: []*Value) void {
        for (slots) |*slot| slot.* = self.resolve(slot.*);
    }

    pub fn resolveArgs(self: *const Forwarding, args: []?*Value) void {
        for (args) |*slot| {
            if (slot.*) |value| slot.* = self.resolve(value);
        }
    }

    pub fn apply(self: *const Forwarding, func: *ir.Function) void {
        if (self.count == 0) return;

        for (func.values.items) |value| {
            self.resolveSlots(value.operands);
            self.resolveSlots(@constCast(value.frame_state));

            var edges = value.edges();
            while (edges.next()) |edge| self.resolveArgs(edge.args);
        }
    }

    pub fn clear(self: *Forwarding) void {
        @memset(self.targets.items, null);
        self.count = 0;
    }
};
