const std = @import("std");
const mir = @import("../../mir/mir.zig");

const Successors = struct {
    targets: [2]u32 = undefined,
    len: usize = 0,
};

fn successorsOf(block: *const mir.Block) Successors {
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

pub fn blockOrder(arena: std.mem.Allocator, func: *const mir.Function) ![]u32 {
    const entry = func.entry;
    if (entry >= func.blocks.len) return error.InvalidBlock;

    const count = func.blocks.len;
    const order = try arena.alloc(u32, count);
    const positions = try arena.alloc(usize, count);
    order[0] = entry;
    positions[entry] = 0;
    var order_len: usize = 1;
    for (func.blocks, 0..) |_, block_index| {
        if (block_index == entry) continue;
        order[order_len] = @intCast(block_index);
        positions[block_index] = order_len;
        order_len += 1;
    }

    const BackEdge = struct {
        source: u32,
        target: u32,
        span: usize,
    };

    var backedges: std.ArrayList(BackEdge) = .empty;
    for (func.blocks, 0..) |block, block_index| {
        const source: u32 = @intCast(block_index);
        const source_pos = positions[block_index];
        const succs = successorsOf(&block);
        for (succs.targets[0..succs.len]) |target| {
            if (target >= count or target == source) continue;
            const target_pos = positions[target];
            if (target_pos == 0 or target_pos >= source_pos) continue;
            try backedges.append(arena, .{
                .source = source,
                .target = target,
                .span = source_pos - target_pos,
            });
        }
    }

    var i: usize = 1;
    while (i < backedges.items.len) : (i += 1) {
        var j = i;
        while (j > 0 and backedges.items[j].span < backedges.items[j - 1].span) : (j -= 1) {
            const tmp = backedges.items[j];
            backedges.items[j] = backedges.items[j - 1];
            backedges.items[j - 1] = tmp;
        }
    }

    for (backedges.items) |backedge| {
        var target_pos: ?usize = null;
        var source_pos: ?usize = null;
        for (order, 0..) |block_index, pos| {
            if (block_index == backedge.target) target_pos = pos;
            if (block_index == backedge.source) source_pos = pos;
        }
        if (target_pos == null or source_pos == null) continue;
        if (target_pos.? == 0 or target_pos.? >= source_pos.?) continue;

        const start = target_pos.?;
        const end = source_pos.?;
        const moved = order[start];
        var k = start;
        while (k < end) : (k += 1) {
            order[k] = order[k + 1];
        }
        order[end] = moved;
    }

    return order;
}
