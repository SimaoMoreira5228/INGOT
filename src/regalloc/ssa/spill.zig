const std = @import("std");
const mir = @import("../../mir/mod.zig");
const target = @import("../../mir/target.zig");
const ssa_flow = @import("flow.zig");

pub const ClassPools = struct {
    gpr: []const u8,
    fpr: []const u8,
    gpr_callee: usize,
    fpr_callee: usize,
};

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

pub fn useLeafPool(func: *const mir.Function) bool {
    return !functionHasCall(func) and intParamCount(func) <= 1;
}

pub fn usesFpr(ty: mir.MirType) bool {
    return ty.isFloat() or ty.isVector();
}

fn countInPool(pool: []const u8, wanted: []const u8) usize {
    var count: usize = 0;
    for (wanted) |reg| {
        for (pool) |candidate| {
            if (candidate == reg) {
                count += 1;
                break;
            }
        }
    }
    return count;
}

pub fn classPools(func: *const mir.Function, config: *const target.Config) ClassPools {
    const gpr = if (useLeafPool(func)) config.leaf_gpr_pool else config.gpr_pool;
    return .{
        .gpr = gpr,
        .fpr = config.fpr_pool,
        .gpr_callee = countInPool(gpr, config.callee_gprs),
        .fpr_callee = countInPool(config.fpr_pool, config.callee_fprs),
    };
}

fn loopWeight(depth: u32) u64 {
    const capped = @min(depth, 6);
    var weight: u64 = 1;
    for (0..capped) |_| weight *= 10;
    return weight;
}

fn addWeightedUse(
    weights: []u64,
    vreg: mir.VReg,
    weight: u64,
    ignored: []const bool,
) void {
    if (vreg >= weights.len or ignored[vreg]) return;
    weights[vreg] +|= weight;
}

fn addWeightedEdge(
    weights: []u64,
    edge: mir.Edge,
    weight: u64,
    ignored: []const bool,
) void {
    for (edge.args) |arg| {
        addWeightedUse(weights, arg, weight, ignored);
    }
}

fn addWeightedInst(
    weights: []u64,
    inst: mir.Inst,
    weight: u64,
    ignored: []const bool,
) void {
    for (inst.operands) |operand| {
        addWeightedUse(weights, operand, weight, ignored);
    }
    if (inst.addr_index) |index| {
        addWeightedUse(weights, index, weight, ignored);
    }
    switch (inst.extra) {
        .call => |callee| switch (callee) {
            .indirect => |vreg| addWeightedUse(weights, vreg, weight, ignored),
            .symbol => {},
        },
        .edge => |edge| addWeightedEdge(weights, edge, weight, ignored),
        .brif => |info| {
            addWeightedEdge(weights, info.then_edge, weight, ignored);
            addWeightedEdge(weights, info.else_edge, weight, ignored);
        },
        else => {},
    }
}

fn isRematDef(func: *const mir.Function, analysis: *const ssa_flow.Analysis, vreg: usize) bool {
    const def = analysis.defs[vreg];
    if (def.kind != .inst) return false;
    if (def.block >= func.blocks.len) return false;
    const insts = func.blocks[def.block].insts;
    if (def.index >= insts.len) return false;
    const inst = insts[def.index];
    if (!ssa_flow.isRematOp(inst.op)) return false;
    if (inst.operands.len != 0 or inst.addr_index != null) return false;
    return true;
}

fn computeCosts(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    analysis: *const ssa_flow.Analysis,
    opt_level: u8,
    prefer_remat_spill: bool,
) ![]u64 {
    const vcount = analysis.vcount;
    const weights = try arena.alloc(u64, vcount);
    @memset(weights, 0);
    for (func.blocks, 0..) |block, block_index| {
        const weight = loopWeight(analysis.block_depth[block_index]);
        for (block.insts) |inst| {
            addWeightedInst(weights, inst, weight, analysis.ignored);
        }
    }

    const costs = try arena.alloc(u64, vcount);
    for (0..vcount) |v| {
        const start = analysis.start_pos[v];
        const finish = analysis.end_pos[v];
        const span: u64 = if (finish >= start) @as(u64, finish - start) + 1 else 1;
        var cost = (weights[v] *| 1024) / span;
        if (opt_level >= 2 and isRematDef(func, analysis, v)) {
            if (prefer_remat_spill) {
                cost /= 16;
            } else {
                cost *|= 16;
            }
        }
        costs[v] = cost;
    }
    return costs;
}

fn bitHas(words: []const u64, index: usize) bool {
    const word_index = index / 64;
    if (word_index >= words.len) return false;
    return (words[word_index] & (@as(u64, 1) << @intCast(index % 64))) != 0;
}

