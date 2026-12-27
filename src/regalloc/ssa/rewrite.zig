const std = @import("std");
const ir = @import("../../ir/mod.zig");
const mir = @import("../../mir/mod.zig");
const ssa_flow = @import("flow.zig");
const mir_flow = @import("../../mir/flow.zig");

// NOTE: `vregs` owns the table while registers are added, and `func.vregs` is a view of it.
fn appendVReg(
    arena: std.mem.Allocator,
    vregs: *std.ArrayList(mir.VRegInfo),
    func: *mir.Function,
    ty: mir.MirType,
    def_block: u32,
) !mir.VReg {
    const vcount = func.vregs.len;
    if (vcount > std.math.maxInt(mir.VReg)) return error.OutputTooLarge;
    try vregs.append(arena, .{ .ty = ty, .def_block = def_block, .param = .none });
    func.vregs = vregs.items;
    return @intCast(vcount);
}

fn insertInstAtStart(
    arena: std.mem.Allocator,
    func: *mir.Function,
    block_index: u32,
    inst: mir.Inst,
) !void {
    const old = func.blocks[block_index].insts;
    const new_insts = try arena.alloc(mir.Inst, old.len + 1);
    new_insts[0] = inst;
    @memcpy(new_insts[1..], old);
    func.blocks[block_index].insts = new_insts;
}

fn rewriteArgs(
    arena: std.mem.Allocator,
    args: []const mir.VReg,
    old: mir.VReg,
    new: mir.VReg,
) ![]const mir.VReg {
    var changed = false;
    for (args) |arg| {
        if (arg == old) {
            changed = true;
            break;
        }
    }
    if (!changed) return args;
    const out = try arena.alloc(mir.VReg, args.len);
    for (args, 0..) |arg, index| {
        out[index] = if (arg == old) new else arg;
    }
    return out;
}

fn rewriteEdgeValue(
    arena: std.mem.Allocator,
    edge: mir.Edge,
    old: mir.VReg,
    new: mir.VReg,
) !mir.Edge {
    const args = try rewriteArgs(arena, edge.args, old, new);
    if (args.ptr == edge.args.ptr) return edge;
    return .{
        .target = edge.target,
        .args = args,
    };
}

fn rewriteInstUse(
    arena: std.mem.Allocator,
    inst: *mir.Inst,
    old: mir.VReg,
    new: mir.VReg,
) !void {
    inst.operands = try rewriteArgs(arena, inst.operands, old, new);
    if (inst.addr_index) |index| {
        if (index == old) inst.addr_index = new;
    }
    switch (inst.extra) {
        .call => |target| switch (target) {
            .indirect => |callee| {
                if (callee == old) {
                    inst.extra = .{ .call = .{ .indirect = new } };
                }
            },
            .symbol => {},
        },
        .edge => |edge| {
            const rewritten = try rewriteEdgeValue(arena, edge, old, new);
            if (rewritten.args.ptr != edge.args.ptr) {
                inst.extra = .{ .edge = rewritten };
            }
        },
        .brif => |info| {
            const then_edge = try rewriteEdgeValue(arena, info.then_edge, old, new);
            const else_edge = try rewriteEdgeValue(arena, info.else_edge, old, new);
            if (then_edge.args.ptr != info.then_edge.args.ptr or
                else_edge.args.ptr != info.else_edge.args.ptr)
            {
                inst.extra = .{ .brif = .{
                    .then_edge = then_edge,
                    .else_edge = else_edge,
                } };
            }
        },
        else => {},
    }
}

fn edgeHasUse(edge: mir.Edge, vreg: mir.VReg) bool {
    for (edge.args) |arg| {
        if (arg == vreg) return true;
    }
    return false;
}

