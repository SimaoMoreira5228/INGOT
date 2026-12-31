const std = @import("std");
const mir = @import("../../mir/mod.zig");
const mir_flow = @import("../../mir/flow.zig");
const target = @import("../../mir/target.zig");
const aliasing = @import("aliasing.zig");
const ssa_alloc = @import("alloc.zig");
const ssa_flow = @import("flow.zig");
const ssa_ranges = @import("ranges.zig");
const ssa_slots = @import("slots.zig");
const ssa_spill = @import("spill.zig");
const Points = @import("points.zig").Points;

const Location = ssa_alloc.Location;
const Entry = ssa_alloc.Entry;
const Alloc = ssa_alloc.Alloc;
const Ranges = ssa_ranges.Ranges;

fn poolIndex(reg: u8, pool: []const u8) ?usize {
    for (pool, 0..) |candidate, index| {
        if (candidate == reg) return index;
    }
    return null;
}

fn isCalleeReg(config: *const target.Config, is_fpr: bool, reg: u8) bool {
    const callee = if (is_fpr) config.callee_fprs else config.callee_gprs;
    for (callee) |candidate| {
        if (candidate == reg) return true;
    }
    return false;
}

fn regLocation(is_fpr: bool, reg: u8) Location {
    if (is_fpr) return .{ .fpr = reg };
    return .{ .gpr = reg };
}

fn appendPref(
    arena: std.mem.Allocator,
    prefs: []std.ArrayList(mir.VReg),
    from: usize,
    to: usize,
    active: []const bool,
) !void {
    if (from >= prefs.len or to >= prefs.len) return;
    if (from == to or !active[from] or !active[to]) return;
    try prefs[from].append(arena, @intCast(to));
}

fn buildPreferences(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    analysis: *const ssa_flow.Analysis,
    ranges: *const Ranges,
    active: []const bool,
) ![]std.ArrayList(mir.VReg) {
    const vcount = analysis.vcount;
    const prefs = try arena.alloc(std.ArrayList(mir.VReg), vcount);
    for (prefs) |*list| list.* = .empty;

    // NOTE: edges first, as a missed one costs a move on every pass while an operand costs one once.
    for (func.blocks) |block| {
        if (block.insts.len == 0) continue;
        const term = block.insts[block.insts.len - 1];
        switch (term.op) {
            .br => switch (term.extra) {
                .edge => |edge| try addEdgePrefs(
                    arena,
                    func,
                    analysis,
                    ranges,
                    active,
                    prefs,
                    edge,
                ),
                else => {},
            },
            .brif => switch (term.extra) {
                .brif => |info| {
                    try addEdgePrefs(arena, func, analysis, ranges, active, prefs, info.then_edge);
                    try addEdgePrefs(arena, func, analysis, ranges, active, prefs, info.else_edge);
                },
                else => {},
            },
            else => {},
        }
    }

    for (func.blocks) |block| {
        for (block.insts) |inst| {
            const dst = inst.dst orelse continue;
            if (dst >= vcount or !active[dst]) continue;
            for (inst.operands) |operand| {
                if (operand >= vcount) continue;
                if (!aliasing.shareable(&inst, func.vregs[dst].ty, func.vregs[operand].ty)) continue;
                if (ranges.interfere(dst, operand)) continue;
                if (!aliasing.aliasSafe(&inst, operand)) continue;
                try appendPref(arena, prefs, dst, operand, active);
            }
            if (inst.addr_index) |index| {
                if (index < vcount and
                    aliasing.sameType(func.vregs[dst].ty, func.vregs[index].ty) and
                    !ranges.interfere(dst, index) and
                    aliasing.aliasSafe(&inst, index))
                {
                    try appendPref(arena, prefs, dst, index, active);
                }
            }
            switch (inst.extra) {
                .call => |target_value| switch (target_value) {
                    .indirect => |callee| {
                        if (callee < vcount and
                            aliasing.sameType(func.vregs[dst].ty, func.vregs[callee].ty) and
                            !ranges.interfere(dst, callee) and
                            aliasing.aliasSafe(&inst, callee))
                        {
                            try appendPref(arena, prefs, dst, callee, active);
                        }
                    },
                    .symbol => {},
                },
                else => {},
            }
        }
    }
    return prefs;
}

