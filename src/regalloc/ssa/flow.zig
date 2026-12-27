const std = @import("std");
const mir = @import("../../mir/mod.zig");
const mir_flow = @import("../../mir/flow.zig");
const ssa_cfg = @import("cfg.zig");
const ssa_verify = @import("verify.zig");

const max_u32: u32 = std.math.maxInt(u32);

pub const Successors = ssa_cfg.Successors;
pub const Loop = ssa_cfg.Loop;
pub const BlockFlow = mir_flow.BlockFlow;

pub const DefKind = ssa_verify.DefKind;
pub const DefRef = ssa_verify.DefRef;

pub const Analysis = struct {
    vcount: usize,
    block_count: usize,
    ignored: []bool,
    defs: []DefRef,
    live: []BlockFlow,
    rpo: []u32,
    dominators: ssa_cfg.Dominators,
    block_depth: []u32,
    loops: []Loop,
    start_pos: []u32,
    end_pos: []u32,

    pub fn dominates(self: *const Analysis, a: u32, b: u32) bool {
        return self.dominators.dominates(a, b);
    }
};

fn raiseEdgeUses(edge: mir.Edge, pos: u32, end_pos: []u32) void {
    for (edge.args) |arg| {
        if (arg < end_pos.len and pos > end_pos[arg]) end_pos[arg] = pos;
    }
}

fn raiseInstUses(inst: mir.Inst, pos: u32, end_pos: []u32) void {
    for (inst.operands) |operand| {
        if (operand < end_pos.len and pos > end_pos[operand]) end_pos[operand] = pos;
    }
    if (inst.addr_index) |index| {
        if (index < end_pos.len and pos > end_pos[index]) end_pos[index] = pos;
    }
    switch (inst.extra) {
        .call => |target| switch (target) {
            .indirect => |callee| {
                if (callee < end_pos.len and pos > end_pos[callee]) end_pos[callee] = pos;
            },
            .symbol => {},
        },
        .edge => |edge| raiseEdgeUses(edge, pos, end_pos),
        .brif => |info| {
            raiseEdgeUses(info.then_edge, pos, end_pos);
            raiseEdgeUses(info.else_edge, pos, end_pos);
        },
        else => {},
    }
}

fn computePositions(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    rpo: []const u32,
) !struct { start: []u32, end: []u32 } {
    const vcount = func.vregs.len;
    const start_pos = try arena.alloc(u32, vcount);
    @memset(start_pos, max_u32);
    const end_pos = try arena.alloc(u32, vcount);
    @memset(end_pos, 0);

    for (func.params) |param| {
        if (param < vcount) start_pos[param] = 0;
    }

    var cursor: u32 = 1;
    for (rpo) |block_index| {
        const block = &func.blocks[block_index];
        const block_start = cursor;
        const inst_base = cursor + 1;
        const inst_count: u32 = @intCast(block.insts.len);
        cursor = inst_base + inst_count + 2;

        for (block.params) |param| {
            if (param >= vcount) continue;
            if (block_start < start_pos[param]) start_pos[param] = block_start;
            if (block_start > end_pos[param]) end_pos[param] = block_start;
        }
        for (block.insts, 0..) |inst, inst_index| {
            const pos = inst_base + @as(u32, @intCast(inst_index));
            if (inst.dst) |dst| {
                if (dst < vcount) {
                    if (pos < start_pos[dst]) start_pos[dst] = pos;
                    if (pos > end_pos[dst]) end_pos[dst] = pos;
                }
            }
            raiseInstUses(inst, pos, end_pos);
        }
    }

    for (0..vcount) |index| {
        if (start_pos[index] == max_u32) start_pos[index] = 0;
        if (end_pos[index] < start_pos[index]) end_pos[index] = start_pos[index];
    }
    return .{
        .start = start_pos,
        .end = end_pos,
    };
}

pub fn analyze(arena: std.mem.Allocator, func: *const mir.Function) !?Analysis {
    const vcount = func.vregs.len;
    const block_count = func.blocks.len;
    const entry = func.entry;
    if (block_count == 0 or entry >= block_count) return null;

    const verified = (try ssa_verify.verifySsa(arena, func)) orelse return null;

    const successors = try arena.alloc(Successors, block_count);
    for (func.blocks, 0..) |block, block_index| {
        const succ = ssa_cfg.successorsOf(&block);
        if (block.insts.len == 0) return null;
        const term = block.insts[block.insts.len - 1];
        if (!term.op.isTerminator()) return null;
        for (succ.slice()) |target| {
            if (target >= block_count) return null;
        }
        successors[block_index] = succ;
    }

    const rpo_result = try ssa_cfg.collectRpo(arena, block_count, entry, successors);
    const rpo = rpo_result.order;
    const reachable = rpo_result.reachable;
    const predecessors = try ssa_cfg.buildPredecessors(arena, block_count, successors);
    const dominators = try ssa_cfg.computeDominators(arena, block_count, entry, predecessors, rpo, reachable);
    const block_depth = try arena.alloc(u32, block_count);
    @memset(block_depth, 0);
    const loops = try ssa_cfg.buildLoops(arena, predecessors, successors, &dominators, reachable, block_depth);

    const live = try mir_flow.computeFlows(arena, func, .{ .params_defined_at_entry = false });
    const positions = try computePositions(arena, func, rpo);

    return .{
        .vcount = vcount,
        .block_count = block_count,
        .ignored = verified.ignored,
        .defs = verified.defs,
        .live = live,
        .rpo = rpo,
        .dominators = dominators,
        .block_depth = block_depth,
        .loops = loops,
        .start_pos = positions.start,
        .end_pos = positions.end,
    };
}
