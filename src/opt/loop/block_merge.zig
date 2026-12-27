const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");

const Block = ir.Block;
const Function = ir.Function;

pub const no_group: u32 = std.math.maxInt(u32);

const Merger = struct {
    temp: std.mem.Allocator,
    func: *Function,
    // NOTE: indexed by block id; blocks merge only within their own group.
    groups: []u32,
    forwards: ir.Forwarding = .{},
    merged: std.DynamicBitSetUnmanaged,

    fn groupOf(self: *const Merger, block: *const Block) u32 {
        if (block.id >= self.groups.len) return no_group;
        return self.groups[block.id];
    }

    fn mergeSuccessor(self: *Merger, block: *Block) !bool {
        const term = block.last orelse return false;
        if (term.op != .br) return false;
        const edge = switch (term.extra) {
            .br => |br_edge| br_edge,
            else => return false,
        };

        const target = edge.block;
        if (target == block) return false;
        if (self.groupOf(target) != self.groupOf(block)) return false;
        if (target.preds.items.len != 1) return false;
        if (target.preds.items[0].block != block) return false;
        if (target.params.items.len != edge.args.len) return false;

        for (target.params.items, edge.args) |param, maybe_arg| {
            const arg = maybe_arg orelse return false;
            try self.forwards.put(self.temp, param, arg);
        }

        edit.unlinkInstruction(block, term);
        term.block = null;

        var cur = target.first;
        while (cur) |inst| {
            const next = inst.next;
            try self.func.appendInst(block, inst);
            cur = next;
        }

        for (target.params.items) |param| {
            param.block = null;
            param.param_index = 0;
        }
        target.first = null;
        target.last = null;
        self.merged.set(target.id);
        redirectPreds(block, target);
        return true;
    }
};

fn redirectPreds(block: *Block, absorbed: *Block) void {
    const term = block.last orelse return;
    var edges = term.edges();
    while (edges.next()) |edge| {
        for (edge.block.preds.items) |*pred| {
            if (pred.block == absorbed) pred.block = block;
        }
    }
}

// NOTE: predecessor lists must be current, and need rebuilding afterwards.
pub fn mergeGeneratedBlocks(temp: std.mem.Allocator, func: *Function, groups: []u32) !void {
    var merger: Merger = .{
        .temp = temp,
        .func = func,
        .groups = groups,
        .merged = try .initEmpty(temp, func.next_block_id),
    };
    defer merger.forwards.deinit(temp);
    defer merger.merged.deinit(temp);

    for (func.blocks.items) |block| {
        if (merger.merged.isSet(block.id)) continue;
        if (merger.groupOf(block) == no_group) continue;
        while (try merger.mergeSuccessor(block)) {}
    }

    var kept: usize = 0;
    for (func.blocks.items) |block| {
        if (merger.merged.isSet(block.id)) continue;
        func.blocks.items[kept] = block;
        kept += 1;
    }
    func.blocks.shrinkRetainingCapacity(kept);
    merger.forwards.apply(func);
}
