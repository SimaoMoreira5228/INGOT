const std = @import("std");
const mir = @import("../../mir/mod.zig");
const target = @import("../../mir/target.zig");
const ssa_flow = @import("flow.zig");
const ssa_spill = @import("spill.zig");
const ssa_rewrite = @import("rewrite.zig");

pub const Location = union(enum) {
    gpr: u8,
    fpr: u8,
    slot,
    unused,
};

pub const Entry = struct {
    vreg: mir.VReg,
    start: u32,
    end: u32,
    location: Location = .slot,
};

pub const Alloc = struct {
    locations: []Location,
    entries: []Entry,
    callee_used: []bool,
    callee_fpr_used: []bool,
    representative: []mir.VReg,
};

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
    for (prefs[from].items) |existing| {
        if (existing == @as(mir.VReg, @intCast(to))) return;
    }
    try prefs[from].append(arena, @intCast(to));
}

fn buildPreferences(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    analysis: *const ssa_flow.Analysis,
    active: []const bool,
) ![]std.ArrayList(mir.VReg) {
    const vcount = analysis.vcount;
    const prefs = try arena.alloc(std.ArrayList(mir.VReg), vcount);
    for (prefs) |*list| list.* = .empty;

    for (func.blocks) |block| {
        for (block.insts) |inst| {
            const dst = inst.dst orelse continue;
            if (dst >= vcount or !active[dst]) continue;
            for (inst.operands) |operand| {
                if (operand >= vcount) continue;
                if (!ssa_flow.shareable(&inst, func.vregs[dst].ty, func.vregs[operand].ty)) continue;
                if (analysis.interference.has(dst, operand)) continue;
                if (!ssa_flow.aliasSafe(&inst, operand)) continue;
                try appendPref(arena, prefs, dst, operand, active);
            }
            if (inst.addr_index) |index| {
                if (index < vcount and
                    ssa_flow.sameType(func.vregs[dst].ty, func.vregs[index].ty) and
                    !analysis.interference.has(dst, index) and
                    ssa_flow.aliasSafe(&inst, index))
                {
                    try appendPref(arena, prefs, dst, index, active);
                }
            }
            switch (inst.extra) {
                .call => |target_value| switch (target_value) {
                    .indirect => |callee| {
                        if (callee < vcount and
                            ssa_flow.sameType(func.vregs[dst].ty, func.vregs[callee].ty) and
                            !analysis.interference.has(dst, callee) and
                            ssa_flow.aliasSafe(&inst, callee))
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

    for (func.blocks) |block| {
        if (block.insts.len == 0) continue;
        const term = block.insts[block.insts.len - 1];
        switch (term.op) {
            .br => switch (term.extra) {
                .edge => |edge| try addEdgePrefs(
                    arena,
                    func,
                    analysis,
                    active,
                    prefs,
                    edge,
                ),
                else => {},
            },
            .brif => switch (term.extra) {
                .brif => |info| {
                    try addEdgePrefs(arena, func, analysis, active, prefs, info.then_edge);
                    try addEdgePrefs(arena, func, analysis, active, prefs, info.else_edge);
                },
                else => {},
            },
            else => {},
        }
    }
    return prefs;
}

fn addEdgePrefs(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    analysis: *const ssa_flow.Analysis,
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
        if (!ssa_flow.sameType(func.vregs[arg].ty, func.vregs[param].ty)) continue;
        if (analysis.interference.has(arg, param)) continue;
        try appendPref(arena, prefs, param, arg, active);
        try appendPref(arena, prefs, arg, param, active);
    }
}

fn buildOrder(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    analysis: *const ssa_flow.Analysis,
    active: []const bool,
) ![]u32 {
    const vcount = analysis.vcount;
    const order = try arena.alloc(u32, vcount);
    const ordered = try arena.alloc(bool, vcount);
    @memset(ordered, false);
    var len: usize = 0;

    const addVreg = struct {
        fn call(
            target_order: []u32,
            target_len: *usize,
            seen: []bool,
            active_flags: []const bool,
            vreg: usize,
        ) void {
            if (vreg >= seen.len or seen[vreg] or !active_flags[vreg]) return;
            seen[vreg] = true;
            target_order[target_len.*] = @intCast(vreg);
            target_len.* += 1;
        }
    }.call;

    for (func.params) |param| {
        addVreg(order, &len, ordered, active, param);
    }
    for (analysis.dom_preorder) |block_index| {
        if (block_index >= func.blocks.len) continue;
        const block = &func.blocks[block_index];
        for (block.params) |param| {
            addVreg(order, &len, ordered, active, param);
        }
        for (block.insts) |inst| {
            if (inst.dst) |dst| {
                addVreg(order, &len, ordered, active, dst);
            }
        }
    }
    for (0..vcount) |v| {
        addVreg(order, &len, ordered, active, v);
    }
    return order[0..len];
}

// NOTE: the argument register a parameter arrives in, or a call argument leaves in.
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
    // NOTE: a parameter is hinted by where it arrives, whatever later calls it is passed to.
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

fn markUsedNeighbors(
    interference: *const ssa_flow.Interference,
    vreg: usize,
    vcount: usize,
    locations: []const Location,
    is_fpr: bool,
    pool: []const u8,
    used: []bool,
) void {
    @memset(used, false);
    for (interference.row(vreg)) |other_u32| {
        const other: usize = other_u32;
        if (other >= vcount or other == vreg) continue;
        const reg: u8 = if (is_fpr) switch (locations[other]) {
            .fpr => |value| value,
            else => continue,
        } else switch (locations[other]) {
            .gpr => |value| value,
            else => continue,
        };
        if (poolIndex(reg, pool)) |index| {
            used[index] = true;
        }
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

fn findRoot(parent: []u32, value: u32) u32 {
    var v = value;
    while (parent[v] != v) {
        parent[v] = parent[parent[v]];
        v = parent[v];
    }
    return v;
}

const SlotGroups = struct {
    parent: []u32,
    next: []u32,
    interference: *const ssa_flow.Interference,

    fn interfere(self: *SlotGroups, a: u32, b: u32) bool {
        var member = a;
        while (true) {
            for (self.interference.row(member)) |other| {
                if (other < self.parent.len and findRoot(self.parent, other) == b) return true;
            }
            member = self.next[member];
            if (member == a) return false;
        }
    }

    // NOTE: the members form a ring, so joining two rings is one swap.
    fn join(self: *SlotGroups, a: u32, b: u32) void {
        self.parent[b] = a;
        std.mem.swap(u32, &self.next[a], &self.next[b]);
    }
};

// NOTE: spilled values that are never live together share a slot, named by their representative. A copy and
// its source hold one value, so they share whether or not both are live, which removes the copy. This is what
// becomes of a copy made to split a range that found no register either. A block argument and its parameter
// come next, since sharing also removes the copy between them.
fn shareSlots(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    analysis: *const ssa_flow.Analysis,
    locations: []const Location,
    representative: []mir.VReg,
) !void {
    // NOTE: stack maps name slots, so a function the collector walks keeps one slot for each value.
    if (func.gc_strategy != null) return;
    const vcount: u32 = @intCast(analysis.vcount);
    const parent = try arena.alloc(u32, vcount);
    const next = try arena.alloc(u32, vcount);
    for (parent, next, 0..) |*p, *n, v| {
        p.* = @intCast(v);
        n.* = @intCast(v);
    }
    var groups = SlotGroups{ .parent = parent, .next = next, .interference = &analysis.interference };

    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (!ssa_flow.isCopyOp(inst.op) or inst.operands.len != 1) continue;
            const dst = inst.dst orelse continue;
            const src = inst.operands[0];
            if (dst >= vcount or src >= vcount or locations[dst] != .slot or locations[src] != .slot) continue;
            if (!ssa_flow.sameType(func.vregs[dst].ty, func.vregs[src].ty)) continue;
            const a = findRoot(parent, src);
            const b = findRoot(parent, dst);
            if (a != b) groups.join(a, b);
        }
    }

    for (func.blocks) |block| {
        if (block.insts.len == 0) continue;
        const term = block.insts[block.insts.len - 1];
        switch (term.extra) {
            .edge => |edge| coalesceEdge(&groups, func, locations, edge),
            .brif => |info| {
                coalesceEdge(&groups, func, locations, info.then_edge);
                coalesceEdge(&groups, func, locations, info.else_edge);
            },
            else => {},
        }
    }

    const slot_of = try arena.alloc(?u32, vcount);
    @memset(slot_of, null);
    // NOTE: the root each slot was first given to, and the last group that found each slot taken.
    var owners: std.ArrayList(u32) = .empty;
    var taken: std.ArrayList(u32) = .empty;
    var vectors: std.ArrayList(bool) = .empty;
    for (0..vcount) |index| {
        const v: u32 = @intCast(index);
        if (locations[v] != .slot or findRoot(parent, v) != v) continue;
        const vector = func.vregs[v].ty.isVector();
        var member = v;
        while (true) {
            for (analysis.interference.row(member)) |other| {
                if (other >= vcount) continue;
                if (slot_of[findRoot(parent, other)]) |slot| taken.items[slot] = v;
            }
            member = next[member];
            if (member == v) break;
        }
        const slot: u32 = for (taken.items, vectors.items, 0..) |mark, kind, slot| {
            if (mark != v and kind == vector) break @intCast(slot);
        } else blk: {
            try owners.append(arena, v);
            try taken.append(arena, v);
            try vectors.append(arena, vector);
            break :blk @intCast(owners.items.len - 1);
        };
        slot_of[v] = slot;
    }

    for (0..vcount) |index| {
        const v: u32 = @intCast(index);
        if (locations[v] != .slot) continue;
        representative[v] = @intCast(owners.items[slot_of[findRoot(parent, v)].?]);
    }
}

fn coalesceEdge(groups: *SlotGroups, func: *const mir.Function, locations: []const Location, edge: mir.Edge) void {
    if (edge.target >= func.blocks.len) return;
    const params = func.blocks[edge.target].params;
    if (edge.args.len != params.len) return;
    for (edge.args, params) |arg, param| {
        if (arg >= locations.len or param >= locations.len) continue;
        if (locations[arg] != .slot or locations[param] != .slot) continue;
        if (!ssa_flow.sameType(func.vregs[arg].ty, func.vregs[param].ty)) continue;
        const a = findRoot(groups.parent, @intCast(param));
        const b = findRoot(groups.parent, @intCast(arg));
        if (a == b or groups.interfere(a, b)) continue;
        groups.join(a, b);
    }
}

// NOTE: a value may not be in a register that an instruction destroys while it is live, or that holds one of
// the instruction's operands or its result, since the emitter is free to write it at any point.
fn forbiddenRegs(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    analysis: *const ssa_flow.Analysis,
    config: *const target.Config,
) ![]u32 {
    const forbidden = try arena.alloc(u32, analysis.vcount);
    @memset(forbidden, 0);
    for (func.blocks, 0..) |block, block_index| {
        for (block.insts, 0..) |inst, inst_index| {
            const mask = ssa_spill.clobbered(func, config, inst);
            if (mask == 0) continue;
            var live = analysis.liveBefore(@intCast(block_index), @intCast(inst_index)).iterator();
            while (live.next()) |vreg| {
                if (vreg < forbidden.len) forbidden[vreg] |= mask;
            }
            for (inst.operands) |operand| forbidden[operand] |= mask;
            if (inst.addr_index) |index| forbidden[index] |= mask;
            if (inst.dst) |dst| forbidden[dst] |= mask;
        }
    }
    return forbidden;
}

fn color(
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

    const prefs = try buildPreferences(arena, func, analysis, active);
    const order = try buildOrder(arena, func, analysis, active);
    const hints = try argumentHints(arena, func, config, vcount);
    const pools = try ssa_spill.classPools(arena, func, config);
    const forbidden = try forbiddenRegs(arena, func, analysis, config);
    const max_pool = @max(pools.gpr.len, pools.fpr.len);
    const used_buf = try arena.alloc(bool, max_pool);
    if (max_pool > 0) @memset(used_buf, false);

    for (order) |v_u32| {
        const v: usize = v_u32;
        if (!active[v] or spilled[v]) continue;
        const ty = func.vregs[v].ty;
        const is_fpr = ssa_spill.usesFpr(ty);
        const pool = if (is_fpr) pools.fpr else pools.gpr;
        if (pool.len == 0) {
            locations[v] = .slot;
            continue;
        }
        const used = used_buf[0..pool.len];
        markUsedNeighbors(
            &analysis.interference,
            v,
            vcount,
            locations,
            is_fpr,
            pool,
            used,
        );
        if (!is_fpr) {
            for (pool, used) |reg, *taken| {
                if (forbidden[v] & ssa_spill.regBit(reg) != 0) taken.* = true;
            }
        }
        const crossing = analysis.call_crossing[v];
        if (tryPreferred(
            prefs[v].items,
            vcount,
            locations,
            is_fpr,
            crossing,
            config,
            pool,
            used,
        )) |preferred| {
            locations[v] = preferred;
            continue;
        }
        if (!is_fpr and !crossing) {
            if (tryHint(hints[v], pool, used)) |hinted| {
                locations[v] = hinted;
                continue;
            }
        }
        if (pickFreshColor(config, is_fpr, crossing, pool, used)) |fresh| {
            locations[v] = fresh;
            continue;
        }
        locations[v] = .slot;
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
    sortEntries(entries);

    const representative = try arena.alloc(mir.VReg, vcount);
    for (representative, 0..) |*rep, index| {
        rep.* = @intCast(index);
    }

    try shareSlots(arena, func, analysis, locations, representative);

    return .{
        .locations = locations,
        .entries = entries,
        .callee_used = callee_used,
        .callee_fpr_used = callee_fpr_used,
        .representative = representative,
    };
}

pub fn tryAllocate(
    arena: std.mem.Allocator,
    func: *mir.Function,
    config: *const target.Config,
    opt_level: u8,
    forced: ?[]const bool,
) !?Alloc {
    const initial = (try ssa_flow.analyze(arena, func)) orelse return null;
    const initial_spilled = try ssa_spill.reducePressure(
        arena,
        func,
        &initial,
        config,
        opt_level,
        true,
        forced,
    );

    const initial_vcount = initial.vcount;
    const removed = try arena.alloc(bool, initial_vcount);
    @memset(removed, false);
    if (opt_level >= 2) {
        try ssa_rewrite.rematerialize(arena, func, &initial, initial_spilled, removed, forced);
    }
    try ssa_rewrite.split(arena, func, &initial, initial_spilled, removed, forced);

    const final_analysis = (try ssa_flow.analyze(arena, func)) orelse return null;
    const final_spilled = try ssa_spill.reducePressure(
        arena,
        func,
        &final_analysis,
        config,
        opt_level,
        false,
        forced,
    );
    if (forced) |flags| {
        for (0..@min(final_analysis.vcount, flags.len)) |v| {
            if (flags[v]) final_spilled[v] = true;
        }
    }
    const result = try color(arena, func, &final_analysis, final_spilled, config);
    return result;
}
