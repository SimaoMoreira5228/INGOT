const std = @import("std");
const mir = @import("mir.zig");
const mir_target = @import("target.zig");
const regalloc = @import("../regalloc/regalloc.zig");
const runtime_stackmap = @import("../runtime/stackmap.zig");

const no_disp = mir_target.no_disp;

pub const DerivedVRegs = struct {
    derived: mir.VReg,
    base: mir.VReg,
};

pub const RootVRegs = struct {
    block: u32,
    inst_index: u32,
    vregs: []mir.VReg,
    derived: []DerivedVRegs = &.{},
};

pub const PreAlloc = struct {
    forced: []bool,
    sites: []const RootVRegs,
};

pub const DerivedSlotPair = runtime_stackmap.DerivedPair;

pub const RootSite = struct {
    block: u32,
    inst_index: u32,
    roots: []i32,
    derived: []DerivedSlotPair = &.{},
};

const BlockSets = struct {
    use_set: []bool,
    def_set: []bool,
    live_in: []bool,
    live_out: []bool,
};

fn addUse(vreg: mir.VReg, vcount: usize, defined: []const bool, use_set: []bool) !void {
    if (vreg >= vcount) return error.Unsupported;
    if (!defined[vreg]) use_set[vreg] = true;
}

fn addLiveUse(vreg: mir.VReg, vcount: usize, live: []bool) !void {
    if (vreg >= vcount) return error.Unsupported;
    live[vreg] = true;
}

fn addInstUses(
    inst: *const mir.Inst,
    vcount: usize,
    defined: ?[]const bool,
    uses: []bool,
) !void {
    if (defined) |defs| {
        for (inst.operands) |operand| try addUse(operand, vcount, defs, uses);
        if (inst.addr_index) |index| try addUse(index, vcount, defs, uses);
        switch (inst.extra) {
            .call => |target| switch (target) {
                .indirect => |callee| try addUse(callee, vcount, defs, uses),
                .symbol => {},
            },
            .edge => |edge| for (edge.args) |arg| try addUse(arg, vcount, defs, uses),
            .brif => |info| {
                for (info.then_edge.args) |arg| try addUse(arg, vcount, defs, uses);
                for (info.else_edge.args) |arg| try addUse(arg, vcount, defs, uses);
            },
            else => {},
        }
    } else {
        for (inst.operands) |operand| try addLiveUse(operand, vcount, uses);
        if (inst.addr_index) |index| try addLiveUse(index, vcount, uses);
        switch (inst.extra) {
            .call => |target| switch (target) {
                .indirect => |callee| try addLiveUse(callee, vcount, uses),
                .symbol => {},
            },
            .edge => |edge| for (edge.args) |arg| try addLiveUse(arg, vcount, uses),
            .brif => |info| {
                for (info.then_edge.args) |arg| try addLiveUse(arg, vcount, uses);
                for (info.else_edge.args) |arg| try addLiveUse(arg, vcount, uses);
            },
            else => {},
        }
    }
}

fn addSuccessorLiveIn(block: *const mir.Block, live_out: []bool, live_in_all: []const []bool) !void {
    if (block.insts.len == 0) return;
    const term = &block.insts[block.insts.len - 1];
    switch (term.op) {
        .br => switch (term.extra) {
            .edge => |edge| try unionLiveIn(edge.target, live_out, live_in_all),
            else => {},
        },
        .brif => switch (term.extra) {
            .brif => |info| {
                try unionLiveIn(info.then_edge.target, live_out, live_in_all);
                try unionLiveIn(info.else_edge.target, live_out, live_in_all);
            },
            else => {},
        },
        else => {},
    }
}

fn unionLiveIn(target: u32, live_out: []bool, live_in_all: []const []bool) !void {
    if (target >= live_in_all.len) return error.Unsupported;
    const target_live = live_in_all[target];
    for (live_out, target_live) |*destination, source| {
        if (source) destination.* = true;
    }
}