fn instHasUse(inst: mir.Inst, vreg: mir.VReg) bool {
    for (inst.operands) |operand| {
        if (operand == vreg) return true;
    }
    if (inst.addr_index) |index| {
        if (index == vreg) return true;
    }
    return switch (inst.extra) {
        .call => |target| switch (target) {
            .indirect => |callee| callee == vreg,
            .symbol => false,
        },
        .edge => |edge| edgeHasUse(edge, vreg),
        .brif => |info| edgeHasUse(info.then_edge, vreg) or edgeHasUse(info.else_edge, vreg),
        else => false,
    };
}

fn rewriteUsesInBlock(
    arena: std.mem.Allocator,
    func: *mir.Function,
    block_index: u32,
    old: mir.VReg,
    new: mir.VReg,
) !void {
    const insts = func.blocks[block_index].insts;
    for (insts) |*inst| {
        if (!instHasUse(inst.*, old)) continue;
        try rewriteInstUse(arena, inst, old, new);
    }
}

fn findDefSourceLoc(func: *const mir.Function, vreg: mir.VReg) ?ir.SourceLoc {
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.dst) |dst| {
                if (dst == vreg) return inst.source_loc;
            }
        }
    }
    return null;
}

fn makeMove(
    arena: std.mem.Allocator,
    dst: mir.VReg,
    src: mir.VReg,
    ty: mir.MirType,
    source_loc: ?ir.SourceLoc,
) !mir.Inst {
    const operands = try arena.alloc(mir.VReg, 1);
    operands[0] = src;
    return .{
        .op = .mov,
        .dst = dst,
        .ty = ty,
        .operands = operands,
        .source_loc = source_loc,
    };
}

fn forcedAt(forced: ?[]const bool, index: usize) bool {
    const flags = forced orelse return false;
    if (index >= flags.len) return false;
    return flags[index];
}

// NOTE: a constant that is put back before one instruction that reads it.
const Remat = struct {
    block: u32,
    index: u32,
    vreg: mir.VReg,
    fresh: mir.VReg,

    fn earlier(_: void, a: Remat, b: Remat) bool {
        return if (a.block != b.block) a.block < b.block else a.index < b.index;
    }
};

const Site = struct {
    block: u32,
    index: u32,
};

const SiteSink = struct {
    arena: std.mem.Allocator,
    originals: []const ?mir.Inst,
    sites: []std.ArrayList(Site),
    site: Site = .{ .block = 0, .index = 0 },

    pub fn use(self: *SiteSink, vreg: mir.VReg) !void {
        if (vreg >= self.originals.len or self.originals[vreg] == null) return;

        const list = &self.sites[vreg];
        if (list.getLastOrNull()) |last| {
            if (last.block == self.site.block and last.index == self.site.index) return;
        }
        try list.append(self.arena, self.site);
    }
};

// NOTE: for each spilled register that can be made again, the constant that defines it.
fn rematOriginals(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    analysis: *const ssa_flow.Analysis,
    spilled: []const bool,
    forced: ?[]const bool,
) ![]?mir.Inst {
    const originals = try arena.alloc(?mir.Inst, analysis.vcount);
    @memset(originals, null);
    const seen = try arena.alloc(bool, analysis.vcount);
    @memset(seen, false);

    for (func.blocks, 0..) |block, block_index| {
        for (block.insts) |inst| {
            const dst = inst.dst orelse continue;
            if (dst >= analysis.vcount or seen[dst]) continue;
            if (!spilled[dst] or analysis.ignored[dst] or forcedAt(forced, dst)) continue;

            const def_ref = analysis.defs[dst];
            if (def_ref.kind != .inst or def_ref.block != block_index) continue;

            seen[dst] = true;
            if (!ssa_flow.isRematOp(inst.op)) continue;
            if (inst.operands.len != 0 or inst.addr_index != null) continue;
            originals[dst] = inst;
        }
    }
    return originals;
}

