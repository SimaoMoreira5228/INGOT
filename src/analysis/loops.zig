const std = @import("std");
const ir = @import("../ir/mod.zig");
const dominators = @import("dominators.zig");
const PredTable = @import("preds.zig").PredTable;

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

pub const Escape = packed struct {
    header: bool = false,
    body: bool = false,
    frame_state: bool = false,

    pub fn any(self: Escape) bool {
        return self.header or self.body;
    }
};

pub const Loops = struct {
    alloc: std.mem.Allocator,
    loops: []Loop,
    block_loop: []?u32,

    pub fn compute(alloc: std.mem.Allocator, func: *Function) !Loops {
        var dom = try Dominators.compute(alloc, func);
        defer dom.deinit();
        return computeWithDominators(alloc, func, &dom);
    }

    pub fn computeWithDominators(alloc: std.mem.Allocator, func: *Function, dom: *const Dominators) std.mem.Allocator.Error!Loops {
        std.debug.assert(func.entry != null and func.entry.?.id == dom.entry_id);
        const count: usize = @intCast(func.next_block_id);

        const blocks_by_id = try alloc.alloc(?*Block, count);
        defer alloc.free(blocks_by_id);
        @memset(blocks_by_id, null);
        for (func.blocks.items) |block| {
            if (block.id < count) {
                blocks_by_id[block.id] = block;
            }
        }

        // NOTE: `dom.order` holds exactly the reachable blocks, so no edge leads out of them.
        const preds = try PredTable.build(alloc, blocks_by_id, dom.order);
        defer preds.deinit(alloc);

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
            var edge_index: u32 = 0;
            while (successorAt(block, edge_index)) |successor| : (edge_index += 1) {
                if (successor.id >= count) continue;
                if (!isReachable(dom, successor)) continue;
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

        const seen = try alloc.alloc(u32, count);
        defer alloc.free(seen);
        @memset(seen, 0);

        const loop_of_header = try alloc.alloc(u32, count);
        defer alloc.free(loop_of_header);
        @memset(loop_of_header, Dominators.none);

        var body: std.ArrayList(u32) = .empty;
        defer body.deinit(alloc);

        var stack: std.ArrayList(u32) = .empty;
        defer stack.deinit(alloc);

        for (header_ids.items, 1..) |header_id, stamp| {
            seen[header_id] = @intCast(stamp);
            body.clearRetainingCapacity();
            try body.append(alloc, header_id);
            try stack.appendSlice(alloc, header_preds[header_id].items);

            while (stack.pop()) |block_id| {
                if (seen[block_id] == stamp) continue;
                seen[block_id] = @intCast(stamp);
                try body.append(alloc, block_id);
                try stack.appendSlice(alloc, preds.of(block_id));
            }

            std.mem.sort(u32, body.items, {}, std.sort.asc(u32));
            const blocks = try alloc.dupe(u32, body.items);
            errdefer alloc.free(blocks);
            loop_of_header[header_id] = @intCast(loops_list.items.len);
            try loops_list.append(alloc, .{ .header_id = header_id, .blocks = blocks });
        }

        for (loops_list.items, 0..) |*candidate, candidate_index| {
            for (candidate.blocks) |block_id| {
                const index = loop_of_header[block_id];
                if (index == Dominators.none or index == candidate_index) continue;
                const loop = &loops_list.items[index];
                if (candidate.blocks.len <= loop.blocks.len) continue;
                if (loop.parent) |parent| {
                    if (candidate.blocks.len >= loops_list.items[parent].blocks.len) continue;
                }
                if (!containsAll(candidate, loop.blocks)) continue;
                loop.parent = @intCast(candidate_index);
            }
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

    pub fn escapes(self: *const Loops, alloc: std.mem.Allocator, func: *Function) ![]Escape {
        const found = try alloc.alloc(Escape, self.loops.len);
        @memset(found, .{});

        for (func.blocks.items) |block| {
            var cur = block.first;
            while (cur) |value| : (cur = value.next) {
                for (value.operands) |operand| self.noteEscape(found, block.id, operand, false);
                for (value.frame_state) |operand| self.noteEscape(found, block.id, operand, true);

                var edges = value.edges();
                while (edges.next()) |edge| {
                    for (edge.args) |maybe_arg| {
                        self.noteEscape(found, block.id, maybe_arg orelse continue, false);
                    }
                }
            }
        }
        return found;
    }

    fn noteEscape(
        self: *const Loops,
        found: []Escape,
        user_block: u32,
        used: *const ir.Value,
        frame_state: bool,
    ) void {
        const home = used.block orelse return;
        var next = self.blockLoop(home.id);
        while (next) |index| {
            const loop = &self.loops[index];
            if (loopContains(loop, user_block)) return;

            if (home.id == loop.header_id) found[index].header = true else found[index].body = true;
            if (frame_state) found[index].frame_state = true;
            next = loop.parent;
        }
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

fn containsAll(loop: *const Loop, blocks: []const u32) bool {
    for (blocks) |block_id| {
        if (!loopContains(loop, block_id)) return false;
    }
    return true;
}

fn isReachable(dom: *const Dominators, block: *const Block) bool {
    if (block.id >= dom.idom.len) return false;
    return dom.idom[block.id] != Dominators.none;
}

fn successorAt(block: *const Block, edge_index: u32) ?*Block {
    const terminator = block.last orelse return null;
    const edge = terminator.edgeAt(edge_index) orelse return null;
    return edge.block;
}
