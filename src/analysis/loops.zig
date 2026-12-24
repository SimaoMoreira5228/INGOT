const std = @import("std");
const ir = @import("../ir/mod.zig");
const dominators = @import("dominators.zig");

const Block = ir.Block;
const Function = ir.Function;
const Dominators = dominators.Dominators;

pub const Loop = struct {
    header_id: u32,
    blocks: []u32,
    parent: ?u32 = null,
    depth: u32 = 0,

    pub fn contains(self: *const Loop, block_id: u32) bool {
        return loopContains(self, block_id);
    }
};

pub const Loops = struct {
    alloc: std.mem.Allocator,
    loops: []Loop,
    block_loop: []?u32,

    pub fn compute(alloc: std.mem.Allocator, func: *Function) !Loops {
        _ = func.entry orelse return error.MissingEntry;
        const count: usize = @intCast(func.next_block_id);

        var dom = try Dominators.compute(alloc, func);
        defer dom.deinit();

        const blocks_by_id = try alloc.alloc(?*Block, count);
        defer alloc.free(blocks_by_id);
        @memset(blocks_by_id, null);
        for (func.blocks.items) |block| {
            if (block.id < count) {
                blocks_by_id[block.id] = block;
            }
        }

        const preds = try alloc.alloc(std.ArrayList(u32), count);
        defer {
            for (preds) |*list| list.deinit(alloc);
            alloc.free(preds);
        }
        for (preds) |*list| list.* = .empty;

        for (dom.order) |pred_id| {
            const block = blocks_by_id[pred_id] orelse continue;
            for (0..2) |edge_index| {
                const successor = successorAt(block, @intCast(edge_index)) orelse continue;
                if (successor.id >= count) continue;
                if (!isReachable(&dom, successor)) continue;
                try preds[successor.id].append(alloc, pred_id);
            }
        }

        const header_preds = try alloc.alloc(std.ArrayList(u32), count);
        defer {
            for (header_preds) |*list| list.deinit(alloc);
            alloc.free(header_preds);
        }
        for (header_preds) |*list| list.* = .empty;

        const header_seen = try alloc.alloc(bool, count);
        defer alloc.free(header_seen);
        @memset(header_seen, false);

        var header_ids: std.ArrayList(u32) = .empty;
        defer header_ids.deinit(alloc);

        for (dom.order) |pred_id| {
            const block = blocks_by_id[pred_id] orelse continue;
            for (0..2) |edge_index| {
                const successor = successorAt(block, @intCast(edge_index)) orelse continue;
                if (successor.id >= count) continue;
                if (!isReachable(&dom, successor)) continue;
                if (!dom.dominatesId(successor.id, pred_id)) continue;
                const header_id = successor.id;
                if (!containsId(header_preds[header_id].items, pred_id)) {
                    try header_preds[header_id].append(alloc, pred_id);
                }
                if (!header_seen[header_id]) {
                    header_seen[header_id] = true;
                    try header_ids.append(alloc, header_id);
                }
            }
        }

        var loops_list: std.ArrayList(Loop) = .empty;
        errdefer {
            for (loops_list.items) |loop| alloc.free(loop.blocks);
            loops_list.deinit(alloc);
        }

        const seen = try alloc.alloc(bool, count);
        defer alloc.free(seen);

        for (header_ids.items) |header_id| {
            @memset(seen, false);
            seen[header_id] = true;

            var body: std.ArrayList(u32) = .empty;
            defer body.deinit(alloc);
            try body.append(alloc, header_id);

            var stack: std.ArrayList(u32) = .empty;
            defer stack.deinit(alloc);

            for (header_preds[header_id].items) |pred_id| {
                if (!seen[pred_id]) {
                    try stack.append(alloc, pred_id);
                }
            }

            while (stack.pop()) |block_id| {
                if (seen[block_id]) continue;
                seen[block_id] = true;
                try body.append(alloc, block_id);

                for (preds[block_id].items) |pred_id| {
                    if (!seen[pred_id]) {
                        try stack.append(alloc, pred_id);
                    }
                }
            }

            sortU32(body.items);
            const blocks = try alloc.dupe(u32, body.items);
            errdefer alloc.free(blocks);
            try loops_list.append(alloc, .{ .header_id = header_id, .blocks = blocks });
        }

        for (0..loops_list.items.len) |index| {
            const loop = &loops_list.items[index];
            var parent: ?u32 = null;
            var parent_len: usize = std.math.maxInt(usize);
            for (0..loops_list.items.len) |candidate_index| {
                if (candidate_index == index) continue;
                const candidate = &loops_list.items[candidate_index];
                if (candidate.blocks.len <= loop.blocks.len) continue;
                if (!loopContains(candidate, loop.header_id)) continue;
                var contained = true;
                for (loop.blocks) |block_id| {
                    if (!loopContains(candidate, block_id)) {
                        contained = false;
                        break;
                    }
                }
                if (!contained) continue;
                if (candidate.blocks.len < parent_len) {
                    parent_len = candidate.blocks.len;
                    parent = @intCast(candidate_index);
                }
            }
            loop.parent = parent;
        }

        for (0..loops_list.items.len) |index| {
            const loop = &loops_list.items[index];
            var depth: u32 = 0;
            var current = loop.parent;
            while (current) |parent_index| {
                depth += 1;
                if (depth > loops_list.items.len) break;
                current = loops_list.items[parent_index].parent;
            }
            loop.depth = depth;
        }

        const block_loop = try alloc.alloc(?u32, count);
        @memset(block_loop, null);
        errdefer alloc.free(block_loop);

        for (loops_list.items, 0..) |loop, index| {
            for (loop.blocks) |block_id| {
                if (block_id >= count) continue;
                if (block_loop[block_id]) |existing| {
                    const current_loop = loops_list.items[existing];
                    if (loop.depth > current_loop.depth or
                        (loop.depth == current_loop.depth and loop.blocks.len < current_loop.blocks.len))
                    {
                        block_loop[block_id] = @intCast(index);
                    }
                } else {
                    block_loop[block_id] = @intCast(index);
                }
            }
        }

        const loops_slice = try loops_list.toOwnedSlice(alloc);
        return .{
            .alloc = alloc,
            .loops = loops_slice,
            .block_loop = block_loop,
        };
    }

    pub fn deinit(self: *Loops) void {
        for (self.loops) |loop| {
            self.alloc.free(loop.blocks);
        }
        self.alloc.free(self.loops);
        self.alloc.free(self.block_loop);
        self.* = undefined;
    }

    pub fn blockLoop(self: *const Loops, block_id: u32) ?u32 {
        if (block_id >= self.block_loop.len) return null;
        return self.block_loop[block_id];
    }

    pub fn contains(self: *const Loops, loop_index: usize, block_id: u32) bool {
        if (loop_index >= self.loops.len) return false;
        return loopContains(&self.loops[loop_index], block_id);
    }

    pub fn loopForHeader(self: *const Loops, header_id: u32) ?u32 {
        for (self.loops, 0..) |loop, index| {
            if (loop.header_id == header_id) return @intCast(index);
        }
        return null;
    }
};

pub fn contains(loop: *const Loop, block_id: u32) bool {
    return loopContains(loop, block_id);
}

fn loopContains(loop: *const Loop, block_id: u32) bool {
    return containsId(loop.blocks, block_id);
}

fn containsId(items: []const u32, block_id: u32) bool {
    var low: usize = 0;
    var high: usize = items.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (items[mid] == block_id) return true;
        if (items[mid] < block_id) {
            low = mid + 1;
        } else {
            high = mid;
        }
    }
    return false;
}

fn sortU32(items: []u32) void {
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const value = items[i];
        var j = i;
        while (j > 0 and items[j - 1] > value) : (j -= 1) {
            items[j] = items[j - 1];
        }
        items[j] = value;
    }
}

fn isReachable(dom: *const Dominators, block: *const Block) bool {
    if (block.id >= dom.idom.len) return false;
    return dom.idom[block.id] != Dominators.none;
}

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