fn siteLess(a: RootVRegs, b: RootVRegs) bool {
    if (a.block != b.block) return a.block < b.block;
    return a.inst_index < b.inst_index;
}

fn sortSites(sites: []RootVRegs) void {
    var index: usize = 1;
    while (index < sites.len) : (index += 1) {
        const item = sites[index];
        var cursor = index;
        while (cursor > 0 and siteLess(item, sites[cursor - 1])) : (cursor -= 1) {
            sites[cursor] = sites[cursor - 1];
        }
        sites[cursor] = item;
    }
}

fn collectDefs(arena: std.mem.Allocator, func: *const mir.Function) ![]?*const mir.Inst {
    const defs = try arena.alloc(?*const mir.Inst, func.vregs.len);
    @memset(defs, null);
    for (func.blocks) |*block| {
        for (block.insts) |*inst| {
            const dst = inst.dst orelse continue;
            if (dst < defs.len) defs[dst] = inst;
        }
    }
    return defs;
}

fn sameType(a: mir.MirType, b: mir.MirType) bool {
    return a.kind == b.kind and a.bits == b.bits and a.lanes == b.lanes and a.elem_kind == b.elem_kind;
}

fn resolveCopy(func: *const mir.Function, defs: []const ?*const mir.Inst, vreg: mir.VReg) mir.VReg {
    var current = vreg;
    var steps: usize = 0;
    while (steps < 64 and current < defs.len) : (steps += 1) {
        const def = defs[current] orelse break;
        if (def.op != .mov and def.op != .freeze) break;
        if (def.operands.len != 1) break;
        const source = def.operands[0];
        if (source >= func.vregs.len) break;
        if (!sameType(func.vregs[current].ty, func.vregs[source].ty)) break;
        current = source;
    }
    return current;
}

fn derivedBaseOf(
    func: *const mir.Function,
    defs: []const ?*const mir.Inst,
    vreg: mir.VReg,
) ?mir.VReg {
    const resolved = resolveCopy(func, defs, vreg);
    if (resolved >= defs.len) return null;
    const def = defs[resolved] orelse return null;
    if (def.op != .ref_derive or def.operands.len == 0) return null;
    const base = def.operands[0];
    if (base >= func.vregs.len) return null;
    return base;
}

fn appendUniqueVreg(list: *std.ArrayList(mir.VReg), arena: std.mem.Allocator, vreg: mir.VReg) !void {
    for (list.items) |existing| {
        if (existing == vreg) return;
    }
    try list.append(arena, vreg);
}

fn sortAndDedupVregs(arena: std.mem.Allocator, list: *std.ArrayList(mir.VReg)) ![]mir.VReg {
    const items = list.items;
    var index: usize = 1;
    while (index < items.len) : (index += 1) {
        const item = items[index];
        var cursor = index;
        while (cursor > 0 and item < items[cursor - 1]) : (cursor -= 1) {
            items[cursor] = items[cursor - 1];
        }
        items[cursor] = item;
    }
    if (items.len == 0) return &.{};
    var unique: usize = 1;
    for (items[1..]) |vreg| {
        if (vreg == items[unique - 1]) continue;
        items[unique] = vreg;
        unique += 1;
    }
    return try arena.dupe(mir.VReg, items[0..unique]);
}

fn sortAndDedupDerived(
    arena: std.mem.Allocator,
    list: *std.ArrayList(DerivedVRegs),
) ![]DerivedVRegs {
    const items = list.items;
    var index: usize = 1;
    while (index < items.len) : (index += 1) {
        const item = items[index];
        var cursor = index;
        while (cursor > 0 and derivedLess(item, items[cursor - 1])) : (cursor -= 1) {
            items[cursor] = items[cursor - 1];
        }
        items[cursor] = item;
    }
    if (items.len == 0) return &.{};
    var unique: usize = 1;
    for (items[1..]) |pair| {
        if (pair.derived == items[unique - 1].derived and
            pair.base == items[unique - 1].base) continue;
        items[unique] = pair;
        unique += 1;
    }
    return try arena.dupe(DerivedVRegs, items[0..unique]);
}

