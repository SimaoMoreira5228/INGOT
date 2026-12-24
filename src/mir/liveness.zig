const std = @import("std");
const mir = @import("mod.zig");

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

pub fn addInstUses(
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

pub fn computeLiveOut(arena: std.mem.Allocator, func: *const mir.Function) ![]const []const bool {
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

    const result = try arena.alloc([]const bool, block_count);
    for (sets, result) |set, *live_out| {
        live_out.* = set.live_out;
    }
    return result;
}
