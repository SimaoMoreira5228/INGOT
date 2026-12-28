const std = @import("std");
const mir = @import("mod.zig");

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

const LoopBody = struct {
    preds: []std.ArrayList(u32),
    member: []u32,
    pending: std.ArrayList(u32) = .empty,
    loop: u32 = 0,

    fn init(arena: std.mem.Allocator, func: *const mir.Function) !LoopBody {
        const preds = try arena.alloc(std.ArrayList(u32), func.blocks.len);
        @memset(preds, .empty);
        for (func.blocks, 0..) |block, index| {
            const succs = successorsOf(&block);
            for (succs.targets[0..succs.len]) |target| {
                if (target < preds.len) try preds[target].append(arena, @intCast(index));
            }
        }

        const member = try arena.alloc(u32, func.blocks.len);
        @memset(member, 0);
        return .{ .preds = preds, .member = member };
    }

    fn contains(self: *const LoopBody, block: u32) bool {
        return self.member[block] == self.loop;
    }

    // NOTE: reaching the entry without passing `header` means the edge closes no loop.
    fn collect(self: *LoopBody, arena: std.mem.Allocator, func: *const mir.Function, header: u32, latch: u32) !bool {
        self.loop += 1;
        self.member[header] = self.loop;
        self.pending.clearRetainingCapacity();
        try self.visit(arena, latch);

        while (self.pending.pop()) |block| {
            if (block == func.entry) return false;
            for (self.preds[block].items) |pred| {
                try self.visit(arena, pred);
            }
        }
        return true;
    }

    fn visit(self: *LoopBody, arena: std.mem.Allocator, block: u32) !void {
        if (self.contains(block)) return;
        self.member[block] = self.loop;
        try self.pending.append(arena, block);
    }
};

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

    var loop = try LoopBody.init(arena, func);
    const rest = try arena.alloc(u32, count);

    for (backedges.items) |backedge| {
        const start = positions[backedge.target];
        const end = positions[backedge.source];
        if (start == 0 or start >= end) continue;
        // NOTE: the target of a backward edge outside any loop moves whole past its source.
        const closes_loop = try loop.collect(arena, func, backedge.target, backedge.source);

        var kept = start;
        var outside: usize = 0;
        for (order[start + 1 .. end + 1]) |block| {
            if (!closes_loop or loop.contains(block)) {
                order[kept] = block;
                kept += 1;
            } else {
                rest[outside] = block;
                outside += 1;
            }
        }
        order[kept] = backedge.target;
        @memcpy(order[kept + 1 .. end + 1], rest[0..outside]);

        for (order[start .. end + 1], start..) |block, position| {
            positions[block] = position;
        }
    }

    return order;
}
