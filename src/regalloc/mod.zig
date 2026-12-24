const std = @import("std");
const mir = @import("../mir/mod.zig");
const mir_analysis = @import("../mir/analysis.zig");
const mir_coalesce = @import("coalesce.zig");
const mir_target = @import("../mir/target.zig");
const ssa = @import("ssa/mod.zig");
const ssa_alloc = ssa.alloc;

pub const Location = ssa_alloc.Location;
pub const Entry = ssa_alloc.Entry;
pub const Alloc = ssa_alloc.Alloc;

pub const Options = struct {
    opt_level: u8 = 0,
    force_slots: ?[]const bool = null,
};

const BlockLayout = struct {
    start: u32,
    insts_start: u32,
    edge_pos: u32,
    end: u32,
};

const BlockFlow = struct {
    use_set: []bool,
    def_set: []bool,
    live_in: []bool,
    live_out: []bool,
};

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

fn collectFusedIcmpDsts(arena: std.mem.Allocator, func: *const mir.Function) ![]bool {
    const vcount = func.vregs.len;
    const skip = try arena.alloc(bool, vcount);
    @memset(skip, false);
    const counts = try arena.alloc(u32, vcount);
    @memset(counts, 0);
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            mir_analysis.addInstUses(counts, inst);
        }
    }
    for (func.blocks) |block| {
        for (block.insts, 0..) |inst, index| {
            if (inst.op != .icmp) continue;
            const dst = inst.dst orelse continue;
            if (dst >= vcount) continue;
            if (func.vregs[dst].param != .none) continue;
            if (counts[dst] != 1) continue;
            if (index + 1 >= block.insts.len) continue;
            const next = block.insts[index + 1];
            if (next.op != .brif) continue;
            if (next.operands.len == 0 or next.operands[0] != dst) continue;
            skip[dst] = true;
        }
    }
    return skip;
}

fn collectRpo(arena: std.mem.Allocator, func: *const mir.Function) ![]u32 {
    const count = func.blocks.len;
    const visited = try arena.alloc(bool, count);
    @memset(visited, false);

    const StackItem = struct {
        block: u32,
        exit: bool,
    };

    var stack: std.ArrayList(StackItem) = .empty;
    var postorder: std.ArrayList(u32) = .empty;

    if (func.entry < count) {
        try stack.append(arena, .{ .block = func.entry, .exit = false });
    }

    while (stack.pop()) |item| {
        if (item.exit) {
            try postorder.append(arena, item.block);
            continue;
        }
        if (item.block >= count) return error.InvalidBlock;
        if (visited[item.block]) continue;
        visited[item.block] = true;
        try stack.append(arena, .{ .block = item.block, .exit = true });

        const succs = successorsOf(&func.blocks[item.block]);
        var i = succs.len;
        while (i > 0) {
            i -= 1;
            const target = succs.targets[i];
            if (target >= count) return error.InvalidBlock;
            if (!visited[target]) {
                try stack.append(arena, .{ .block = target, .exit = false });
            }
        }
    }

    const order = try arena.alloc(u32, count);
    var order_len: usize = 0;
    var i = postorder.items.len;
    while (i > 0) {
        i -= 1;
        order[order_len] = postorder.items[i];
        order_len += 1;
    }
    for (0..count) |block_index| {
        if (visited[block_index]) continue;
        order[order_len] = @intCast(block_index);
        order_len += 1;
    }
    return order;
}

fn markUse(flow: *BlockFlow, defined: []const bool, vreg: mir.VReg, vcount: usize) void {
    if (vreg >= vcount) return;
    if (!defined[vreg]) {
        flow.use_set[vreg] = true;
    }
}