fn addEdgePrefs(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    analysis: *const ssa_flow.Analysis,
    ranges: *const Ranges,
    active: []const bool,
    prefs: []std.ArrayList(mir.VReg),
    edge: mir.Edge,
) !void {
    if (edge.target >= func.blocks.len) return;
    const target_block = &func.blocks[edge.target];
    if (edge.args.len != target_block.params.len) return;
    for (edge.args, 0..) |arg, index| {
        const param = target_block.params[index];
        if (arg >= analysis.vcount or param >= analysis.vcount) continue;
        if (!aliasing.sameType(func.vregs[arg].ty, func.vregs[param].ty)) continue;
        if (ranges.interfere(arg, param)) continue;
        try appendPref(arena, prefs, param, arg, active);
        try appendPref(arena, prefs, arg, param, active);
    }
}

fn argumentHints(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    config: *const target.Config,
    vcount: usize,
) ![]?u8 {
    const hints = try arena.alloc(?u8, vcount);
    @memset(hints, null);
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .call) continue;
            hintInOrder(func, config, hints, inst.operands);
        }
    }
    hintInOrder(func, config, hints, func.params);
    return hints;
}

fn hintInOrder(func: *const mir.Function, config: *const target.Config, hints: []?u8, values: []const mir.VReg) void {
    var next: usize = 0;
    for (values) |vreg| {
        if (vreg >= hints.len) return;
        if (ssa_spill.usesFpr(func.vregs[vreg].ty)) continue;
        if (next >= config.int_arg_regs.len) return;
        hints[vreg] = config.int_arg_regs[next];
        next += 1;
    }
}

// NOTE: the values joined to a hinted one by a copy want the same register, and the first of them to
// be coloured decides it for the rest.
fn spreadHints(hints: []?u8, prefs: []const std.ArrayList(mir.VReg), crossing: []const bool) void {
    var changed = true;
    while (changed) {
        changed = false;
        for (hints, prefs, crossing) |hinted, partners, crosses| {
            const hint = hinted orelse continue;
            if (crosses) continue;
            for (partners.items) |partner| {
                if (hints[partner] != null or crossing[partner]) continue;
                hints[partner] = hint;
                changed = true;
            }
        }
    }
}

fn tryHint(hint: ?u8, pool: []const u8, used: []const bool) ?Location {
    const reg = hint orelse return null;
    const index = poolIndex(reg, pool) orelse return null;
    if (used[index]) return null;
    return .{ .gpr = reg };
}

fn tryPreferred(
    prefs: []const mir.VReg,
    vcount: usize,
    locations: []const Location,
    is_fpr: bool,
    crossing: bool,
    config: *const target.Config,
    pool: []const u8,
    used: []const bool,
) ?Location {
    for (prefs) |partner| {
        if (partner >= vcount) continue;
        const location = locations[partner];
        const reg: u8 = if (is_fpr) switch (location) {
            .fpr => |value| value,
            else => continue,
        } else switch (location) {
            .gpr => |value| value,
            else => continue,
        };
        if (crossing and !isCalleeReg(config, is_fpr, reg)) continue;
        const index = poolIndex(reg, pool) orelse continue;
        if (used[index]) continue;
        if (is_fpr) return .{ .fpr = reg };
        return .{ .gpr = reg };
    }
    return null;
}

fn pickFreshColor(
    config: *const target.Config,
    is_fpr: bool,
    crossing: bool,
    pool: []const u8,
    used: []const bool,
) ?Location {
    if (crossing) {
        for (pool, 0..) |reg, index| {
            if (!isCalleeReg(config, is_fpr, reg)) continue;
            if (used[index]) continue;
            return regLocation(is_fpr, reg);
        }
        return null;
    }
    for (pool, 0..) |reg, index| {
        if (isCalleeReg(config, is_fpr, reg)) continue;
        if (used[index]) continue;
        return regLocation(is_fpr, reg);
    }
    for (pool, 0..) |reg, index| {
        if (!isCalleeReg(config, is_fpr, reg)) continue;
        if (used[index]) continue;
        return regLocation(is_fpr, reg);
    }
    return null;
}

