const std = @import("std");
const ir = @import("../ir/mod.zig");

const Block = ir.Block;

// NOTE: predecessors are listed in the order of `order`, then of the terminator's edges.
pub const PredTable = struct {
    starts: []u32,
    ids: []u32,

    pub fn build(
        alloc: std.mem.Allocator,
        blocks_by_id: []const ?*Block,
        order: []const u32,
    ) !PredTable {
        const starts = try alloc.alloc(u32, blocks_by_id.len + 1);
        errdefer alloc.free(starts);
        @memset(starts, 0);

        for (order) |block_id| {
            const block = blocks_by_id[block_id] orelse continue;
            const terminator = block.last orelse continue;
            var index: usize = 0;
            while (terminator.edgeAt(index)) |edge| : (index += 1) {
                starts[edge.block.id] += 1;
            }
        }

        var total: u32 = 0;
        for (starts) |*start| {
            total += start.*;
            start.* = total;
        }

        const ids = try alloc.alloc(u32, total);
        var position = order.len;
        while (position > 0) {
            position -= 1;
            const block_id = order[position];
            const block = blocks_by_id[block_id] orelse continue;
            const terminator = block.last orelse continue;
            var index: usize = 0;
            while (terminator.edgeAt(index)) |_| index += 1;

            while (index > 0) {
                index -= 1;
                const target = terminator.edgeAt(index).?.block.id;
                starts[target] -= 1;
                ids[starts[target]] = block_id;
            }
        }

        return .{ .starts = starts, .ids = ids };
    }

    pub fn of(self: PredTable, block_id: u32) []const u32 {
        return self.ids[self.starts[block_id]..self.starts[block_id + 1]];
    }

    pub fn deinit(self: PredTable, alloc: std.mem.Allocator) void {
        alloc.free(self.starts);
        alloc.free(self.ids);
    }
};