fn collectFlow(arena: std.mem.Allocator, func: *const mir.Function) ![]BlockFlow {
    const vcount = func.vregs.len;
    const flows = try arena.alloc(BlockFlow, func.blocks.len);

    for (func.blocks, 0..) |block, block_index| {
        const use_set = try arena.alloc(bool, vcount);
        @memset(use_set, false);
        const def_set = try arena.alloc(bool, vcount);
        @memset(def_set, false);
        const live_in = try arena.alloc(bool, vcount);
        @memset(live_in, false);
        const live_out = try arena.alloc(bool, vcount);
        @memset(live_out, false);
        const defined = try arena.alloc(bool, vcount);
        @memset(defined, false);

        var flow = BlockFlow{
            .use_set = use_set,
            .def_set = def_set,
            .live_in = live_in,
            .live_out = live_out,
        };

        for (block.params) |param| {
            if (param >= vcount) return error.MissingSlot;
            def_set[param] = true;
            defined[param] = true;
        }

        for (block.insts) |inst| {
            for (inst.operands) |operand| {
                markUse(&flow, defined, operand, vcount);
            }
            if (inst.addr_index) |index| {
                markUse(&flow, defined, index, vcount);
            }
            switch (inst.extra) {
                .call => |target| switch (target) {
                    .indirect => |vreg| markUse(&flow, defined, vreg, vcount),
                    .symbol => {},
                },
                .edge => |edge| {
                    for (edge.args) |arg| {
                        markUse(&flow, defined, arg, vcount);
                    }
                },
                .brif => |info| {
                    for (info.then_edge.args) |arg| {
                        markUse(&flow, defined, arg, vcount);
                    }
                    for (info.else_edge.args) |arg| {
                        markUse(&flow, defined, arg, vcount);
                    }
                },
                else => {},
            }
            if (inst.dst) |dst| {
                if (dst >= vcount) return error.MissingSlot;
                def_set[dst] = true;
                defined[dst] = true;
            }
        }

        flows[block_index] = flow;
    }
    return flows;
}

fn solveLiveness(func: *const mir.Function, flows: []BlockFlow) !void {
    const vcount = func.vregs.len;
    var changed = true;
    while (changed) {
        changed = false;
        for (func.blocks, 0..) |block, block_index| {
            const flow = &flows[block_index];
            @memset(flow.live_out, false);

            const succs = successorsOf(&block);
            for (succs.targets[0..succs.len]) |target| {
                if (target >= func.blocks.len) return error.InvalidBlock;
                const target_flow = &flows[target];
                for (0..vcount) |v| {
                    if (target_flow.live_in[v]) {
                        flow.live_out[v] = true;
                    }
                }
            }

            for (0..vcount) |v| {
                const next_in = flow.use_set[v] or (flow.live_out[v] and !flow.def_set[v]);
                if (next_in != flow.live_in[v]) {
                    flow.live_in[v] = next_in;
                    changed = true;
                }
            }
        }
    }
}

fn lowerPos(start: []u32, has_start: []bool, vreg: mir.VReg, pos: u32) void {
    if (vreg >= start.len) return;
    if (!has_start[vreg] or pos < start[vreg]) {
        start[vreg] = pos;
        has_start[vreg] = true;
    }
}

fn raiseEnd(end: []u32, vreg: mir.VReg, pos: u32) void {
    if (vreg >= end.len) return;
    if (pos > end[vreg]) {
        end[vreg] = pos;
    }
}

fn markUsePos(operands: []const mir.VReg, pos: u32, end: []u32) void {
    for (operands) |operand| {
        raiseEnd(end, operand, pos);
    }
}

fn collectUsePositions(func: *const mir.Function, layouts: []const BlockLayout, end: []u32) void {
    for (func.blocks, 0..) |block, block_index| {
        const layout = layouts[block_index];
        for (block.insts, 0..) |inst, inst_index| {
            const pos = layout.insts_start + @as(u32, @intCast(inst_index));
            markUsePos(inst.operands, pos, end);
            if (inst.addr_index) |index| {
                raiseEnd(end, index, pos);
            }
            switch (inst.extra) {
                .call => |target| switch (target) {
                    .indirect => |vreg| raiseEnd(end, vreg, pos),
                    .symbol => {},
                },
                .edge => |edge| markUsePos(edge.args, pos, end),
                .brif => |info| {
                    markUsePos(info.then_edge.args, pos, end);
                    markUsePos(info.else_edge.args, pos, end);
                },
                else => {},
            }
        }
    }
}

fn extendPredecessorParams(
    func: *const mir.Function,
    layouts: []const BlockLayout,
    start: []u32,
    has_start: []bool,
    end: []u32,
) !void {
    for (func.blocks, 0..) |block, block_index| {
        const layout = layouts[block_index];
        if (block.insts.len == 0) continue;
        const term = block.insts[block.insts.len - 1];
        switch (term.op) {
            .br => switch (term.extra) {
                .edge => |edge| try extendEdgeParams(func.blocks, edge, layout.edge_pos, start, has_start, end),
                else => {},
            },
            .brif => switch (term.extra) {
                .brif => |info| {
                    try extendEdgeParams(func.blocks, info.then_edge, layout.edge_pos, start, has_start, end);
                    try extendEdgeParams(func.blocks, info.else_edge, layout.edge_pos, start, has_start, end);
                },
                else => {},
            },
            else => {},
        }
    }
}