fn classCount(
    words: []const u64,
    spilled: []const bool,
    is_fpr: []const bool,
    want_fpr: bool,
    skip: ?usize,
    extra: ?usize,
) usize {
    var count: usize = 0;
    for (words, 0..) |word_value, word_index| {
        var word = word_value;
        while (word != 0) {
            const bit: usize = @intCast(@ctz(word));
            word &= word - 1;
            const vreg = word_index * 64 + bit;
            if (vreg >= spilled.len) continue;
            if (skip) |skipped| {
                if (vreg == skipped) continue;
            }
            if (is_fpr[vreg] != want_fpr) continue;
            if (spilled[vreg]) continue;
            count += 1;
        }
    }
    if (extra) |extra_vreg| {
        if (extra_vreg < spilled.len and is_fpr[extra_vreg] == want_fpr and !spilled[extra_vreg]) {
            if (skip == null or skip.? != extra_vreg) {
                if (!bitHas(words, extra_vreg)) count += 1;
            }
        }
    }
    return count;
}

fn pickMin(
    words: []const u64,
    spilled: []const bool,
    is_fpr: []const bool,
    costs: []const u64,
    want_fpr: bool,
    skip: ?usize,
    extra: ?usize,
) ?usize {
    var best: ?usize = null;
    var best_cost: u64 = std.math.maxInt(u64);
    for (words, 0..) |word_value, word_index| {
        var word = word_value;
        while (word != 0) {
            const bit: usize = @intCast(@ctz(word));
            word &= word - 1;
            const vreg = word_index * 64 + bit;
            if (vreg >= spilled.len) continue;
            if (skip) |skipped| {
                if (vreg == skipped) continue;
            }
            if (is_fpr[vreg] != want_fpr or spilled[vreg]) continue;
            if (costs[vreg] < best_cost or (costs[vreg] == best_cost and best != null and vreg < best.?)) {
                best = vreg;
                best_cost = costs[vreg];
            } else if (best == null) {
                best = vreg;
                best_cost = costs[vreg];
            }
        }
    }
    if (extra) |extra_vreg| {
        if (extra_vreg < spilled.len and is_fpr[extra_vreg] == want_fpr and !spilled[extra_vreg]) {
            if ((skip == null or skip.? != extra_vreg) and !bitHas(words, extra_vreg)) {
                if (best == null or costs[extra_vreg] < best_cost or
                    (costs[extra_vreg] == best_cost and extra_vreg < best.?))
                {
                    best = extra_vreg;
                    best_cost = costs[extra_vreg];
                }
            }
        }
    }
    return best;
}

fn spillExcess(
    words: []const u64,
    spilled: []bool,
    is_fpr: []const bool,
    costs: []const u64,
    want_fpr: bool,
    capacity: usize,
    skip: ?usize,
    extra: ?usize,
) bool {
    var changed = false;
    while (classCount(words, spilled, is_fpr, want_fpr, skip, extra) > capacity) {
        const victim = pickMin(words, spilled, is_fpr, costs, want_fpr, skip, extra) orelse {
            forceSpill(words, spilled, is_fpr, want_fpr, skip, extra);
            changed = true;
            break;
        };
        if (spilled[victim]) break;
        spilled[victim] = true;
        changed = true;
    }
    return changed;
}

fn forceSpill(
    words: []const u64,
    spilled: []bool,
    is_fpr: []const bool,
    want_fpr: bool,
    skip: ?usize,
    extra: ?usize,
) void {
    for (words, 0..) |word_value, word_index| {
        var word = word_value;
        while (word != 0) {
            const bit: usize = @intCast(@ctz(word));
            word &= word - 1;
            const vreg = word_index * 64 + bit;
            if (vreg >= spilled.len) continue;
            if (skip) |skipped| {
                if (vreg == skipped) continue;
            }
            if (is_fpr[vreg] == want_fpr) spilled[vreg] = true;
        }
    }
    if (extra) |extra_vreg| {
        if (extra_vreg < spilled.len and is_fpr[extra_vreg] == want_fpr) {
            if (skip == null or skip.? != extra_vreg) spilled[extra_vreg] = true;
        }
    }
}

fn canShareForUse(
    func: *const mir.Function,
    analysis: *const ssa_flow.Analysis,
    inst: mir.Inst,
    live_before: ssa_flow.Bits,
    live_after: ssa_flow.Bits,
    use_vreg: mir.VReg,
    dst: mir.VReg,
    spilled: []const bool,
) bool {
    if (use_vreg >= spilled.len or spilled[use_vreg]) return false;
    if (analysis.ignored[use_vreg] or use_vreg == dst) return false;
    if (!ssa_flow.sameType(func.vregs[dst].ty, func.vregs[use_vreg].ty)) return false;
    if (!live_before.has(use_vreg)) return false;
    if (!ssa_flow.aliasSafe(&inst, use_vreg)) return false;
    if (ssa_flow.isCopyOp(inst.op) and inst.operands.len == 1 and inst.operands[0] == use_vreg) {
        return true;
    }
    return !live_after.has(use_vreg);
}