fn derivedLess(a: DerivedVRegs, b: DerivedVRegs) bool {
    if (a.derived != b.derived) return a.derived < b.derived;
    return a.base < b.base;
}

fn computeCallRoots(arena: std.mem.Allocator, func: *const mir.Function) ![]RootVRegs {
    const vcount = func.vregs.len;
    const block_count = func.blocks.len;
    const sets = try arena.alloc(BlockSets, block_count);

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

        for (block.params) |param| {
            if (param >= vcount) return error.Unsupported;
            defined[param] = true;
            def_set[param] = true;
        }
        for (block.insts) |*inst| {
            try addInstUses(inst, vcount, defined, use_set);
            if (inst.dst) |dst| {
                if (dst >= vcount) return error.Unsupported;
                defined[dst] = true;
                def_set[dst] = true;
            }
        }
        sets[block_index] = .{
            .use_set = use_set,
            .def_set = def_set,
            .live_in = live_in,
            .live_out = live_out,
        };
    }

    const live_in_views = try arena.alloc([]bool, block_count);
    for (sets, 0..) |set, index| live_in_views[index] = set.live_in;

    var changed = true;
    while (changed) {
        changed = false;
        for (func.blocks, 0..) |block, block_index| {
            const set = &sets[block_index];
            @memset(set.live_out, false);
            try addSuccessorLiveIn(&block, set.live_out, live_in_views);
            for (0..vcount) |v| {
                const next_in = set.use_set[v] or (set.live_out[v] and !set.def_set[v]);
                if (next_in != set.live_in[v]) {
                    set.live_in[v] = next_in;
                    changed = true;
                }
            }
        }
    }

    const defs = try collectDefs(arena, func);
    var roots_list: std.ArrayList(RootVRegs) = .empty;
    for (func.blocks, 0..) |block, block_index| {
        const set = &sets[block_index];
        const live = try arena.alloc(bool, vcount);
        @memcpy(live, set.live_out);

        var index = block.insts.len;
        while (index > 0) {
            index -= 1;
            const inst = &block.insts[index];
            if (inst.op.isCallLike()) {
                var vregs: std.ArrayList(mir.VReg) = .empty;
                var derived_pairs: std.ArrayList(DerivedVRegs) = .empty;
                for (live, 0..) |is_live, v| {
                    if (!is_live) continue;
                    if (inst.dst) |dst| {
                        if (dst == v) continue;
                    }
                    if (func.vregs[v].ty.kind != .ref) continue;

                    var current: mir.VReg = @intCast(v);
                    try appendUniqueVreg(&vregs, arena, current);
                    var depth: usize = 0;
                    while (depth < 64) : (depth += 1) {
                        const base = derivedBaseOf(func, defs, current) orelse break;
                        try derived_pairs.append(arena, .{ .derived = current, .base = base });
                        try appendUniqueVreg(&vregs, arena, base);
                        current = base;
                    }
                }
                try roots_list.append(arena, .{
                    .block = @intCast(block_index),
                    .inst_index = @intCast(index),
                    .vregs = try sortAndDedupVregs(arena, &vregs),
                    .derived = try sortAndDedupDerived(arena, &derived_pairs),
                });
            }
            if (inst.dst) |dst| {
                if (dst >= vcount) return error.Unsupported;
                live[dst] = false;
            }
            try addInstUses(inst, vcount, null, live);
        }
    }

    const sites = try roots_list.toOwnedSlice(arena);
    sortSites(sites);
    return sites;
}

