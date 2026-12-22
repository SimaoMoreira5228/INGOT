const std = @import("std");
const mir = @import("../../mir/mir.zig");

const no_block: u32 = std.math.maxInt(u32);
const max_u32: u32 = std.math.maxInt(u32);

pub const Successors = struct {
    targets: [2]u32 = undefined,
    len: usize = 0,

    pub fn slice(self: *const Successors) []const u32 {
        return self.targets[0..self.len];
    }
};

pub const Loop = struct {
    header: u32,
    blocks: []u32,
};

const BackEdge = struct {
    header: u32,
    tail: u32,
};

pub const RpoResult = struct {
    order: []u32,
    reachable: []bool,
};

pub fn successorsOf(block: *const mir.Block) Successors {
    var result = Successors{};
    if (block.insts.len == 0) return result;
    const term = block.insts[block.insts.len - 1];
    switch (term.op) {
        .br => switch (term.extra) {
            .edge => |edge| {
                result.targets[0] = edge.target;
                result.len = 1;
            },
            else => {},
        },
        .brif => switch (term.extra) {
            .brif => |info| {
                result.targets[0] = info.then_edge.target;
                result.targets[1] = info.else_edge.target;
                result.len = 2;
            },
            else => {},
        },
        else => {},
    }
    return result;
}

pub fn collectRpo(
    arena: std.mem.Allocator,
    block_count: usize,
    entry: u32,
    successors: []const Successors,
) !RpoResult {
    const visited = try arena.alloc(bool, block_count);
    @memset(visited, false);
    const postorder = try arena.alloc(u32, block_count);
    var post_len: usize = 0;

    const StackItem = struct {
        block: u32,
        exit: bool,
    };

    var stack: std.ArrayList(StackItem) = .empty;

    if (entry < block_count) {
        try stack.append(arena, .{ .block = entry, .exit = false });
    }

    while (stack.pop()) |item| {
        if (item.exit) {
            postorder[post_len] = item.block;
            post_len += 1;
            continue;
        }
        if (visited[item.block]) continue;
        visited[item.block] = true;
        try stack.append(arena, .{ .block = item.block, .exit = true });

        const succs = successors[item.block].slice();
        var i = succs.len;
        while (i > 0) {
            i -= 1;
            const target = succs[i];
            if (!visited[target]) {
                try stack.append(arena, .{ .block = target, .exit = false });
            }
        }
    }

    const order = try arena.alloc(u32, block_count);
    var order_len: usize = 0;
    var i = post_len;
    while (i > 0) {
        i -= 1;
        order[order_len] = postorder[i];
        order_len += 1;
    }
    for (0..block_count) |block_index| {
        if (visited[block_index]) continue;
        order[order_len] = @intCast(block_index);
        order_len += 1;
    }

    const reachable = try arena.alloc(bool, block_count);
    @memcpy(reachable, visited);
    return .{
        .order = order,
        .reachable = reachable,
    };
}

pub fn buildPredecessors(
    arena: std.mem.Allocator,
    block_count: usize,
    successors: []const Successors,
) ![][]u32 {
    const counts = try arena.alloc(u32, block_count);
    @memset(counts, 0);
    for (successors) |succ| {
        for (succ.slice()) |target| {
            counts[target] += 1;
        }
    }

    const predecessors = try arena.alloc([]u32, block_count);
    for (0..block_count) |block_index| {
        predecessors[block_index] = try arena.alloc(u32, counts[block_index]);
    }
    const cursor = try arena.alloc(u32, block_count);
    @memset(cursor, 0);
    for (successors, 0..) |succ, block_index| {
        for (succ.slice()) |target| {
            predecessors[target][cursor[target]] = @intCast(block_index);
            cursor[target] += 1;
        }
    }
    return predecessors;
}

pub fn dominatesWithIdom(idom: []const u32, block_count: usize, a: u32, b: u32) bool {
    if (a == b) return true;
    if (a >= block_count or b >= block_count) return false;
    var current = b;
    var steps: usize = 0;
    while (steps <= block_count) : (steps += 1) {
        if (current == a) return true;
        const next = idom[current];
        if (next == current) return false;
        current = next;
    }
    return false;
}

fn intersect(
    idom: []u32,
    rpo_index: []const u32,
    block_count: usize,
    first_in: u32,
    second_in: u32,
) u32 {
    var first = first_in;
    var second = second_in;
    var steps: usize = 0;
    while (first != second and steps <= block_count * 2) : (steps += 1) {
        while (rpo_index[first] > rpo_index[second]) {
            const next = idom[first];
            if (next == first) break;
            first = next;
        }
        while (rpo_index[second] > rpo_index[first]) {
            const next = idom[second];
            if (next == second) break;
            second = next;
        }
        if (first == second) break;
        const next_first = idom[first];
        const next_second = idom[second];
        if (next_first == first and next_second == second) break;
        first = next_first;
        second = next_second;
    }
    return first;
}

pub const Dominators = struct {
    idom: []u32,
    preorder: []u32,
};

