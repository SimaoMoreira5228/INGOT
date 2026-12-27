const std = @import("std");
const mir = @import("../../mir/mod.zig");
const target = @import("../../mir/target.zig");
const mir_flow = @import("../../mir/flow.zig");
const aliasing = @import("aliasing.zig");
const ssa_flow = @import("flow.zig");
const Points = @import("points.zig").Points;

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

pub fn classPools(arena: std.mem.Allocator, func: *const mir.Function, config: *const target.Config) !ClassPools {
    const base = if (useLeafPool(func)) config.leaf_gpr_pool else config.gpr_pool;
    const gpr = try std.mem.concat(arena, u8, &.{ base, config.scratch_pool });
    return .{
        .gpr = gpr,
        .fpr = config.fpr_pool,
        .gpr_callee = countInPool(gpr, config.callee_gprs),
        .fpr_callee = countInPool(config.fpr_pool, config.callee_fprs),
    };
}

// NOTE: register numbers of 32 and up have no bit, and are never destroyed.
pub fn regBit(reg: u8) u32 {
    return if (reg < 32) @as(u32, 1) << @intCast(reg) else 0;
}

pub fn clobbered(func: *const mir.Function, config: *const target.Config, inst: mir.Inst) u32 {
    const query = config.clobbers orelse return 0;
    var pool: u32 = 0;
    for (config.scratch_pool) |reg| pool |= regBit(reg);
    if (pool == 0) return 0;
    return query(func, inst) & pool;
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
    if (!aliasing.isRematOp(inst.op)) return false;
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

const Victim = struct {
    cost: u64,
    vreg: mir.VReg,

    fn order(_: void, a: Victim, b: Victim) std.math.Order {
        if (a.cost != b.cost) return std.math.order(a.cost, b.cost);
        return std.math.order(a.vreg, b.vreg);
    }
};

const Queue = std.PriorityQueue(Victim, void, Victim.order);

const Class = struct {
    queue: Queue = .empty,
    armed: bool = false,
    unspilled: usize = 0,
};

const Pressure = struct {
    arena: std.mem.Allocator,
    live: mir_flow.LiveSet,
    spilled: []bool,
    is_fpr: []const bool,
    costs: []const u64,
    classes: [2]Class = @splat(.{}),
    changed: bool = false,

    fn clear(self: *Pressure) !void {
        try self.live.reset(&.{});
        for (&self.classes) |*class| {
            class.queue.items.len = 0;
            class.armed = false;
            class.unspilled = 0;
        }
    }

    fn add(self: *Pressure, vreg: mir.VReg) !void {
        if (self.live.has(vreg)) return;
        try self.live.add(vreg);
        if (self.spilled[vreg]) return;

        const class = &self.classes[@intFromBool(self.is_fpr[vreg])];
        class.unspilled += 1;
        if (class.armed) try class.queue.push(self.arena, .{ .cost = self.costs[vreg], .vreg = vreg });
    }

    fn remove(self: *Pressure, vreg: mir.VReg) void {
        if (!self.live.has(vreg)) return;
        self.live.remove(vreg);
        if (!self.spilled[vreg]) self.classes[@intFromBool(self.is_fpr[vreg])].unspilled -= 1;
    }

    fn cheapest(self: *Pressure, class: *Class) ?Victim {
        while (class.queue.peek()) |victim| {
            if (self.live.has(victim.vreg) and !self.spilled[victim.vreg]) return victim;
            _ = class.queue.pop();
        }
        return null;
    }

    // NOTE: `skip` is live but not counted, and `extra` is counted whether or not it is live.
    fn spillExcess(self: *Pressure, want_fpr: bool, capacity: usize, skip: ?mir.VReg, extra: ?mir.VReg) !void {
        const class = &self.classes[@intFromBool(want_fpr)];
        while (true) {
            var count = class.unspilled;
            if (skip) |vreg| {
                if (self.live.has(vreg) and !self.spilled[vreg] and self.is_fpr[vreg] == want_fpr) count -= 1;
            }

            var added: ?mir.VReg = null;
            if (extra) |vreg| {
                if (!self.live.has(vreg) and !self.spilled[vreg] and self.is_fpr[vreg] == want_fpr) {
                    added = vreg;
                    count += 1;
                }
            }

            if (count <= capacity) return;

            if (!class.armed) {
                class.armed = true;
                for (self.live.items.items) |vreg| {
                    if (self.spilled[vreg] or self.is_fpr[vreg] != want_fpr) continue;
                    try class.queue.push(self.arena, .{ .cost = self.costs[vreg], .vreg = vreg });
                }
            }

            var best = self.cheapest(class);
            var skipped: ?Victim = null;
            if (best != null and skip != null and best.?.vreg == skip.?) {
                skipped = class.queue.pop();
                best = self.cheapest(class);
            }
            if (skipped) |victim| try class.queue.push(self.arena, victim);

            if (added) |vreg| {
                const offered = Victim{ .cost = self.costs[vreg], .vreg = vreg };
                if (best == null or Victim.order({}, offered, best.?) == .lt) best = offered;
            }

            const victim = (best orelse return).vreg;
            self.spilled[victim] = true;
            if (self.live.has(victim)) class.unspilled -= 1;
            self.changed = true;
        }
    }
};

const Walk = struct {
    func: *const mir.Function,
    analysis: *const ssa_flow.Analysis,
    config: *const target.Config,
    pools: ClassPools,
    points: Points,
    pressure: Pressure,
    dying_pos: u32 = 0,

    fn canShareForUse(self: *const Walk, at: u32, index: usize, use_vreg: mir.VReg) bool {
        const inst = &self.func.blocks[at].insts[index];
        const dst = inst.dst.?;
        if (use_vreg == dst or self.pressure.spilled[use_vreg] or self.analysis.ignored[use_vreg]) return false;
        if (!aliasing.sameType(self.func.vregs[dst].ty, self.func.vregs[use_vreg].ty)) return false;
        if (!self.pressure.live.has(use_vreg)) return false;
        if (!aliasing.aliasSafe(inst, use_vreg)) return false;
        if (aliasing.isCopyOp(inst.op) and inst.operands.len == 1 and inst.operands[0] == use_vreg) return true;
        return self.points.dies(use_vreg, at, index);
    }

    fn canShareDef(self: *const Walk, at: u32, index: usize) bool {
        const inst = &self.func.blocks[at].insts[index];
        if (self.pressure.spilled[inst.dst.?]) return false;

        for (inst.operands) |operand| {
            if (self.canShareForUse(at, index, operand)) return true;
        }

        if (inst.addr_index) |address| {
            if (self.canShareForUse(at, index, address)) return true;
        }

        return switch (inst.extra) {
            .call => |target_value| switch (target_value) {
                .indirect => |callee| self.canShareForUse(at, index, callee),
                .symbol => false,
            },
            else => false,
        };
    }

    pub fn use(self: *Walk, vreg: mir.VReg) error{}!void {
        if (self.points.last[vreg] == self.dying_pos) self.pressure.remove(vreg);
    }

    fn block(self: *Walk, index: u32) !void {
        const current = &self.func.blocks[index];
        const flow = &self.analysis.live[index];
        const pressure = &self.pressure;
        const is_entry = index == self.func.entry;
        const gpr_capacity = self.pools.gpr.len;
        const fpr_capacity = self.pools.fpr.len;

        try pressure.clear();
        for (flow.live_in) |vreg| try pressure.add(vreg);
        for (current.params) |param| try pressure.add(param);
        if (is_entry) {
            for (self.func.params) |param| try pressure.add(param);
        }

        try pressure.spillExcess(false, gpr_capacity, null, null);
        try pressure.spillExcess(true, fpr_capacity, null, null);

        self.points.scan(self.func, index, flow.live_out);
        const start = self.points.starts[index];
        for (current.params) |param| {
            if (!self.points.usedAfter(self.func, param, index, start)) pressure.remove(param);
        }
        if (is_entry) {
            for (self.func.params) |param| {
                if (!self.points.usedAfter(self.func, param, index, start)) pressure.remove(param);
            }
        }

        for (current.insts, 0..) |inst, inst_index| {
            const free_gprs = gpr_capacity - @popCount(clobbered(self.func, self.config, inst));
            try pressure.spillExcess(false, free_gprs, null, null);
            try pressure.spillExcess(true, fpr_capacity, null, null);

            const has_next = inst_index + 1 < current.insts.len;
            const defined: ?mir.VReg = if (inst.dst) |dst| (if (self.analysis.ignored[dst]) null else dst) else null;
            if (has_next) {
                if (defined) |dst| {
                    if (!self.canShareDef(index, inst_index)) {
                        const dst_fpr = pressure.is_fpr[dst];
                        const capacity = if (dst_fpr) fpr_capacity else free_gprs;
                        try pressure.spillExcess(dst_fpr, capacity, null, dst);
                    }
                }
            }

            self.dying_pos = self.points.usePos(index, inst_index);
            try mir_flow.visitUses(inst, .{}, self);
            if (defined) |dst| {
                const def_pos = self.points.defPos(index, inst_index);
                if (self.points.usedAfter(self.func, dst, index, def_pos)) try pressure.add(dst);
            }

            if (has_next and inst.op == .call) {
                try pressure.spillExcess(false, self.pools.gpr_callee, inst.dst, null);
                try pressure.spillExcess(true, self.pools.fpr_callee, inst.dst, null);
            }
        }
    }
};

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

    var walk = Walk{
        .func = func,
        .analysis = analysis,
        .config = config,
        .pools = try classPools(arena, func, config),
        .points = try Points.init(arena, func, analysis.rpo),
        .pressure = .{
            .arena = arena,
            .live = try mir_flow.LiveSet.init(arena, vcount),
            .spilled = spilled,
            .is_fpr = is_fpr,
            .costs = try computeCosts(arena, func, analysis, opt_level, prefer_remat_spill),
        },
    };

    walk.pressure.changed = true;
    while (walk.pressure.changed) {
        walk.pressure.changed = false;
        for (0..func.blocks.len) |block_index| {
            try walk.block(@intCast(block_index));
        }
    }

    return spilled;
}