// NOTE: each block is rebuilt once, however many of its registers are made again.
pub fn rematerialize(
    arena: std.mem.Allocator,
    func: *mir.Function,
    analysis: *const ssa_flow.Analysis,
    spilled: []bool,
    removed: []bool,
    forced: ?[]const bool,
) !void {
    const originals = try rematOriginals(arena, func, analysis, spilled, forced);

    const sites = try arena.alloc(std.ArrayList(Site), originals.len);
    @memset(sites, .empty);
    var sink = SiteSink{ .arena = arena, .originals = originals, .sites = sites };
    for (func.blocks, 0..) |block, block_index| {
        for (block.insts, 0..) |inst, index| {
            sink.site = .{ .block = @intCast(block_index), .index = @intCast(index) };
            try mir_flow.visitUses(inst, .{}, &sink);
        }
    }

    var vregs: std.ArrayList(mir.VRegInfo) = .empty;
    try vregs.appendSlice(arena, func.vregs);
    var remats: std.ArrayList(Remat) = .empty;
    for (originals, 0..) |original, vi| {
        if (original == null) continue;
        const v: mir.VReg = @intCast(vi);
        for (sites[vi].items) |site| {
            const fresh = try appendVReg(arena, &vregs, func, func.vregs[v].ty, site.block);
            try remats.append(arena, .{ .block = site.block, .index = site.index, .vreg = v, .fresh = fresh });
        }
    }
    // NOTE: the sort is stable, so constants before one instruction stay in the order of their registers.
    std.mem.sort(Remat, remats.items, {}, Remat.earlier);

    var next: usize = 0;
    for (func.blocks, 0..) |block, block_index| {
        var rebuilt: std.ArrayList(mir.Inst) = .empty;
        try rebuilt.ensureTotalCapacity(arena, block.insts.len);
        for (block.insts, 0..) |inst, index| {
            var rewritten = inst;
            while (next < remats.items.len) : (next += 1) {
                const remat = remats.items[next];
                if (remat.block != block_index or remat.index != index) break;

                var clone = originals[remat.vreg].?;
                clone.dst = remat.fresh;
                try rewriteInstUse(arena, &rewritten, remat.vreg, remat.fresh);
                try rebuilt.append(arena, clone);
            }

            if (inst.dst) |dst| {
                const made_again = dst < originals.len and originals[dst] != null and !removed[dst];
                if (made_again and analysis.defs[dst].block == block_index) {
                    removed[dst] = true;
                    spilled[dst] = false;
                    continue;
                }
            }
            try rebuilt.append(arena, rewritten);
        }
        func.blocks[block_index].insts = try rebuilt.toOwnedSlice(arena);
    }
}

fn containsBlock(blocks: []const u32, target: u32) bool {
    for (blocks) |block| {
        if (block == target) return true;
    }
    return false;
}

// NOTE: for each register, the blocks that read it in ascending order. Splitting one register changes only
// its own uses, so the lists stay right for those still to be split.
fn collectUsers(arena: std.mem.Allocator, func: *const mir.Function, limit: usize) ![]std.ArrayList(u32) {
    const users = try arena.alloc(std.ArrayList(u32), limit);
    for (users) |*list| {
        list.* = .empty;
    }
    for (func.blocks, 0..) |block, block_index| {
        for (block.insts) |inst| {
            var sink = UserSink{ .arena = arena, .users = users, .block = @intCast(block_index) };
            try mir_flow.visitUses(inst, .{}, &sink);
        }
    }
    return users;
}

const UserSink = struct {
    arena: std.mem.Allocator,
    users: []std.ArrayList(u32),
    block: u32,

    pub fn use(self: *UserSink, vreg: mir.VReg) !void {
        if (vreg >= self.users.len) return;
        const list = &self.users[vreg];
        if (list.items.len > 0 and list.items[list.items.len - 1] == self.block) return;
        try list.append(self.arena, self.block);
    }
};

