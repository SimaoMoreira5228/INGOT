const std = @import("std");
const ir = @import("../../ir/mod.zig");
const mir = @import("../../mir/mod.zig");
const aliasing = @import("aliasing.zig");
const ssa_flow = @import("flow.zig");
const mir_flow = @import("../../mir/flow.zig");

// NOTE: `vregs` owns the table while registers are added; `func.vregs` is a view of it.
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

fn renamedTo(renamed: []const mir.VReg, vreg: mir.VReg) mir.VReg {
    return if (vreg < renamed.len) renamed[vreg] else vreg;
}

fn rewriteArgs(arena: std.mem.Allocator, args: []const mir.VReg, renamed: []const mir.VReg) ![]const mir.VReg {
    for (args) |arg| {
        if (renamedTo(renamed, arg) != arg) break;
    } else return args;

    const out = try arena.alloc(mir.VReg, args.len);
    for (args, out) |arg, *new| {
        new.* = renamedTo(renamed, arg);
    }
    return out;
}

fn rewriteEdgeValue(arena: std.mem.Allocator, edge: mir.Edge, renamed: []const mir.VReg) !mir.Edge {
    return .{
        .target = edge.target,
        .args = try rewriteArgs(arena, edge.args, renamed),
    };
}

fn rewriteInstUses(arena: std.mem.Allocator, inst: *mir.Inst, renamed: []const mir.VReg) !void {
    inst.operands = try rewriteArgs(arena, inst.operands, renamed);
    if (inst.addr_index) |index| {
        inst.addr_index = renamedTo(renamed, index);
    }
    switch (inst.extra) {
        .call => |target| switch (target) {
            .indirect => |callee| inst.extra = .{ .call = .{ .indirect = renamedTo(renamed, callee) } },
            .symbol => {},
        },
        .edge => |edge| inst.extra = .{ .edge = try rewriteEdgeValue(arena, edge, renamed) },
        .brif => |info| inst.extra = .{ .brif = .{
            .then_edge = try rewriteEdgeValue(arena, info.then_edge, renamed),
            .else_edge = try rewriteEdgeValue(arena, info.else_edge, renamed),
        } },
        else => {},
    }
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
            if (!aliasing.isRematOp(inst.op)) continue;
            if (inst.operands.len != 0 or inst.addr_index != null) continue;
            originals[dst] = inst;
        }
    }
    return originals;
}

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
    std.mem.sort(Remat, remats.items, {}, Remat.earlier);

    const renamed = try arena.alloc(mir.VReg, analysis.vcount);
    for (renamed, 0..) |*fresh, vreg| {
        fresh.* = @intCast(vreg);
    }

    var next: usize = 0;
    for (func.blocks, 0..) |block, block_index| {
        var rebuilt: std.ArrayList(mir.Inst) = .empty;
        try rebuilt.ensureTotalCapacity(arena, block.insts.len);
        for (block.insts, 0..) |inst, index| {
            const first = next;
            while (next < remats.items.len) : (next += 1) {
                const remat = remats.items[next];
                if (remat.block != block_index or remat.index != index) break;

                var clone = originals[remat.vreg].?;
                clone.dst = remat.fresh;
                renamed[remat.vreg] = remat.fresh;
                try rebuilt.append(arena, clone);
            }

            var rewritten = inst;
            if (next != first) {
                try rewriteInstUses(arena, &rewritten, renamed);
                for (remats.items[first..next]) |remat| renamed[remat.vreg] = remat.vreg;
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

const Rename = struct {
    old: mir.VReg,
    new: mir.VReg,
};

const BlockPlan = struct {
    renames: std.ArrayList(Rename) = .empty,
    copies: std.ArrayList(mir.Inst) = .empty,
};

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

fn containsBlock(blocks: []const u32, wanted: u32) bool {
    return std.sort.binarySearch(u32, blocks, wanted, orderBlock) != null;
}

fn orderBlock(wanted: u32, item: u32) std.math.Order {
    return std.math.order(wanted, item);
}

const Loops = struct {
    analysis: *const ssa_flow.Analysis,
    offsets: []u32,
    containing: []u32,
    dominated: []bool,
    visited: []u32,

    fn init(arena: std.mem.Allocator, analysis: *const ssa_flow.Analysis) !Loops {
        const offsets = try arena.alloc(u32, analysis.block_count + 1);
        @memset(offsets, 0);
        const dominated = try arena.alloc(bool, analysis.loops.len);
        for (analysis.loops, dominated) |loop, *header_dominates_all| {
            header_dominates_all.* = true;
            for (loop.blocks) |block| {
                offsets[block] += 1;
                if (!analysis.dominates(loop.header, block)) header_dominates_all.* = false;
            }
        }

        var total: u32 = 0;
        for (offsets) |*offset| {
            total += offset.*;
            offset.* = total;
        }

        const containing = try arena.alloc(u32, total);
        for (analysis.loops, 0..) |loop, loop_index| {
            for (loop.blocks) |block| {
                offsets[block] -= 1;
                containing[offsets[block]] = @intCast(loop_index);
            }
        }

        const visited = try arena.alloc(u32, analysis.loops.len);
        @memset(visited, 0);

        return .{
            .analysis = analysis,
            .offsets = offsets,
            .containing = containing,
            .dominated = dominated,
            .visited = visited,
        };
    }

    fn preferred(self: *const Loops, candidate: u32, current: u32) bool {
        const a = self.analysis.loops[candidate];
        const b = self.analysis.loops[current];
        const a_depth = self.analysis.block_depth[a.header];
        const b_depth = self.analysis.block_depth[b.header];
        if (a_depth != b_depth) return a_depth > b_depth;
        if (a.blocks.len != b.blocks.len) return a.blocks.len < b.blocks.len;
        return candidate < current;
    }

    // NOTE: `stamp` must differ between calls, and not be zero.
    fn choose(self: *const Loops, users: []const u32, def_block: ?u32, stamp: u32) ?u32 {
        var best: ?u32 = null;
        for (users) |user| {
            for (self.containing[self.offsets[user]..self.offsets[user + 1]]) |loop_index| {
                if (self.visited[loop_index] == stamp) continue;
                self.visited[loop_index] = stamp;
                if (!self.dominated[loop_index]) continue;

                const loop = self.analysis.loops[loop_index];
                if (def_block) |db| {
                    if (containsBlock(loop.blocks, db)) continue;
                    if (!self.analysis.dominates(db, loop.header)) continue;
                }

                if (best == null or self.preferred(loop_index, best.?)) best = loop_index;
            }
        }
        return best;
    }
};

fn collectSourceLocs(arena: std.mem.Allocator, func: *const mir.Function, limit: usize) ![]?ir.SourceLoc {
    const locs = try arena.alloc(?ir.SourceLoc, limit);
    @memset(locs, null);
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            const dst = inst.dst orelse continue;
            if (dst < limit) locs[dst] = inst.source_loc;
        }
    }
    return locs;
}

fn applyPlans(arena: std.mem.Allocator, func: *mir.Function, plans: []const BlockPlan, limit: usize) !void {
    const renamed = try arena.alloc(mir.VReg, limit);
    for (renamed, 0..) |*new, old| {
        new.* = @intCast(old);
    }

    for (plans, func.blocks) |plan, *block| {
        if (plan.copies.items.len == 0 and plan.renames.items.len == 0) continue;

        for (plan.renames.items) |rename| renamed[rename.old] = rename.new;
        for (block.insts) |*inst| {
            try rewriteInstUses(arena, inst, renamed);
        }
        for (plan.renames.items) |rename| renamed[rename.old] = rename.old;

        const copies = plan.copies.items;
        if (copies.len == 0) continue;

        const insts = try arena.alloc(mir.Inst, copies.len + block.insts.len);
        for (copies, 0..) |copy, index| {
            insts[copies.len - 1 - index] = copy;
        }
        @memcpy(insts[copies.len..], block.insts);
        block.insts = insts;
    }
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
    const loop_region = try arena.alloc(u32, block_count);
    @memset(loop_region, 0);
    const users = try collectUsers(arena, func, limit);
    const loops = try Loops.init(arena, analysis);
    const source_locs = try collectSourceLocs(arena, func, limit);
    const plans = try arena.alloc(BlockPlan, block_count);
    @memset(plans, .{});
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

        const source_loc = source_locs[vi];
        const stamp = v + 1;

        if (loops.choose(users[vi].items, def_block, stamp)) |loop_index| {
            const loop = analysis.loops[loop_index];
            const fresh = try appendVReg(arena, &vregs, func, func.vregs[v].ty, loop.header);
            for (users[vi].items) |block_index| {
                if (!containsBlock(loop.blocks, block_index)) continue;
                loop_region[block_index] = stamp;
                try plans[block_index].renames.append(arena, .{ .old = v, .new = fresh });
            }
            const copy_inst = try makeMove(arena, fresh, v, func.vregs[v].ty, source_loc);
            try plans[loop.header].copies.append(arena, copy_inst);
        }

        const own_block: ?u32 = if (analysis.defs[vi].kind == .inst) def_block else null;
        var use_block_count: usize = 0;
        var splittable_blocks: usize = 0;
        for (users[vi].items) |block_index| {
            if (loop_region[block_index] == stamp) continue;
            use_block_count += 1;
            if (own_block == block_index) continue;
            splittable_blocks += 1;
        }
        if (use_block_count < 2 or splittable_blocks == 0) continue;

        for (users[vi].items) |block_index| {
            if (loop_region[block_index] == stamp or own_block == block_index) continue;
            const fresh = try appendVReg(arena, &vregs, func, func.vregs[v].ty, block_index);
            try plans[block_index].renames.append(arena, .{ .old = v, .new = fresh });
            const copy_inst = try makeMove(arena, fresh, v, func.vregs[v].ty, source_loc);
            try plans[block_index].copies.append(arena, copy_inst);
        }
    }

    try applyPlans(arena, func, plans, limit);
}
