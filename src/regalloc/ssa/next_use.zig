const std = @import("std");
const mir = @import("../../mir/mod.zig");
const mir_flow = @import("../../mir/flow.zig");
const ssa_flow = @import("flow.zig");
const ssa_cfg = @import("cfg.zig");

pub const never: u32 = std.math.maxInt(u32);

// NOTE: makes a use after a loop look farther than any use inside it.
pub const loop_exit_penalty: u32 = 100_000;

// NOTE: distances count instructions, and each block's are parallel to its `live_in`.
pub const NextUse = struct {
    analysis: *const ssa_flow.Analysis,
    at_entry: [][]u32,

    pub fn fromEntry(self: *const NextUse, block: u32, vreg: mir.VReg) u32 {
        const live_in = self.analysis.live[block].live_in;
        const index = std.sort.binarySearch(mir.VReg, live_in, vreg, orderVReg) orelse return never;
        return self.at_entry[block][index];
    }

    pub fn fromExit(self: *const NextUse, func: *const mir.Function, block: u32, vreg: mir.VReg) u32 {
        const depth = self.analysis.block_depth;
        var nearest = never;
        const successors = ssa_cfg.successorsOf(&func.blocks[block]);
        for (successors.slice()) |successor| {
            var distance = self.fromEntry(successor, vreg);
            if (depth[successor] < depth[block]) distance +|= loop_exit_penalty;
            nearest = @min(nearest, distance);
        }
        return nearest;
    }
};

fn orderVReg(wanted: mir.VReg, item: mir.VReg) std.math.Order {
    return std.math.order(wanted, item);
}

const FirstUses = struct {
    live_in: []const mir.VReg,
    distances: []u32,
    index: u32 = 0,

    pub fn use(self: *FirstUses, vreg: mir.VReg) error{}!void {
        const at = std.sort.binarySearch(mir.VReg, self.live_in, vreg, orderVReg) orelse return;
        self.distances[at] = @min(self.distances[at], self.index);
    }
};

pub fn compute(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    analysis: *const ssa_flow.Analysis,
) !NextUse {
    const at_entry = try arena.alloc([]u32, func.blocks.len);
    for (func.blocks, analysis.live, at_entry) |block, flow, *distances| {
        distances.* = try arena.alloc(u32, flow.live_in.len);
        @memset(distances.*, never);

        var sink = FirstUses{ .live_in = flow.live_in, .distances = distances.* };
        for (block.insts) |inst| {
            try mir_flow.visitUses(inst, .{}, &sink);
            sink.index += 1;
        }
    }

    const result = NextUse{ .analysis = analysis, .at_entry = at_entry };
    // NOTE: distances only shrink, so sweeping against the flow of control reaches a fixed point.
    var changed = true;
    while (changed) {
        changed = false;
        var order = analysis.rpo.len;
        while (order > 0) {
            order -= 1;
            const block = analysis.rpo[order];
            const length: u32 = @intCast(func.blocks[block].insts.len);

            for (analysis.live[block].live_in, at_entry[block]) |vreg, *distance| {
                if (distance.* < length) continue;
                const through = length +| result.fromExit(func, block, vreg);
                if (through >= distance.*) continue;
                distance.* = through;
                changed = true;
            }
        }
    }
    return result;
}