const Coloring = struct {
    func: *const mir.Function,
    analysis: *const ssa_flow.Analysis,
    config: *const target.Config,
    pools: ssa_spill.ClassPools,
    spilled: []const bool,
    active: []const bool,
    locations: []Location,
    prefs: []const std.ArrayList(mir.VReg),
    hints: []const ?u8,
    ranges: Ranges,
    points: Points,
    used: []bool,
    held: []u32,
    stamp: u32 = 0,
    holders: [2][256]u32 = undefined,
    dying_pos: u32 = 0,

    fn clear(self: *Coloring) void {
        self.stamp += 1;
        self.holders = @splat(@splat(0));
    }

    fn holderCount(self: *Coloring, vreg: mir.VReg) ?*u32 {
        return switch (self.locations[vreg]) {
            .gpr => |reg| &self.holders[0][reg],
            .fpr => |reg| &self.holders[1][reg],
            .slot, .unused => null,
        };
    }

    fn hold(self: *Coloring, vreg: mir.VReg) void {
        if (self.held[vreg] == self.stamp) return;
        const count = self.holderCount(vreg) orelse return;
        self.held[vreg] = self.stamp;
        count.* += 1;
    }

    fn release(self: *Coloring, vreg: mir.VReg) void {
        if (self.held[vreg] != self.stamp) return;
        self.held[vreg] = 0;
        self.holderCount(vreg).?.* -= 1;
    }

    fn assign(self: *Coloring, vreg: mir.VReg) void {
        if (!self.active[vreg] or self.spilled[vreg]) return;

        const is_fpr = ssa_spill.usesFpr(self.func.vregs[vreg].ty);
        const pool = if (is_fpr) self.pools.fpr else self.pools.gpr;
        if (pool.len == 0) {
            self.locations[vreg] = .slot;
            return;
        }

        const used = self.used[0..pool.len];
        for (pool, used) |reg, *taken| {
            taken.* = self.holders[@intFromBool(is_fpr)][reg] != 0;
            if (!is_fpr and self.ranges.forbidden[vreg] & ssa_spill.regBit(reg) != 0) taken.* = true;
        }

        self.locations[vreg] = self.pick(vreg, is_fpr, pool, used);
    }

    fn pick(self: *const Coloring, vreg: mir.VReg, is_fpr: bool, pool: []const u8, used: []const bool) Location {
        const crossing = self.ranges.call_crossing[vreg];
        // NOTE: a partner's register saves one copy, and the argument register saves the one at the call.
        if (!is_fpr and !crossing) {
            if (tryHint(self.hints[vreg], pool, used)) |location| return location;
        }

        const preferred = tryPreferred(
            self.prefs[vreg].items,
            self.analysis.vcount,
            self.locations,
            is_fpr,
            crossing,
            self.config,
            pool,
            used,
        );
        if (preferred) |location| return location;

        return pickFreshColor(self.config, is_fpr, crossing, pool, used) orelse .slot;
    }

    pub fn use(self: *Coloring, vreg: mir.VReg) error{}!void {
        if (self.points.last[vreg] == self.dying_pos) self.release(vreg);
    }

    fn releaseIfClean(self: *Coloring, inst: *const mir.Inst, vreg: mir.VReg) void {
        if (self.points.last[vreg] != self.dying_pos) return;
        if (aliasing.clashesWithDst(self.func.vregs, inst, vreg)) return;
        self.release(vreg);
    }

    fn define(self: *Coloring, block: u32, index: usize) !void {
        const inst = &self.func.blocks[block].insts[index];
        const dst = inst.dst.?;

        for (inst.operands) |operand| self.releaseIfClean(inst, operand);
        if (inst.addr_index) |address| self.releaseIfClean(inst, address);
        switch (inst.extra) {
            .call => |callee_target| switch (callee_target) {
                .indirect => |callee| self.releaseIfClean(inst, callee),
                .symbol => {},
            },
            else => {},
        }

        var exempt: ?*u32 = null;
        if (aliasing.copiedSource(self.func.vregs, inst)) |source| {
            if (self.held[source] == self.stamp and !self.ranges.liveIntoSameBlock(dst, source)) {
                exempt = self.holderCount(source);
            }
        }

        if (exempt) |count| count.* -= 1;
        self.assign(dst);
        if (exempt) |count| count.* += 1;

        try mir_flow.visitUses(inst.*, .{}, self);
        if (self.points.usedAfter(self.func, dst, block, self.points.defPos(block, index))) self.hold(dst);
    }

    fn colorBlock(self: *Coloring, block: u32) !void {
        const current = &self.func.blocks[block];
        const flow = &self.analysis.live[block];
        const is_entry = block == self.func.entry;

        self.clear();
        for (flow.live_in) |vreg| self.hold(vreg);
        if (is_entry) {
            for (self.func.params) |param| self.hold(param);
        }

        for (current.params) |param| {
            self.assign(param);
            self.hold(param);
        }

        self.points.scan(self.func, block, flow.live_out);
        const start = self.points.starts[block];
        for (current.params) |param| {
            if (!self.points.usedAfter(self.func, param, block, start)) self.release(param);
        }
        if (is_entry) {
            for (self.func.params) |param| {
                if (!self.points.usedAfter(self.func, param, block, start)) self.release(param);
            }
        }

        for (current.insts, 0..) |inst, index| {
            self.dying_pos = self.points.usePos(block, index);
            const dst = inst.dst orelse {
                try mir_flow.visitUses(inst, .{}, self);
                continue;
            };

            if (self.analysis.ignored[dst]) {
                try mir_flow.visitUses(inst, .{}, self);
                continue;
            }

            try self.define(block, index);
        }
    }
};

