const std = @import("std");
const mir = @import("mir.zig");
const mir_target = @import("target.zig");
const regalloc = @import("../regalloc/regalloc.zig");

const no_disp = mir_target.no_disp;

pub const RootVRegs = struct {
    block: u32,
    inst_index: u32,
    vregs: []mir.VReg,
};

pub const PreAlloc = struct {
    forced: []bool,
    sites: []const RootVRegs,
};

pub const RootSite = struct {
    block: u32,
    inst_index: u32,
    roots: []i32,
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

fn siteLess(a: RootVRegs, b: RootVRegs) bool {
    if (a.block != b.block) return a.block < b.block;
    return a.inst_index < b.inst_index;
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

    var roots_list: std.ArrayList(RootVRegs) = .empty;
    for (func.blocks, 0..) |block, block_index| {
        const set = &sets[block_index];
        const live = try arena.alloc(bool, vcount);
        @memcpy(live, set.live_out);

        var index = block.insts.len;
        while (index > 0) {
            index -= 1;
            const inst = &block.insts[index];
            if (inst.op == .call) {
                var vregs: std.ArrayList(mir.VReg) = .empty;
                for (live, 0..) |is_live, v| {
                    if (!is_live) continue;
                    if (inst.dst) |dst| {
                        if (dst == v) continue;
                    }
                    if (func.vregs[v].ty.kind != .ref) continue;
                    try vregs.append(arena, @intCast(v));
                }
                try roots_list.append(arena, .{
                    .block = @intCast(block_index),
                    .inst_index = @intCast(index),
                    .vregs = vregs.items,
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
            if (vreg >= locations.len or vreg >= value_disp.len) return error.MissingSlot;
            switch (locations[vreg]) {
                .slot => {},
                else => return error.Unsupported,
            }
            const disp = value_disp[vreg];
            if (disp == no_disp) return error.MissingSlot;
            try slots.append(arena, disp);
        }
        const unique = sortAndDedupSlots(slots.items);
        sites[site_index] = .{
            .block = site.block,
            .inst_index = site.inst_index,
            .roots = try arena.dupe(i32, slots.items[0..unique]),
        };
    }
    return sites;
}

pub fn rootsAt(sites: []const RootSite, block: u32, inst_index: u32) ?[]const i32 {
    for (sites) |site| {
        if (site.block == block and site.inst_index == inst_index) return site.roots;
    }
    return null;
}
