const std = @import("std");
const mir = @import("../../mir/mod.zig");
const mir_flow = @import("../../mir/flow.zig");
const ssa_flow = @import("flow.zig");

const no_block: u32 = std.math.maxInt(u32);
const none: mir.VReg = std.math.maxInt(mir.VReg);

const Reads = struct {
    analysis: *const ssa_flow.Analysis,
    // NOTE: the value each stack copy holds.
    owner: []const mir.VReg,
    // NOTE: the nearest block that dominates every read of a value's stack copy.
    common: []u32,
    block: u32 = 0,

    pub fn use(self: *Reads, vreg: mir.VReg) !void {
        if (vreg >= self.owner.len or self.owner[vreg] == none) return;
        const value = self.owner[vreg];
        var nearest = self.common[value];
        if (nearest == no_block) {
            self.common[value] = self.block;
            return;
        }
        const idom = self.analysis.dominators.idom;
        while (!self.analysis.dominates(nearest, self.block) and idom[nearest] != no_block) {
            if (idom[nearest] == nearest) break;
            nearest = idom[nearest];
        }
        self.common[value] = nearest;
    }
};

// NOTE: a value is stored where its stack copy is first needed rather than where it is defined, so that
// paths which never read the copy do not pay for it. The register is kept live down to the store.
pub const Placement = struct {
    // NOTE: the values whose store was moved to the start of each block.
    moved_to: []std.ArrayList(mir.VReg),
    moved: []bool,

    pub fn compute(
        arena: std.mem.Allocator,
        func: *const mir.Function,
        analysis: *const ssa_flow.Analysis,
        origins: []const u32,
        home: []const mir.VReg,
        vreg_count: usize,
    ) !Placement {
        const placement = Placement{
            .moved_to = try arena.alloc(std.ArrayList(mir.VReg), func.blocks.len),
            .moved = try arena.alloc(bool, home.len),
        };
        @memset(placement.moved_to, .empty);
        @memset(placement.moved, false);
        if (func.gc_strategy != null) return placement;

        const owner = try arena.alloc(mir.VReg, vreg_count);
        @memset(owner, none);
        for (home, 0..) |copy, value| {
            if (copy != none) owner[copy] = @intCast(value);
        }

        var reads = Reads{ .analysis = analysis, .owner = owner, .common = try arena.alloc(u32, home.len) };
        @memset(reads.common, no_block);
        for (func.blocks, 0..) |block, block_index| {
            reads.block = origins[block_index];
            for (block.insts) |inst| try mir_flow.visitUses(inst, .{}, &reads);
        }

        const defined_in = try arena.alloc(u32, home.len);
        @memset(defined_in, no_block);
        for (func.blocks, 0..) |block, block_index| {
            for (block.params) |param| {
                if (param < home.len) defined_in[param] = @intCast(block_index);
            }
            for (block.insts) |inst| {
                const dst = inst.dst orelse continue;
                if (dst < home.len) defined_in[dst] = @intCast(block_index);
            }
        }
        for (func.params) |param| {
            if (param < home.len) defined_in[param] = func.entry;
        }

        for (home, 0..) |copy, value| {
            const origin = defined_in[value];
            var target_block = reads.common[value];
            if (copy == none or origin == no_block or target_block == no_block) continue;
            if (!analysis.dominates(origin, target_block)) continue;
            // NOTE: never into a loop that the definition is outside of.
            while (target_block != origin and analysis.block_depth[target_block] > analysis.block_depth[origin]) {
                target_block = analysis.dominators.idom[target_block];
            }
            if (target_block == origin) continue;
            try placement.moved_to[target_block].append(arena, @intCast(value));
            placement.moved[value] = true;
        }
        return placement;
    }
};