pub fn color(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    analysis: *const ssa_flow.Analysis,
    spilled: []const bool,
    config: *const target.Config,
) !Alloc {
    const vcount = analysis.vcount;
    const locations = try arena.alloc(Location, vcount);
    @memset(locations, .unused);
    const active = try arena.alloc(bool, vcount);
    @memset(active, false);
    for (0..vcount) |v| {
        if (analysis.ignored[v]) continue;
        if (analysis.defs[v].kind == .dead) continue;
        if (func.vregs[v].ty.isVoid()) continue;
        active[v] = true;
        if (spilled[v]) locations[v] = .slot;
    }

    var points = try Points.init(arena, func, analysis.rpo);
    const ranges = try ssa_ranges.build(arena, func, analysis, config, &points);
    const pools = try ssa_spill.classPools(arena, func, config);
    const held = try arena.alloc(u32, vcount);
    @memset(held, 0);

    const prefs = try buildPreferences(arena, func, analysis, &ranges, active);
    const hints = try argumentHints(arena, func, config, vcount);
    spreadHints(hints, prefs, ranges.call_crossing);

    var coloring = Coloring{
        .func = func,
        .analysis = analysis,
        .config = config,
        .pools = pools,
        .spilled = spilled,
        .active = active,
        .locations = locations,
        .prefs = prefs,
        .hints = hints,
        .ranges = ranges,
        .points = points,
        .used = try arena.alloc(bool, @max(pools.gpr.len, pools.fpr.len)),
        .held = held,
    };

    coloring.clear();
    for (func.params) |param| {
        coloring.assign(param);
        coloring.hold(param);
    }
    for (analysis.dominators.preorder) |block| {
        try coloring.colorBlock(block);
    }

    const callee_used = try arena.alloc(bool, config.callee_gprs.len);
    @memset(callee_used, false);
    const callee_fpr_used = try arena.alloc(bool, config.callee_fprs.len);
    @memset(callee_fpr_used, false);
    for (locations, 0..) |location, v| {
        if (!active[v]) continue;
        switch (location) {
            .gpr => |reg| {
                for (config.callee_gprs, 0..) |callee, index| {
                    if (reg == callee) callee_used[index] = true;
                }
            },
            .fpr => |reg| {
                for (config.callee_fprs, 0..) |callee, index| {
                    if (reg == callee) callee_fpr_used[index] = true;
                }
            },
            else => {},
        }
    }

    var entry_list: std.ArrayList(Entry) = .empty;
    for (0..vcount) |v| {
        if (!active[v]) continue;
        const start = analysis.start_pos[v];
        const finish = @max(analysis.end_pos[v], start);
        try entry_list.append(arena, .{
            .vreg = @intCast(v),
            .start = start,
            .end = finish,
            .location = locations[v],
        });
    }
    const entries = try entry_list.toOwnedSlice(arena);
    std.mem.sort(Entry, entries, {}, Entry.earlier);

    const representative = try arena.alloc(mir.VReg, vcount);
    for (representative, 0..) |*rep, index| {
        rep.* = @intCast(index);
    }

    try ssa_slots.shareSlots(arena, func, analysis, &ranges, locations, representative);

    return .{
        .locations = locations,
        .entries = entries,
        .callee_used = callee_used,
        .callee_fpr_used = callee_fpr_used,
        .representative = representative,
    };
}
