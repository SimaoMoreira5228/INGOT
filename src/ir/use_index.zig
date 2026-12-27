const std = @import("std");
const ir = @import("mod.zig");

const Value = ir.Value;
const none = std.math.maxInt(u32);

const Use = struct {
    slot: **Value,
    next: u32,
};

const List = struct {
    first: u32 = none,
    last: u32 = none,
};

// NOTE: every value added after `build` must be passed to `add`, or `replace` misses its uses.
pub const UseIndex = struct {
    alloc: std.mem.Allocator,
    lists: std.ArrayList(List) = .empty,
    uses: std.ArrayList(Use) = .empty,
    built: bool = false,

    pub fn init(alloc: std.mem.Allocator) UseIndex {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *UseIndex) void {
        self.lists.deinit(self.alloc);
        self.uses.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn build(self: *UseIndex, func: *ir.Function) !void {
        if (self.built) return;

        self.built = true;
        try self.lists.appendNTimes(self.alloc, .{}, func.next_value_id);
        for (func.values.items) |value| try self.add(value);
    }

    pub fn add(self: *UseIndex, value: *Value) !void {
        if (!self.built) return;

        for (value.operands) |*slot| try self.addSlot(slot);
        for (@constCast(value.frame_state)) |*slot| try self.addSlot(slot);

        var edges = value.edges();
        while (edges.next()) |edge| {
            for (edge.args) |*arg| {
                if (arg.* != null) try self.addSlot(&arg.*.?);
            }
        }
    }

    pub fn addSlot(self: *UseIndex, slot: **Value) !void {
        if (!self.built) return;

        const list = try self.listOf(slot.*);
        const index: u32 = @intCast(self.uses.items.len);
        try self.uses.append(self.alloc, .{ .slot = slot, .next = list.first });
        if (list.first == none) list.last = index;
        list.first = index;
    }

    pub fn replace(self: *UseIndex, func: *ir.Function, old: *Value, new: *Value) !void {
        if (old == new) return;
        try self.build(func);
        _ = try self.listOf(new);

        const list = try self.listOf(old);
        if (list.first == none) return;

        var index = list.first;
        while (index != none) : (index = self.uses.items[index].next) {
            const slot = self.uses.items[index].slot;
            if (slot.* == old) slot.* = new;
        }

        const target = &self.lists.items[new.id];
        self.uses.items[list.last].next = target.first;
        if (target.first == none) target.last = list.last;
        target.first = list.first;
        self.lists.items[old.id] = .{};
    }

    fn listOf(self: *UseIndex, value: *const Value) !*List {
        if (value.id >= self.lists.items.len) {
            const grown = value.id + 1 - self.lists.items.len;
            try self.lists.appendNTimes(self.alloc, .{}, grown);
        }
        return &self.lists.items[value.id];
    }
};