fn extendEdgeParams(
    blocks: []const mir.Block,
    edge: mir.Edge,
    edge_pos: u32,
    start: []u32,
    has_start: []bool,
    end: []u32,
) !void {
    if (edge.target >= blocks.len) return error.InvalidBlock;
    const target = &blocks[edge.target];
    if (edge.args.len != target.params.len) return error.InvalidEdgeArg;
    for (target.params) |param| {
        lowerPos(start, has_start, param, edge_pos);
        raiseEnd(end, param, edge_pos);
    }
}

fn entryLess(a: Entry, b: Entry) bool {
    if (a.start != b.start) return a.start < b.start;
    if (a.end != b.end) return a.end < b.end;
    return a.vreg < b.vreg;
}

fn sortEntries(entries: []Entry) void {
    var i: usize = 1;
    while (i < entries.len) : (i += 1) {
        var j = i;
        while (j > 0 and entryLess(entries[j], entries[j - 1])) : (j -= 1) {
            const tmp = entries[j];
            entries[j] = entries[j - 1];
            entries[j - 1] = tmp;
        }
    }
}

fn poolIndex(reg: u8, pool: []const u8) ?usize {
    for (pool, 0..) |candidate, i| {
        if (candidate == reg) return i;
    }
    return null;
}

fn markUsed(used: []bool, location: Location, pool: []const u8, comptime is_float: bool) void {
    switch (location) {
        .gpr => |reg| if (!is_float) {
            if (poolIndex(reg, pool)) |index| used[index] = true;
        },
        .fpr => |fpr| if (is_float) {
            if (poolIndex(fpr, pool)) |index| used[index] = true;
        },
        .slot, .unused => {},
    }
}

fn clearUsed(used: []bool, location: Location, pool: []const u8, comptime is_float: bool) void {
    switch (location) {
        .gpr => |reg| if (!is_float) {
            if (poolIndex(reg, pool)) |index| used[index] = false;
        },
        .fpr => |fpr| if (is_float) {
            if (poolIndex(fpr, pool)) |index| used[index] = false;
        },
        .slot, .unused => {},
    }
}

fn crossesCall(start: u32, end: u32, call_positions: []const u32) bool {
    for (call_positions) |call_pos| {
        if (call_pos > start and call_pos < end) return true;
    }
    return false;
}

fn idInPool(reg: u8, pool: []const u8) bool {
    for (pool) |candidate| {
        if (candidate == reg) return true;
    }
    return false;
}

fn locationIsCallee(config: *const mir_target.Config, location: Location) bool {
    return switch (location) {
        .gpr => |reg| idInPool(reg, config.callee_gprs),
        .fpr => |fpr| idInPool(fpr, config.callee_fprs),
        else => false,
    };
}

fn poolLocation(pool: []const u8, pool_index: usize, comptime is_float: bool) Location {
    if (is_float) {
        return .{ .fpr = pool[pool_index] };
    }
    return .{ .gpr = pool[pool_index] };
}

fn findFreePoolIndex(
    pool: []const u8,
    used: []const bool,
    crossing: bool,
    caller_count: usize,
) ?usize {
    if (crossing) {
        var pool_index = caller_count;
        while (pool_index < pool.len) : (pool_index += 1) {
            if (!used[pool_index]) return pool_index;
        }
        return null;
    }

    var pool_index: usize = 0;
    while (pool_index < caller_count and pool_index < pool.len) : (pool_index += 1) {
        if (!used[pool_index]) return pool_index;
    }
    while (pool_index < pool.len) : (pool_index += 1) {
        if (!used[pool_index]) return pool_index;
    }
    return null;
}