pub fn computeDominators(
    arena: std.mem.Allocator,
    block_count: usize,
    entry: u32,
    predecessors: []const []u32,
    rpo: []const u32,
    reachable: []const bool,
) !Dominators {
    const idom = try arena.alloc(u32, block_count);
    @memset(idom, no_block);
    const rpo_index = try arena.alloc(u32, block_count);
    @memset(rpo_index, max_u32);

    for (rpo, 0..) |block, index| {
        rpo_index[block] = @intCast(index);
    }

    if (entry < block_count) {
        idom[entry] = entry;
    }

    var changed = true;
    while (changed) {
        changed = false;
        for (rpo) |block| {
            if (!reachable[block] or block == entry) continue;

            var new_idom: u32 = no_block;
            for (predecessors[block]) |pred| {
                if (!reachable[pred]) continue;
                if (idom[pred] == no_block) continue;
                if (new_idom == no_block) {
                    new_idom = pred;
                    continue;
                }
                new_idom = intersect(idom, rpo_index, block_count, pred, new_idom);
            }

            if (new_idom != no_block and idom[block] != new_idom) {
                idom[block] = new_idom;
                changed = true;
            }
        }
    }

    for (0..block_count) |block_index| {
        const block: u32 = @intCast(block_index);
        if (!reachable[block]) {
            idom[block] = block;
        }
    }

    const child_counts = try arena.alloc(u32, block_count);
    @memset(child_counts, 0);
    for (0..block_count) |block_index| {
        const block: u32 = @intCast(block_index);
        if (!reachable[block] or block == entry) continue;
        const parent = idom[block];
        if (parent != no_block and parent < block_count) {
            child_counts[parent] += 1;
        }
    }

    const child_cursor = try arena.alloc(u32, block_count);
    @memset(child_cursor, 0);
    const children = try arena.alloc([]u32, block_count);
    for (0..block_count) |block_index| {
        children[block_index] = try arena.alloc(u32, child_counts[block_index]);
    }
    for (rpo) |block| {
        if (!reachable[block] or block == entry) continue;
        const parent = idom[block];
        if (parent == no_block or parent >= block_count) continue;
        children[parent][child_cursor[parent]] = block;
        child_cursor[parent] += 1;
    }

    const preorder = try arena.alloc(u32, block_count);
    var preorder_len: usize = 0;
    if (entry < block_count) {
        const stack = try arena.alloc(u32, block_count);
        var top: usize = 0;
        stack[top] = entry;
        top += 1;
        while (top > 0) {
            top -= 1;
            const block = stack[top];
            preorder[preorder_len] = block;
            preorder_len += 1;

            const child_list = children[block];
            var i = child_list.len;
            while (i > 0) {
                i -= 1;
                stack[top] = child_list[i];
                top += 1;
            }
        }
    }
    for (rpo) |block| {
        if (reachable[block]) continue;
        preorder[preorder_len] = block;
        preorder_len += 1;
    }

    return .{
        .idom = idom,
        .preorder = preorder,
    };
}

fn headerHasBackEdge(back_edges: []const BackEdge, header: u32) bool {
    for (back_edges) |back| {
        if (back.header == header) return true;
    }
    return false;
}

pub fn buildLoops(
    arena: std.mem.Allocator,
    block_count: usize,
    predecessors: []const []u32,
    successors: []const Successors,
    idom: []const u32,
    reachable: []const bool,
    block_depth: []u32,
) ![]Loop {
    var back_edges: std.ArrayList(BackEdge) = .empty;
    for (successors, 0..) |succ, tail_index| {
        const tail: u32 = @intCast(tail_index);
        if (!reachable[tail]) continue;
        for (succ.slice()) |header| {
            if (!reachable[header]) continue;
            if (!dominatesWithIdom(idom, block_count, header, tail)) continue;
            try back_edges.append(arena, .{ .header = header, .tail = tail });
        }
    }
    if (back_edges.items.len == 0) return try arena.alloc(Loop, 0);

    const marks = try arena.alloc(bool, block_count);
    @memset(marks, false);
    const stack = try arena.alloc(u32, block_count);
    var loops: std.ArrayList(Loop) = .empty;

    for (0..block_count) |header_index| {
        const header: u32 = @intCast(header_index);
        if (!headerHasBackEdge(back_edges.items, header)) continue;

        for (back_edges.items) |back| {
            if (back.header != header) continue;
            marks[header] = true;
            var top: usize = 0;
            if (!marks[back.tail]) {
                marks[back.tail] = true;
                stack[top] = back.tail;
                top += 1;
            }
            while (top > 0) {
                top -= 1;
                const node = stack[top];
                for (predecessors[node]) |pred| {
                    if (!reachable[pred] or marks[pred]) continue;
                    marks[pred] = true;
                    stack[top] = pred;
                    top += 1;
                }
            }
        }

        var block_list: std.ArrayList(u32) = .empty;
        for (0..block_count) |block_index| {
            if (!marks[block_index]) continue;
            try block_list.append(arena, @intCast(block_index));
        }
        if (block_list.items.len > 0) {
            const loop_blocks = try block_list.toOwnedSlice(arena);
            try loops.append(arena, .{ .header = header, .blocks = loop_blocks });
            for (loop_blocks) |block| {
                block_depth[block] += 1;
            }
        }
        for (0..block_count) |block_index| {
            marks[block_index] = false;
        }
    }

    return try loops.toOwnedSlice(arena);
}
