const std = @import("std");
const ir = @import("mod.zig");
const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;
const Dominators = @import("../analysis/dominators.zig").Dominators;
const verifier = @import("verifier.zig");
const DefInfo = verifier.DefInfo;
const Error = verifier.Error;

const Check = struct {
    dominators: Dominators,
    defs: std.AutoHashMapUnmanaged(*Value, DefInfo) = .empty,

    // NOTE: `order` counts from one through the block, after the parameters, which are zero.
    fn use(self: *const Check, operand: *Value, block: *const Block, order: u32) Error!void {
        const info = self.defs.get(operand) orelse return;
        const definition = info.block orelse return;
        if (!self.dominators.dominates(definition, block)) return error.UseNotDominated;
        if (definition == block and info.order >= order) return error.UseNotDominated;
    }
};

// NOTE: what a block nothing reaches uses is not checked.
pub fn verifyDominance(gpa: std.mem.Allocator, func: *Function, entry: *Block) Error!void {
    if (func.blocks.items.len == 0 or func.entry != entry) return error.MissingEntry;
    for (func.blocks.items) |block| {
        if (block.id >= func.next_block_id) return error.InvalidEdge;
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var check = Check{
        .dominators = Dominators.compute(arena, func) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.MissingEntry => return error.MissingEntry,
        },
    };
    for (func.blocks.items) |block| {
        for (block.params.items) |param| {
            try check.defs.put(arena, param, .{ .block = block, .order = 0 });
        }
        var order: u32 = 1;
        var current = block.first;
        while (current) |value| : (current = value.next) {
            try check.defs.put(arena, value, .{ .block = block, .order = order });
            order += 1;
        }
    }

    for (func.blocks.items) |block| {
        if (!check.dominators.isReachable(block)) continue;
        var order: u32 = 1;
        var current = block.first;
        while (current) |value| : (current = value.next) {
            for (value.operands) |operand| {
                try check.use(operand, block, order);
            }
            for (value.frame_state) |operand| {
                try check.use(operand, block, order);
            }
            if (value.isTerminator()) {
                var edges = value.edges();
                while (edges.next()) |edge| {
                    for (edge.args) |maybe| {
                        const argument = maybe orelse return error.MissingEdgeArg;
                        try check.use(argument, block, std.math.maxInt(u32));
                    }
                }
            }
            order += 1;
        }
    }
}