fn allocateClass(
    entries: []Entry,
    scratch: []usize,
    func: *const mir.Function,
    call_positions: []const u32,
    config: *const mir_target.Config,
    gpr_pool: []const u8,
    gpr_caller_count: usize,
    forced_reps: []const bool,
    comptime is_float: bool,
) void {
    var used: [256]bool = @splat(false);
    var active_len: usize = 0;
    const pool = if (is_float) config.fpr_pool else gpr_pool;
    const caller_count = if (is_float) config.fpr_caller_count else gpr_caller_count;

    for (entries, 0..) |*entry, entry_index| {
        if (entry.vreg < forced_reps.len and forced_reps[entry.vreg]) {
            entry.location = .slot;
            continue;
        }
        const ty = func.vregs[entry.vreg].ty;
        const wants_fpr = ty.isFloat() or ty.isVector();
        if (ty.isVoid() or wants_fpr != is_float) continue;

        var j: usize = 0;
        while (j < active_len) {
            const active_index = scratch[j];
            if (entries[active_index].end < entry.start) {
                clearUsed(&used, entries[active_index].location, pool, is_float);
                scratch[j] = scratch[active_len - 1];
                active_len -= 1;
            } else {
                j += 1;
            }
        }

        const crossing = crossesCall(entry.start, entry.end, call_positions);

        if (findFreePoolIndex(pool, &used, crossing, caller_count)) |pool_index| {
            entry.location = poolLocation(pool, pool_index, is_float);
            markUsed(&used, entry.location, pool, is_float);
            scratch[active_len] = entry_index;
            active_len += 1;
            continue;
        }

        var candidate_slot: ?usize = null;
        var candidate_end: u32 = 0;
        for (scratch[0..active_len], 0..) |active_index, slot| {
            const candidate = entries[active_index];
            if (crossing) {
                if (!locationIsCallee(config, candidate.location)) continue;
            } else if (crossesCall(candidate.start, candidate.end, call_positions)) {
                continue;
            }
            if (candidate_slot == null or candidate.end > candidate_end or
                (candidate.end == candidate_end and candidate.vreg < entries[scratch[candidate_slot.?]].vreg))
            {
                candidate_slot = slot;
                candidate_end = candidate.end;
            }
        }

        const slot = candidate_slot orelse {
            entry.location = .slot;
            continue;
        };
        const candidate_index = scratch[slot];
        const candidate = &entries[candidate_index];

        if (entry.end >= candidate.end) {
            entry.location = .slot;
            continue;
        }

        const freed = candidate.location;
        clearUsed(&used, freed, pool, is_float);
        candidate.location = .slot;
        scratch[slot] = scratch[active_len - 1];
        active_len -= 1;

        entry.location = freed;
        markUsed(&used, freed, pool, is_float);
        scratch[active_len] = entry_index;
        active_len += 1;
    }
}

fn functionHasCall(func: *const mir.Function) bool {
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op.isCallLike()) return true;
        }
    }
    return false;
}

fn intParamCount(func: *const mir.Function) usize {
    var count: usize = 0;
    for (func.params) |param| {
        if (param >= func.vregs.len) continue;
        const ty = func.vregs[param].ty;
        if (ty.isFloat() or ty.isVoid()) continue;
        count += 1;
    }
    return count;
}

pub fn allocate(arena: std.mem.Allocator, func: *mir.Function, config: *const mir_target.Config) !Alloc {
    return allocateWithOptions(arena, func, config, .{});
}

pub fn allocateWithOptions(
    arena: std.mem.Allocator,
    func: *mir.Function,
    config: *const mir_target.Config,
    options: Options,
) !Alloc {
    if (options.opt_level >= 1) {
        if (try ssa_alloc.tryAllocate(arena, func, config, options.opt_level, options.force_slots)) |alloc| {
            return alloc;
        }
    }
    return allocateLinear(arena, func, config, options.force_slots);
}