pub fn analyzeForAlloc(arena: std.mem.Allocator, func: *const mir.Function) !PreAlloc {
    const forced = try arena.alloc(bool, func.vregs.len);
    @memset(forced, false);
    if (func.gc_strategy == null) {
        return .{ .forced = forced, .sites = &.{} };
    }

    const sites = try computeCallRoots(arena, func);
    for (sites) |site| {
        for (site.vregs) |vreg| {
            if (vreg < forced.len) forced[vreg] = true;
        }
    }
    return .{ .forced = forced, .sites = sites };
}

fn sortAndDedupSlots(slots: []i32) usize {
    var index: usize = 1;
    while (index < slots.len) : (index += 1) {
        const item = slots[index];
        var cursor = index;
        while (cursor > 0 and item < slots[cursor - 1]) : (cursor -= 1) {
            slots[cursor] = slots[cursor - 1];
        }
        slots[cursor] = item;
    }
    if (slots.len == 0) return 0;
    var unique: usize = 1;
    for (slots[1..]) |slot| {
        if (slot == slots[unique - 1]) continue;
        slots[unique] = slot;
        unique += 1;
    }
    return unique;
}

fn slotPairLess(a: DerivedSlotPair, b: DerivedSlotPair) bool {
    if (a.derived_slot != b.derived_slot) return a.derived_slot < b.derived_slot;
    return a.base_slot < b.base_slot;
}

fn sortAndDedupSlotPairs(arena: std.mem.Allocator, list: *std.ArrayList(DerivedSlotPair)) ![]DerivedSlotPair {
    const items = list.items;
    var index: usize = 1;
    while (index < items.len) : (index += 1) {
        const item = items[index];
        var cursor = index;
        while (cursor > 0 and slotPairLess(item, items[cursor - 1])) : (cursor -= 1) {
            items[cursor] = items[cursor - 1];
        }
        items[cursor] = item;
    }
    if (items.len == 0) return &.{};
    var unique: usize = 1;
    for (items[1..]) |pair| {
        if (pair.derived_slot == items[unique - 1].derived_slot and
            pair.base_slot == items[unique - 1].base_slot) continue;
        items[unique] = pair;
        unique += 1;
    }
    return try arena.dupe(DerivedSlotPair, items[0..unique]);
}

fn requireSlot(vreg: mir.VReg, locations: []const regalloc.Location, value_disp: []const i32) !i32 {
    if (vreg >= locations.len or vreg >= value_disp.len) return error.MissingSlot;
    switch (locations[vreg]) {
        .slot => {},
        else => return error.Unsupported,
    }
    const disp = value_disp[vreg];
    if (disp == no_disp) return error.MissingSlot;
    return disp;
}

pub fn computeRootSites(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    value_disp: []const i32,
    locations: []const regalloc.Location,
) ![]RootSite {
    if (func.gc_strategy == null) return &.{};

    const vreg_sites = try computeCallRoots(arena, func);
    const sites = try arena.alloc(RootSite, vreg_sites.len);
    for (vreg_sites, 0..) |site, site_index| {
        var slots: std.ArrayList(i32) = .empty;
        for (site.vregs) |vreg| {
            const disp = try requireSlot(vreg, locations, value_disp);
            try slots.append(arena, disp);
        }

        var pairs: std.ArrayList(DerivedSlotPair) = .empty;
        for (site.derived) |pair| {
            const derived_disp = try requireSlot(pair.derived, locations, value_disp);
            const base_disp = try requireSlot(pair.base, locations, value_disp);
            try pairs.append(arena, .{ .derived_slot = derived_disp, .base_slot = base_disp });
        }

        const unique = sortAndDedupSlots(slots.items);
        sites[site_index] = .{
            .block = site.block,
            .inst_index = site.inst_index,
            .roots = try arena.dupe(i32, slots.items[0..unique]),
            .derived = try sortAndDedupSlotPairs(arena, &pairs),
        };
    }
    return sites;
}

pub fn siteAt(sites: []const RootSite, block: u32, inst_index: u32) ?RootSite {
    for (sites) |site| {
        if (site.block == block and site.inst_index == inst_index) return site;
    }
    return null;
}
