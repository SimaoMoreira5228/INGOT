const std = @import("std");
const mir = @import("../../mir/mod.zig");
const aliasing = @import("aliasing.zig");
const ssa_alloc = @import("alloc.zig");
const ssa_flow = @import("flow.zig");
const ssa_ranges = @import("ranges.zig");

const Location = ssa_alloc.Location;
const Ranges = ssa_ranges.Ranges;
const Segment = ssa_ranges.Segment;

fn findRoot(parent: []u32, value: u32) u32 {
    var v = value;
    while (parent[v] != v) {
        parent[v] = parent[parent[v]];
        v = parent[v];
    }
    return v;
}

// NOTE: sorted and disjoint.
const Cover = struct {
    segments: std.ArrayList(Segment) = .empty,

    fn overlaps(self: *const Cover, other: []const Segment) bool {
        for (other) |segment| {
            const index = ssa_ranges.firstEndingFrom(self.segments.items, segment.start);
            if (index < self.segments.items.len and self.segments.items[index].start <= segment.end) return true;
        }
        return false;
    }

    // NOTE: `other` is sorted by start, and may overlap itself and `self`.
    fn add(self: *Cover, arena: std.mem.Allocator, other: []const Segment) !void {
        if (other.len == 0) return;

        const old_len = self.segments.items.len;
        const first = ssa_ranges.firstEndingFrom(self.segments.items, other[0].start);
        try self.segments.resize(arena, old_len + other.len);
        const all = self.segments.items;

        var mine = old_len;
        var theirs = other.len;
        var write = all.len;
        while (theirs > 0) {
            write -= 1;
            if (mine > first and all[mine - 1].start > other[theirs - 1].start) {
                mine -= 1;
                all[write] = all[mine];
                continue;
            }

            theirs -= 1;
            all[write] = other[theirs];
        }

        var kept = first;
        for (all[first + 1 ..]) |segment| {
            if (segment.start <= all[kept].end) {
                all[kept].end = @max(all[kept].end, segment.end);
                continue;
            }

            kept += 1;
            all[kept] = segment;
        }
        self.segments.items.len = kept + 1;
    }
};

const SlotGroups = struct {
    arena: std.mem.Allocator,
    parent: []u32,
    next: []u32,
    covers: []Cover,
    ranges: *const Ranges,
    scratch: std.ArrayList(Segment) = .empty,

    fn join(self: *SlotGroups, a: u32, b: u32) void {
        self.parent[b] = a;
        std.mem.swap(u32, &self.next[a], &self.next[b]);
    }

    fn cover(self: *SlotGroups, root: u32) !*Cover {
        const found = &self.covers[root];
        if (found.segments.items.len != 0) return found;

        self.scratch.clearRetainingCapacity();
        var member = root;
        while (true) {
            try self.scratch.appendSlice(self.arena, self.ranges.of(member));
            member = self.next[member];
            if (member == root) break;
        }

        std.mem.sort(Segment, self.scratch.items, {}, earlier);
        try found.add(self.arena, self.scratch.items);
        return found;
    }

    fn earlier(_: void, a: Segment, b: Segment) bool {
        return a.start < b.start;
    }

    fn coalesceEdge(self: *SlotGroups, func: *const mir.Function, locations: []const Location, edge: mir.Edge) !void {
        if (edge.target >= func.blocks.len) return;
        const params = func.blocks[edge.target].params;
        if (edge.args.len != params.len) return;

        for (edge.args, params) |arg, param| {
            if (arg >= locations.len or param >= locations.len) continue;
            if (locations[arg] != .slot or locations[param] != .slot) continue;
            if (!aliasing.sameType(func.vregs[arg].ty, func.vregs[param].ty)) continue;

            const a = findRoot(self.parent, param);
            const b = findRoot(self.parent, arg);
            if (a == b) continue;

            const kept = try self.cover(a);
            const joined = try self.cover(b);
            // NOTE: `a` stays the root, since slots are handed out in the order of the roots.
            const is_smaller = kept.segments.items.len < joined.segments.items.len;
            const larger = if (is_smaller) joined else kept;
            const smaller = if (is_smaller) kept else joined;
            if (larger.overlaps(smaller.segments.items)) continue;

            if (is_smaller) std.mem.swap(Cover, kept, joined);
            try kept.add(self.arena, joined.segments.items);
            joined.segments.clearRetainingCapacity();
            self.join(a, b);
        }
    }
};

const Slot = struct {
    cover: Cover = .{},
    vector: bool,
    owner: u32,
};

pub fn shareSlots(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    analysis: *const ssa_flow.Analysis,
    ranges: *const Ranges,
    locations: []const Location,
    representative: []mir.VReg,
) !void {
    // NOTE: stack maps name slots, so a function the collector walks keeps one slot for each value.
    if (func.gc_strategy != null) return;

    const vcount: u32 = @intCast(analysis.vcount);
    const parent = try arena.alloc(u32, vcount);
    const next = try arena.alloc(u32, vcount);
    for (parent, next, 0..) |*p, *n, v| {
        p.* = @intCast(v);
        n.* = @intCast(v);
    }

    const covers = try arena.alloc(Cover, vcount);
    @memset(covers, .{});
    var groups = SlotGroups{ .arena = arena, .parent = parent, .next = next, .covers = covers, .ranges = ranges };

    for (func.blocks) |block| {
        for (block.insts) |inst| {
            const src = aliasing.copiedSource(func.vregs, &inst) orelse continue;
            const dst = inst.dst.?;
            if (locations[dst] != .slot or locations[src] != .slot) continue;

            const a = findRoot(parent, src);
            const b = findRoot(parent, dst);
            if (a != b) groups.join(a, b);
        }
    }

    for (func.blocks) |block| {
        if (block.insts.len == 0) continue;
        const term = block.insts[block.insts.len - 1];
        switch (term.extra) {
            .edge => |edge| try groups.coalesceEdge(func, locations, edge),
            .brif => |info| {
                try groups.coalesceEdge(func, locations, info.then_edge);
                try groups.coalesceEdge(func, locations, info.else_edge);
            },
            else => {},
        }
    }

    const slot_of = try arena.alloc(u32, vcount);
    var slots: std.ArrayList(Slot) = .empty;
    for (0..vcount) |index| {
        const v: u32 = @intCast(index);
        if (locations[v] != .slot or findRoot(parent, v) != v) continue;

        const vector = func.vregs[v].ty.isWide();
        const group = try groups.cover(v);
        const chosen: u32 = for (slots.items, 0..) |*slot, position| {
            if (slot.vector == vector and !slot.cover.overlaps(group.segments.items)) break @intCast(position);
        } else blk: {
            try slots.append(arena, .{ .vector = vector, .owner = v });
            break :blk @intCast(slots.items.len - 1);
        };

        try slots.items[chosen].cover.add(arena, group.segments.items);
        slot_of[v] = chosen;
    }

    for (0..vcount) |index| {
        const v: u32 = @intCast(index);
        if (locations[v] != .slot) continue;
        representative[v] = @intCast(slots.items[slot_of[findRoot(parent, v)]].owner);
    }
}