fn allocateLinear(
    arena: std.mem.Allocator,
    func: *mir.Function,
    config: *const mir_target.Config,
    force_slots: ?[]const bool,
) !Alloc {
    const vcount = func.vregs.len;
    if (func.entry >= func.blocks.len and func.blocks.len != 0) return error.InvalidBlock;

    const representative = try mir_coalesce.coalesce(arena, func);
    const forced_reps = try arena.alloc(bool, vcount);
    @memset(forced_reps, false);
    if (force_slots) |forced| {
        for (0..vcount) |v| {
            if (v >= forced.len or !forced[v]) continue;
            const rep = representative[v];
            if (rep < forced_reps.len) forced_reps[rep] = true;
            forced_reps[v] = true;
        }
    }
    const skip_alloc = try collectFusedIcmpDsts(arena, func);
    const order = try collectRpo(arena, func);
    const layouts = try arena.alloc(BlockLayout, func.blocks.len);

    var cursor: u32 = 1;
    for (order) |block_index| {
        const block = &func.blocks[block_index];
        const inst_count: u32 = @intCast(block.insts.len);
        const start = cursor;
        const insts_start = start + 1;
        const edge_pos = insts_start + inst_count;
        const end = edge_pos + 1;
        layouts[block_index] = .{
            .start = start,
            .insts_start = insts_start,
            .edge_pos = edge_pos,
            .end = end,
        };
        cursor = end + 1;
    }

    const flows = try collectFlow(arena, func);
    try solveLiveness(func, flows);

    const start = try arena.alloc(u32, vcount);
    @memset(start, 0);
    const has_start = try arena.alloc(bool, vcount);
    @memset(has_start, false);
    const end = try arena.alloc(u32, vcount);
    @memset(end, 0);

    for (func.params) |param| {
        lowerPos(start, has_start, param, 0);
        raiseEnd(end, param, 0);
    }

    for (func.blocks, 0..) |block, block_index| {
        const layout = layouts[block_index];
        for (block.params) |param| {
            lowerPos(start, has_start, param, layout.start);
            raiseEnd(end, param, layout.start);
        }
        for (block.insts, 0..) |inst, inst_index| {
            const pos = layout.insts_start + @as(u32, @intCast(inst_index));
            if (inst.dst) |dst| {
                lowerPos(start, has_start, dst, pos);
                raiseEnd(end, dst, pos);
            }
        }
    }

    collectUsePositions(func, layouts, end);
    try extendPredecessorParams(func, layouts, start, has_start, end);

    for (func.blocks, 0..) |_, block_index| {
        const layout = layouts[block_index];
        const flow = &flows[block_index];
        for (0..vcount) |v| {
            const vreg: mir.VReg = @intCast(v);
            if (flow.live_in[v]) {
                lowerPos(start, has_start, vreg, layout.start);
                raiseEnd(end, vreg, layout.start);
            }
            if (flow.live_out[v]) {
                raiseEnd(end, vreg, layout.end);
            }
        }
    }

    var entries_list: std.ArrayList(Entry) = .empty;
    for (func.vregs, 0..) |info, v| {
        if (info.ty.isVoid()) continue;
        if (!has_start[v]) continue;
        if (skip_alloc[v]) continue;
        const end_pos = @max(end[v], start[v]);
        try entries_list.append(arena, .{
            .vreg = @intCast(v),
            .start = start[v],
            .end = end_pos,
        });
    }

    const entries = try entries_list.toOwnedSlice(arena);
    sortEntries(entries);

    var call_positions: std.ArrayList(u32) = .empty;
    for (func.blocks, 0..) |block, block_index| {
        const layout = layouts[block_index];
        for (block.insts, 0..) |inst, inst_index| {
            if (!inst.op.isCallLike()) continue;
            const pos = layout.insts_start + @as(u32, @intCast(inst_index));
            try call_positions.append(arena, pos);
        }
    }

    const scratch = try arena.alloc(usize, entries.len);
    const use_leaf_pool = !functionHasCall(func) and intParamCount(func) <= 1;
    const pool: []const u8 = if (use_leaf_pool) config.leaf_gpr_pool else config.gpr_pool;
    const caller_count: usize = if (use_leaf_pool) config.leaf_gpr_caller_count else config.gpr_caller_count;
    allocateClass(entries, scratch, func, call_positions.items, config, pool, caller_count, forced_reps, true);
    allocateClass(entries, scratch, func, call_positions.items, config, pool, caller_count, forced_reps, false);

    const locations = try arena.alloc(Location, vcount);
    @memset(locations, .unused);
    for (entries) |entry| {
        locations[entry.vreg] = entry.location;
    }
    for (0..vcount) |v| {
        const rep = representative[v];
        if (rep != v) {
            locations[v] = locations[rep];
        }
    }
    if (force_slots) |forced| {
        for (0..vcount) |v| {
            if (v >= forced.len or !forced[v]) continue;
            locations[v] = .slot;
            const rep = representative[v];
            if (rep < locations.len) locations[rep] = .slot;
        }
        for (forced_reps, 0..) |is_forced, rep| {
            if (is_forced and rep < locations.len) locations[rep] = .slot;
        }
    }

    const callee_used = try arena.alloc(bool, config.callee_gprs.len);
    @memset(callee_used, false);
    const callee_fpr_used = try arena.alloc(bool, config.callee_fprs.len);
    @memset(callee_fpr_used, false);
    for (locations) |location| {
        switch (location) {
            .gpr => |reg| {
                for (config.callee_gprs, 0..) |callee, callee_index| {
                    if (reg == callee) callee_used[callee_index] = true;
                }
            },
            .fpr => |fpr| {
                for (config.callee_fprs, 0..) |callee, callee_index| {
                    if (fpr == callee) callee_fpr_used[callee_index] = true;
                }
            },
            else => {},
        }
    }

    return .{
        .locations = locations,
        .entries = entries,
        .callee_used = callee_used,
        .callee_fpr_used = callee_fpr_used,
        .representative = representative,
    };
}