fn chooseLoop(
    analysis: *const ssa_flow.Analysis,
    users: []const u32,
    def_block: ?u32,
) ?usize {
    var best: ?usize = null;
    for (analysis.loops, 0..) |loop, loop_index| {
        if (loop.header >= analysis.block_count) continue;
        if (def_block) |db| {
            if (containsBlock(loop.blocks, db)) continue;
            if (!analysis.dominates(db, loop.header)) continue;
        }
        var header_dominates_all = true;
        for (loop.blocks) |block| {
            if (!analysis.dominates(loop.header, block)) {
                header_dominates_all = false;
                break;
            }
        }
        if (!header_dominates_all) continue;

        var used_inside = false;
        for (users) |block| {
            if (containsBlock(loop.blocks, block)) {
                used_inside = true;
                break;
            }
        }
        if (!used_inside) continue;

        const replace = if (best) |current| blk: {
            const current_loop = analysis.loops[current];
            const current_depth = analysis.block_depth[current_loop.header];
            const candidate_depth = analysis.block_depth[loop.header];
            if (candidate_depth != current_depth) break :blk candidate_depth > current_depth;
            if (loop.blocks.len != current_loop.blocks.len) {
                break :blk loop.blocks.len < current_loop.blocks.len;
            }
            break :blk loop_index < current;
        } else true;
        if (replace) best = loop_index;
    }
    return best;
}

pub fn split(
    arena: std.mem.Allocator,
    func: *mir.Function,
    analysis: *const ssa_flow.Analysis,
    spilled: []bool,
    removed: []const bool,
    forced: ?[]const bool,
) !void {
    const limit = analysis.vcount;
    const block_count = func.blocks.len;
    const loop_region = try arena.alloc(bool, block_count);
    @memset(loop_region, false);
    const users = try collectUsers(arena, func, limit);
    var vregs: std.ArrayList(mir.VRegInfo) = .empty;
    try vregs.appendSlice(arena, func.vregs);

    for (0..limit) |vi| {
        const v: mir.VReg = @intCast(vi);
        if (!spilled[vi] or removed[vi] or analysis.ignored[vi] or forcedAt(forced, vi)) continue;
        if (analysis.defs[vi].kind == .dead) continue;
        const def_block: ?u32 = switch (analysis.defs[vi].kind) {
            .function_param => null,
            .block_param, .inst => analysis.defs[vi].block,
            else => continue,
        };
        if (def_block) |db| {
            if (db >= block_count) continue;
        }

        const chosen_loop = chooseLoop(analysis, users[vi].items, def_block);
        const source_loc = findDefSourceLoc(func, v);

        if (chosen_loop) |loop_index| {
            const loop = analysis.loops[loop_index];
            const fresh = try appendVReg(arena, &vregs, func, func.vregs[v].ty, loop.header);
            for (loop.blocks) |block_index| {
                try rewriteUsesInBlock(arena, func, block_index, v, fresh);
            }
            const copy_inst = try makeMove(arena, fresh, v, func.vregs[v].ty, source_loc);
            try insertInstAtStart(arena, func, loop.header, copy_inst);
            @memset(loop_region, false);
            for (loop.blocks) |block_index| {
                if (block_index < block_count) loop_region[block_index] = true;
            }
        } else {
            @memset(loop_region, false);
        }

        var use_block_count: usize = 0;
        var splittable_blocks: usize = 0;
        for (users[vi].items) |block_index| {
            if (loop_region[block_index]) continue;
            use_block_count += 1;
            if (analysis.defs[vi].kind == .inst and def_block != null and def_block.? == block_index) {
                continue;
            }
            splittable_blocks += 1;
        }
        if (use_block_count < 2 or splittable_blocks == 0) continue;

        for (users[vi].items) |block_index| {
            if (loop_region[block_index]) continue;
            if (analysis.defs[vi].kind == .inst and def_block != null and def_block.? == block_index) {
                continue;
            }
            const fresh = try appendVReg(arena, &vregs, func, func.vregs[v].ty, @intCast(block_index));
            try rewriteUsesInBlock(arena, func, @intCast(block_index), v, fresh);
            const copy_inst = try makeMove(arena, fresh, v, func.vregs[v].ty, source_loc);
            try insertInstAtStart(arena, func, @intCast(block_index), copy_inst);
        }
    }
}