fn canShareDef(
    func: *const mir.Function,
    analysis: *const ssa_flow.Analysis,
    inst: mir.Inst,
    live_before: ssa_flow.Bits,
    live_after: ssa_flow.Bits,
    dst: mir.VReg,
    spilled: []const bool,
) bool {
    if (dst >= spilled.len or spilled[dst] or analysis.ignored[dst]) return false;
    for (inst.operands) |operand| {
        if (canShareForUse(func, analysis, inst, live_before, live_after, operand, dst, spilled)) {
            return true;
        }
    }
    if (inst.addr_index) |index| {
        if (canShareForUse(func, analysis, inst, live_before, live_after, index, dst, spilled)) {
            return true;
        }
    }
    return switch (inst.extra) {
        .call => |target_value| switch (target_value) {
            .indirect => |callee| canShareForUse(
                func,
                analysis,
                inst,
                live_before,
                live_after,
                callee,
                dst,
                spilled,
            ),
            .symbol => false,
        },
        else => false,
    };
}

fn forcedAt(forced: ?[]const bool, index: usize) bool {
    const flags = forced orelse return false;
    if (index >= flags.len) return false;
    return flags[index];
}

pub fn reducePressure(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    analysis: *const ssa_flow.Analysis,
    config: *const target.Config,
    opt_level: u8,
    prefer_remat_spill: bool,
    forced: ?[]const bool,
) ![]bool {
    const vcount = analysis.vcount;
    const spilled = try arena.alloc(bool, vcount);
    @memset(spilled, false);
    for (0..vcount) |v| {
        if (forcedAt(forced, v)) spilled[v] = true;
    }
    const is_fpr = try arena.alloc(bool, vcount);
    for (func.vregs, 0..) |info, index| {
        is_fpr[index] = usesFpr(info.ty);
    }
    const costs = try computeCosts(arena, func, analysis, opt_level, prefer_remat_spill);
    const pools = classPools(func, config);
    const gpr_capacity = pools.gpr.len;
    const fpr_capacity = pools.fpr.len;

    var changed = true;
    while (changed) {
        changed = false;
        for (func.blocks, 0..) |block, block_index| {
            const entry_words = analysis.entryLive(@intCast(block_index)).words;
            if (spillExcess(entry_words, spilled, is_fpr, costs, false, gpr_capacity, null, null)) {
                changed = true;
            }
            if (spillExcess(entry_words, spilled, is_fpr, costs, true, fpr_capacity, null, null)) {
                changed = true;
            }

            for (block.insts, 0..) |inst, inst_index| {
                const before = analysis.liveBefore(@intCast(block_index), @intCast(inst_index));
                if (spillExcess(before.words, spilled, is_fpr, costs, false, gpr_capacity, null, null)) {
                    changed = true;
                }
                if (spillExcess(before.words, spilled, is_fpr, costs, true, fpr_capacity, null, null)) {
                    changed = true;
                }

                if (inst_index + 1 < block.insts.len) {
                    const after = analysis.liveBefore(
                        @intCast(block_index),
                        @intCast(inst_index + 1),
                    );
                    if (inst.dst) |dst| {
                        if (dst < vcount and !analysis.ignored[dst]) {
                            const share = canShareDef(
                                func,
                                analysis,
                                inst,
                                before,
                                after,
                                dst,
                                spilled,
                            );
                            if (!share) {
                                const dst_fpr = is_fpr[dst];
                                const capacity = if (dst_fpr) fpr_capacity else gpr_capacity;
                                if (spillExcess(
                                    before.words,
                                    spilled,
                                    is_fpr,
                                    costs,
                                    dst_fpr,
                                    capacity,
                                    null,
                                    dst,
                                )) {
                                    changed = true;
                                }
                            }
                        }
                    }
                    if (inst.op == .call) {
                        const skip: ?usize = if (inst.dst) |dst| @intCast(dst) else null;
                        if (spillExcess(
                            after.words,
                            spilled,
                            is_fpr,
                            costs,
                            false,
                            pools.gpr_callee,
                            skip,
                            null,
                        )) {
                            changed = true;
                        }
                        if (spillExcess(
                            after.words,
                            spilled,
                            is_fpr,
                            costs,
                            true,
                            pools.fpr_callee,
                            skip,
                            null,
                        )) {
                            changed = true;
                        }
                    }
                }
            }
        }
    }

    return spilled;
}
