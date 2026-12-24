const std = @import("std");
const ir = @import("../ir/mod.zig");

const Block = ir.Block;
const Function = ir.Function;

pub const Dominators = struct {
    alloc: std.mem.Allocator,
    idom: []u32,
    order: []u32,
    entry_id: u32,

    pub const none: u32 = std.math.maxInt(u32);

    pub fn compute(alloc: std.mem.Allocator, func: *Function) !Dominators {
        const entry = func.entry orelse return error.MissingEntry;
        const count: usize = @intCast(func.next_block_id);
        const entry_id: u32 = entry.id;

        const visited = try alloc.alloc(bool, count);
        defer alloc.free(visited);
        @memset(visited, false);

        var postorder: std.ArrayList(u32) = .empty;
        defer postorder.deinit(alloc);

        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(alloc);

        visited[entry_id] = true;
        try stack.append(alloc, .{ .block = entry, .edge_index = 0 });

        while (stack.items.len != 0) {
            const top = &stack.items[stack.items.len - 1];
            const successor = successorAt(top.block, top.edge_index);
            if (top.edge_index < 2) {
                top.edge_index += 1;
            }

            if (successor) |block| {
                if (!visited[block.id]) {
                    visited[block.id] = true;
                    try stack.append(alloc, .{ .block = block, .edge_index = 0 });
                }
                continue;
            }

            const frame = stack.pop().?;
            try postorder.append(alloc, frame.block.id);
        }

        const order = try alloc.alloc(u32, postorder.items.len);
        errdefer alloc.free(order);
        for (postorder.items, 0..) |block_id, index| {
            order[postorder.items.len - 1 - index] = block_id;
        }

        const blocks_by_id = try alloc.alloc(?*Block, count);
        defer alloc.free(blocks_by_id);
        @memset(blocks_by_id, null);
        for (func.blocks.items) |block| {
            if (block.id < count) {
                blocks_by_id[block.id] = block;
            }
        }

        const rpo_index = try alloc.alloc(u32, count);
        defer alloc.free(rpo_index);
        @memset(rpo_index, none);
        for (order, 0..) |block_id, index| {
            rpo_index[block_id] = @intCast(index);
        }

        var preds = try alloc.alloc(std.ArrayList(u32), count);
        defer {
            for (preds) |*list| list.deinit(alloc);
            alloc.free(preds);
        }
        for (preds) |*list| {
            list.* = .empty;
        }

        for (order) |block_id| {
            const block = blocks_by_id[block_id] orelse continue;
            for (0..2) |edge_index| {
                const successor = successorAt(block, @intCast(edge_index)) orelse continue;
                try preds[successor.id].append(alloc, block_id);
            }
        }

        const idom = try alloc.alloc(u32, count);
        errdefer alloc.free(idom);
        @memset(idom, none);
        idom[entry_id] = entry_id;

        var changed = true;
        while (changed) {
            changed = false;
            for (order) |block_id| {
                if (block_id == entry_id) continue;

                var new_idom: u32 = none;
                for (preds[block_id].items) |pred_id| {
                    if (idom[pred_id] == none) continue;
                    if (new_idom == none) {
                        new_idom = pred_id;
                    } else {
                        new_idom = intersect(new_idom, pred_id, idom, rpo_index);
                    }
                }

                if (new_idom == none) continue;
                if (idom[block_id] == new_idom) continue;
                idom[block_id] = new_idom;
                changed = true;
            }
        }

        return .{
            .alloc = alloc,
            .idom = idom,
            .order = order,
            .entry_id = entry_id,
        };
    }

    pub fn deinit(self: *Dominators) void {
        self.alloc.free(self.idom);
        self.alloc.free(self.order);
        self.* = undefined;
    }

    pub fn isReachable(self: *const Dominators, block: *const Block) bool {
        return self.dominatesId(block.id, block.id);
    }

    pub fn immediateDominatorId(self: *const Dominators, block: *const Block) ?u32 {
        if (!self.isReachable(block)) return null;
        return self.idom[block.id];
    }

    pub fn dominates(self: *const Dominators, a: *const Block, b: *const Block) bool {
        return self.dominatesId(a.id, b.id);
    }

    pub fn dominatesId(self: *const Dominators, a: u32, b: u32) bool {
        if (a >= self.idom.len or b >= self.idom.len) return false;
        if (self.idom[a] == none or self.idom[b] == none) return false;

        var current = b;
        while (true) {
            if (current == a) return true;
            if (current == self.entry_id) return false;
            const parent = self.idom[current];
            if (parent == current or parent == none) return false;
            current = parent;
        }
    }
};

const Frame = struct {
    block: *Block,
    edge_index: u8,
};

fn successorAt(block: *const Block, edge_index: u8) ?*Block {
    const terminator = block.last orelse return null;
    switch (terminator.extra) {
        .br => |edge| {
            if (edge_index != 0) return null;
            return edge.block;
        },
        .brif => |info| {
            return switch (edge_index) {
                0 => info.then_edge.block,
                1 => info.else_edge.block,
                else => null,
            };
        },
        else => return null,
    }
}

fn intersect(a: u32, b: u32, idom: []const u32, rpo_index: []const u32) u32 {
    var x = a;
    var y = b;
    while (x != y) {
        while (rpo_index[x] > rpo_index[y]) {
            x = idom[x];
        }
        while (rpo_index[y] > rpo_index[x]) {
            y = idom[y];
        }
    }
    return x;
}
