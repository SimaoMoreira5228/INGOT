const std = @import("std");
const ir = @import("../../ir/mod.zig");
const mir = @import("../../mir/mod.zig");
const mir_flow = @import("../../mir/flow.zig");
const target = @import("../../mir/target.zig");
const aliasing = @import("aliasing.zig");
const ssa_cfg = @import("cfg.zig");
const ssa_flow = @import("flow.zig");
const ssa_next_use = @import("next_use.zig");
const ssa_rewrite = @import("rewrite.zig");
const ssa_spill = @import("spill.zig");
const SpillCause = @import("alloc.zig").SpillCause;
const Placement = @import("store_placement.zig").Placement;
const Edges = @import("edges.zig").Edges;
const Causes = @import("causes.zig").Causes;

const never = ssa_next_use.never;
const none: mir.VReg = std.math.maxInt(mir.VReg);

fn orderIndex(wanted: u32, item: u32) std.math.Order {
    return std.math.order(wanted, item);
}

const Held = struct {
    value: mir.VReg,
    name: mir.VReg,

    fn earlier(_: void, a: Held, b: Held) bool {
        return a.value < b.value;
    }

    fn order(value: mir.VReg, held: Held) std.math.Order {
        return std.math.order(value, held.value);
    }
};

const Candidate = struct {
    held: Held,
    distance: u32,
    // NOTE: some path into the block would have to reload it.
    partial: bool = false,

    fn nearer(_: void, a: Candidate, b: Candidate) bool {
        if (a.partial != b.partial) return b.partial;
        if (a.distance != b.distance) return a.distance < b.distance;
        return a.held.value < b.held.value;
    }
};

// NOTE: a walk can ban more values than the last, so the walks are cut off here.
const max_rewalks = 4;

const Header = struct {
    block: u32,
    held: []const Held,
    // NOTE: the predecessors walked after the block.
    unseen: []const u32,

    const Kept = struct { block: u32, value: mir.VReg };
};

const Spiller = struct {
    arena: std.mem.Allocator,
    func: *mir.Function,
    analysis: *const ssa_flow.Analysis,
    next: ssa_next_use.NextUse,
    config: *const target.Config,
    pools: ssa_spill.ClassPools,
    forced: ?[]const bool,

    vregs: std.ArrayList(mir.VRegInfo) = .empty,
    // NOTE: the values held in registers, and the register each is read from.
    resident: mir_flow.LiveSet,
    name: []mir.VReg,
    // NOTE: the stack-bound copy of a value that some use needs from the stack.
    home: []mir.VReg,
    constant: []?mir.Inst,
    renamed: []mir.VReg,
    positions: []std.ArrayList(u32),
    touched: std.ArrayList(mir.VReg) = .empty,
    exits: []?[]const Held,
    // NOTE: the values each block is entered with in the registers that defined them.
    unrenamed: [][]const mir.VReg,
    edges: Edges,
    causes: Causes,
    headers: std.ArrayList(Header) = .empty,
    // NOTE: values a loop header may not keep in a register, found by an earlier walk.
    banned: std.AutoHashMapUnmanaged(Header.Kept, void) = .empty,
    block: u32 = 0,

    fn isForced(self: *const Spiller, vreg: mir.VReg) bool {
        const flags = self.forced orelse return false;
        return vreg < flags.len and flags[vreg];
    }

    fn isTracked(self: *const Spiller, vreg: mir.VReg) bool {
        return vreg < self.analysis.vcount and !self.analysis.ignored[vreg] and !self.isForced(vreg);
    }

    fn isFpr(self: *const Spiller, vreg: mir.VReg) bool {
        return ssa_spill.usesFpr(self.vregs.items[vreg].ty);
    }

    fn newVReg(self: *Spiller, of: mir.VReg) !mir.VReg {
        const fresh = self.vregs.items.len;
        if (fresh >= none) return error.OutputTooLarge;
        const info = mir.VRegInfo{ .ty = self.vregs.items[of].ty, .def_block = self.block, .param = .none };
        try self.vregs.append(self.arena, info);
        self.func.vregs = self.vregs.items;
        try self.causes.inherit(of);
        return @intCast(fresh);
    }

    fn homeOf(self: *Spiller, value: mir.VReg) !mir.VReg {
        if (self.home[value] == none) self.home[value] = try self.newVReg(value);
        return self.home[value];
    }

    fn hold(self: *Spiller, value: mir.VReg, name: mir.VReg) !void {
        self.name[value] = name;
        try self.resident.add(value);
    }

    fn distanceAfter(self: *const Spiller, value: mir.VReg, index: u32) u32 {
        const uses = self.positions[value].items;
        const following = std.sort.upperBound(u32, uses, index, orderIndex);
        if (following < uses.len) return uses[following] - index;
        if (!mir_flow.BlockFlow.contains(self.analysis.live[self.block].live_out, value)) return never;

        const length: u32 = @intCast(self.func.blocks[self.block].insts.len);
        return (length - index) +| self.next.fromExit(self.func, self.block, value);
    }

    const Farthest = struct {
        value: mir.VReg,
        distance: u32,
    };

    fn farthest(self: *const Spiller, fpr: bool, index: u32, pinned: []const mir.VReg) ?Farthest {
        var found: ?Farthest = null;
        for (self.resident.items.items) |value| {
            if (self.isFpr(value) != fpr) continue;
            if (std.mem.indexOfScalar(mir.VReg, pinned, value) != null) continue;
            const distance = self.distanceAfter(value, index);
            const beats = if (found) |best|
                distance > best.distance or (distance == best.distance and value > best.value)
            else
                true;
            if (beats) found = .{ .value = value, .distance = distance };
        }
        return found;
    }

    fn held(self: *const Spiller, fpr: bool) usize {
        var count: usize = 0;
        for (self.resident.items.items) |value| {
            count += @intFromBool(self.isFpr(value) == fpr);
        }
        return count;
    }

    fn limit(self: *Spiller, fpr: bool, capacity: usize, index: u32, pinned: []const mir.VReg, cause: SpillCause) void {
        var count = self.held(fpr);
        while (count > capacity) : (count -= 1) {
            const victim = self.farthest(fpr, index, pinned) orelse return;
            self.resident.remove(victim.value);
            self.causes.lose(victim.value, cause);
        }
    }

    fn collectPositions(self: *Spiller) !void {
        for (self.touched.items) |value| {
            self.positions[value].clearRetainingCapacity();
        }
        self.touched.clearRetainingCapacity();

        var sink = PositionSink{ .spiller = self };
        for (self.func.blocks[self.block].insts) |inst| {
            try mir_flow.visitUses(inst, .{}, &sink);
            sink.index += 1;
        }
    }

    // NOTE: a register is inherited only when every predecessor seen so far reads the value from the
    // same one, which therefore dominates this block.
    fn enter(self: *Spiller, predecessors: []const u32) !void {
        try self.resident.reset(&.{});
        const flow = &self.analysis.live[self.block];
        const is_entry = self.block == self.func.entry;

        var has_unseen = false;
        var reducible = true;
        var first_seen: ?[]const Held = null;
        for (predecessors) |predecessor| {
            if (self.exits[predecessor]) |exit| {
                if (first_seen == null) first_seen = exit;
            } else {
                has_unseen = true;
                reducible = reducible and self.analysis.dominates(self.block, predecessor);
            }
        }

        // NOTE: entered at two places, a loop may be reached without passing the reload that names a value.
        var candidates: [2]std.ArrayList(Candidate) = .{ .empty, .empty };
        const is_join = !has_unseen and predecessors.len > 1 and self.hasDistinctEdges(predecessors);
        if (is_join) {
            try self.collectMergeable(predecessors, &candidates);
        } else if (first_seen) |exit| {
            inherit: for (exit) |entry| {
                if (!mir_flow.BlockFlow.contains(flow.live_in, entry.value)) continue;
                if (!reducible and entry.name != entry.value) continue;
                for (predecessors) |predecessor| {
                    const other = self.exits[predecessor] orelse continue;
                    const at = std.sort.binarySearch(Held, other, entry.value, Held.order) orelse continue :inherit;
                    if (other[at].name != entry.name) continue :inherit;
                }
                const distance = self.next.fromEntry(self.block, entry.value);
                if (has_unseen and self.banned.contains(.{ .block = self.block, .value = entry.value })) continue;
                const class = @intFromBool(self.isFpr(entry.value));
                try candidates[class].append(self.arena, .{ .held = entry, .distance = distance });
            }
        }

        const preheader = if (has_unseen and reducible) self.soleEntry(predecessors) else null;
        if (preheader) |from| try self.collectLoopReloads(from, &candidates);

        var room = [2]usize{ self.pools.gpr.len, self.pools.fpr.len };
        if (has_unseen or is_join) {
            for (self.func.blocks[self.block].params) |param| {
                if (self.isTracked(param)) room[@intFromBool(self.isFpr(param))] -|= 1;
            }
        }
        for (candidates, room) |list, free| {
            std.mem.sort(Candidate, list.items, {}, Candidate.nearer);
            for (list.items[0..@min(free, list.items.len)]) |candidate| {
                var name = candidate.held.name;
                if (name == none and is_join) name = try self.merge(predecessors, candidate.held.value);
                if (name == none) {
                    const entry = try self.edges.own(preheader.?, self.block);
                    name = try self.reloadAtEndOf(entry, candidate.held.value);
                }
                try self.hold(candidate.held.value, name);
            }
        }

        for (self.func.blocks[self.block].params) |param| {
            if (self.isTracked(param)) try self.hold(param, param);
        }
        if (self.causes.wanted()) self.classifyMissing(predecessors, has_unseen);
        if (is_entry) {
            for (self.func.params) |param| {
                if (self.isTracked(param)) try self.hold(param, param);
            }
        }
    }

    // NOTE: says why each value that is live here did not arrive in a register.
    fn classifyMissing(self: *Spiller, predecessors: []const u32, has_unseen: bool) void {
        for (self.analysis.live[self.block].live_in) |value| {
            if (!self.isTracked(value) or self.resident.has(value)) continue;

            var holding: usize = 0;
            var seen: usize = 0;
            var agreed: ?mir.VReg = null;
            var differs = false;
            for (predecessors) |predecessor| {
                if (self.exits[predecessor] == null) continue;
                seen += 1;
                const name = self.heldAtExit(predecessor, value) orelse continue;
                holding += 1;
                differs = differs or (agreed != null and agreed.? != name);
                agreed = name;
            }
            if (holding == 0) continue;

            const cause: SpillCause = if (holding != seen)
                .dropped_at_join
            else if (differs)
                .names_differ
            else if (has_unseen and self.banned.contains(.{ .block = self.block, .value = value }))
                .lost_in_loop
            else
                .loop_entry_full;
            self.causes.lose(value, cause);
        }
        for (self.func.blocks[self.block].params) |param| {
            if (self.isTracked(param) and !self.resident.has(param)) self.causes.lose(param, .block_parameter);
        }
    }

    // NOTE: a predecessor that reaches this block both ways may pass different arguments each way.
    fn hasDistinctEdges(self: *const Spiller, predecessors: []const u32) bool {
        for (predecessors) |predecessor| {
            const insts = self.func.blocks[predecessor].insts;
            switch (insts[insts.len - 1].extra) {
                .brif => |info| if (info.then_edge.target == info.else_edge.target) return false,
                .edge => {},
                else => return false,
            }
        }
        return true;
    }

    // NOTE: a value some path holds is worth a register, and one that every path holds comes first.
    // No name means that the paths disagree or that some have to reload it.
    fn collectMergeable(self: *Spiller, predecessors: []const u32, candidates: *[2]std.ArrayList(Candidate)) !void {
        for (self.analysis.live[self.block].live_in) |value| {
            if (!self.isTracked(value)) continue;

            var holding: usize = 0;
            var agreed: ?mir.VReg = null;
            var differs = false;
            for (predecessors) |predecessor| {
                const name = self.heldAtExit(predecessor, value) orelse continue;
                holding += 1;
                differs = differs or (agreed != null and agreed.? != name);
                agreed = name;
            }
            if (holding == 0) continue;

            const distance = self.next.fromEntry(self.block, value);
            const partial = holding != predecessors.len;
            const used_here = distance < self.func.blocks[self.block].insts.len;
            // NOTE: reloading for a value only carried through cost more than it saved.
            if (partial and !(used_here and holding * 2 >= predecessors.len)) continue;

            const name = if (partial or differs) none else agreed.?;
            const class = @intFromBool(self.isFpr(value));
            const held_value = Held{ .value = value, .name = name };
            try candidates[class].append(self.arena, .{ .held = held_value, .distance = distance, .partial = partial });
        }
    }

    fn heldAtExit(self: *const Spiller, block: u32, value: mir.VReg) ?mir.VReg {
        const exit = self.exits[block].?;
        const at = std.sort.binarySearch(Held, exit, value, Held.order) orelse return null;
        return exit[at].name;
    }

    fn merge(self: *Spiller, predecessors: []const u32, value: mir.VReg) !mir.VReg {
        const merged = try self.newVReg(value);
        try self.edges.addParam(self.block, merged);

        for (predecessors, 0..) |predecessor, position| {
            if (std.mem.indexOfScalar(u32, predecessors[0..position], predecessor) != null) continue;
            if (self.heldAtExit(predecessor, value)) |name| {
                try self.edges.pass(predecessor, self.block, name);
                continue;
            }
            const source = try self.edges.own(predecessor, self.block);
            try self.edges.pass(predecessor, self.block, try self.reloadAtEndOf(source, value));
        }
        return merged;
    }

    // NOTE: the one block that enters a loop from outside, whose edge into it can take reloads.
    fn soleEntry(self: *const Spiller, predecessors: []const u32) ?u32 {
        var entry: ?u32 = null;
        for (predecessors) |predecessor| {
            if (self.exits[predecessor] == null) continue;
            if (entry != null) return null;
            entry = predecessor;
        }
        const from = entry orelse return null;
        const insts = self.func.blocks[from].insts;
        return switch (insts[insts.len - 1].extra) {
            .edge => from,
            .brif => |info| if (info.then_edge.target != info.else_edge.target) from else null,
            else => null,
        };
    }

    // NOTE: values the loop uses that are on the stack on the way in, marked by having no name yet.
    fn collectLoopReloads(self: *Spiller, from: u32, candidates: *[2]std.ArrayList(Candidate)) !void {
        const exit = self.exits[from].?;
        for (self.analysis.live[self.block].live_in) |value| {
            if (!self.isTracked(value)) continue;
            if (std.sort.binarySearch(Held, exit, value, Held.order) != null) continue;
            const distance = self.next.fromEntry(self.block, value);
            if (distance >= ssa_next_use.loop_exit_penalty) continue;
            if (self.banned.contains(.{ .block = self.block, .value = value })) continue;
            const class = @intFromBool(self.isFpr(value));
            const unnamed = Held{ .value = value, .name = none };
            try candidates[class].append(self.arena, .{ .held = unnamed, .distance = distance });
        }
    }

    fn reloadAtEndOf(self: *Spiller, block: u32, value: mir.VReg) !mir.VReg {
        const insts = self.func.blocks[block].insts;
        const terminator = insts[insts.len - 1];
        var rebuilt: std.ArrayList(mir.Inst) = .empty;
        try rebuilt.appendSlice(self.arena, insts[0 .. insts.len - 1]);
        const fresh = try self.reload(value, terminator.source_loc, &rebuilt);
        try rebuilt.append(self.arena, terminator);
        self.func.blocks[block].insts = try rebuilt.toOwnedSlice(self.arena);
        return fresh;
    }

    fn leave(self: *Spiller) !void {
        const exit = try self.arena.alloc(Held, self.resident.items.items.len);
        for (self.resident.items.items, exit) |value, *out| {
            out.* = .{ .value = value, .name = self.name[value] };
        }
        std.mem.sort(Held, exit, {}, Held.earlier);
        self.exits[self.block] = exit;
    }

    fn reload(self: *Spiller, value: mir.VReg, source_loc: ?ir.SourceLoc, out: *std.ArrayList(mir.Inst)) !mir.VReg {
        const fresh = try self.newVReg(value);
        if (self.constant[value]) |definition| {
            var clone = definition;
            clone.dst = fresh;
            try out.append(self.arena, clone);
        } else {
            const home = try self.homeOf(value);
            const ty = self.vregs.items[value].ty;
            try out.append(self.arena, try ssa_rewrite.makeMove(self.arena, fresh, home, ty, source_loc));
        }
        return fresh;
    }

    // NOTE: decides which register or stack copy each operand is read from.
    fn readOperands(
        self: *Spiller,
        inst: *mir.Inst,
        index: u32,
        operands: []const mir.VReg,
        out: *std.ArrayList(mir.Inst),
    ) !void {
        const is_edge = inst.op.isTerminator();
        for (operands) |value| {
            if (self.resident.has(value)) {
                self.renamed[value] = self.name[value];
                continue;
            }

            const after = self.distanceAfter(value, index);
            const fpr = self.isFpr(value);
            const capacity = if (fpr) self.pools.fpr.len else self.pools.gpr.len;
            var worthwhile = !is_edge and after < ssa_next_use.loop_exit_penalty;
            if (worthwhile and self.held(fpr) >= capacity) {
                const victim = self.farthest(fpr, index, operands);
                worthwhile = victim != null and victim.?.distance > after;
            }

            if (worthwhile or self.constant[value] != null) {
                const fresh = try self.reload(value, inst.source_loc, out);
                try self.hold(value, fresh);
                self.limit(fpr, capacity, index, operands, .pressure);
                self.renamed[value] = fresh;
            } else {
                self.renamed[value] = try self.homeOf(value);
            }
        }

        try ssa_rewrite.rewriteInstUses(self.arena, inst, self.renamed);
        for (operands) |value| {
            self.renamed[value] = value;
        }
    }

    // NOTE: what a loop header keeps, other than its own parameters, which each iteration defines again.
    fn noteUnrenamed(self: *Spiller) !void {
        var values: std.ArrayList(mir.VReg) = .empty;
        for (self.resident.items.items) |value| {
            if (self.name[value] == value) try values.append(self.arena, value);
        }
        self.unrenamed[self.block] = values.items;
    }

    // NOTE: what a block keeps before every predecessor has been walked is checked afterwards.
    fn noteHeader(self: *Spiller, predecessors: []const u32) !void {
        var unseen: std.ArrayList(u32) = .empty;
        for (predecessors) |predecessor| {
            if (self.exits[predecessor] == null) try unseen.append(self.arena, predecessor);
        }
        if (unseen.items.len == 0) return;

        var kept: std.ArrayList(Held) = .empty;
        const params = self.func.blocks[self.block].params;
        for (self.resident.items.items) |value| {
            if (std.mem.indexOfScalar(mir.VReg, params, value) != null) continue;
            try kept.append(self.arena, .{ .value = value, .name = self.name[value] });
        }
        try self.headers.append(self.arena, .{ .block = self.block, .held = kept.items, .unseen = unseen.items });
    }

    // NOTE: a register a header keeps but the back edge has lost stays live around the whole loop,
    // unknown to the walk, so such a value is not to be kept there at all.
    fn banLost(self: *Spiller) !bool {
        var found = false;
        for (self.headers.items) |header| {
            for (header.held) |kept| {
                for (header.unseen) |predecessor| {
                    const exit = self.exits[predecessor] orelse continue;
                    const at = std.sort.binarySearch(Held, exit, kept.value, Held.order);
                    if (at != null and exit[at.?].name == kept.name) continue;
                    try self.banned.put(self.arena, .{ .block = header.block, .value = kept.value }, {});
                    found = true;
                    break;
                }
            }
        }
        return found;
    }

    fn walk(self: *Spiller, predecessors: []const u32) !void {
        try self.collectPositions();
        try self.enter(predecessors);
        try self.noteUnrenamed();
        try self.noteHeader(predecessors);
        const current = &self.func.blocks[self.block];

        var rebuilt: std.ArrayList(mir.Inst) = .empty;
        try rebuilt.ensureTotalCapacity(self.arena, current.insts.len);
        var operands: std.ArrayList(mir.VReg) = .empty;

        for (current.insts, 0..) |original, position| {
            const index: u32 = @intCast(position);
            var inst = original;
            const taken = @popCount(ssa_spill.clobbered(self.func, self.config, inst));
            const gprs = self.pools.gpr.len - taken;
            const fprs = self.pools.fpr.len;

            operands.clearRetainingCapacity();
            var sink = OperandSink{ .spiller = self, .operands = &operands };
            try mir_flow.visitUses(inst, .{}, &sink);
            self.limit(false, gprs, index -| 1, operands.items, .pressure);
            self.limit(true, fprs, index -| 1, operands.items, .pressure);
            try self.readOperands(&inst, index, operands.items, &rebuilt);

            for (operands.items) |value| {
                if (self.distanceAfter(value, index) == never) self.resident.remove(value);
            }

            if (inst.dst) |dst| {
                if (self.isTracked(dst) and self.distanceAfter(dst, index) != never) {
                    const fpr = self.isFpr(dst);
                    self.limit(fpr, (if (fpr) fprs else gprs) -| 1, index, &.{}, .pressure);
                    try self.hold(dst, dst);
                }
            }

            if (inst.op == .call) {
                const produced: []const mir.VReg = if (inst.dst) |dst| &.{dst} else &.{};
                self.limit(false, self.pools.gpr_callee, index, produced, .call);
                self.limit(true, self.pools.fpr_callee, index, produced, .call);
            }
            try rebuilt.append(self.arena, inst);
        }

        current.insts = try rebuilt.toOwnedSlice(self.arena);
        try self.leave();
    }

    fn appendStoreAtDefinition(
        self: *Spiller,
        placement: Placement,
        value: mir.VReg,
        source_loc: ?ir.SourceLoc,
        out: *std.ArrayList(mir.Inst),
    ) !void {
        if (value < placement.moved.len and placement.moved[value]) return;
        try self.appendStore(value, source_loc, out);
    }

    fn appendStore(self: *Spiller, value: mir.VReg, source_loc: ?ir.SourceLoc, out: *std.ArrayList(mir.Inst)) !void {
        if (value >= self.home.len or self.home[value] == none) return;
        const ty = self.vregs.items[value].ty;
        const store = try ssa_rewrite.makeMove(self.arena, self.home[value], value, ty, source_loc);
        try out.append(self.arena, store);
    }

    // NOTE: a reload read once, where it is made, gains nothing over reading the stack copy itself.
    fn foldSingleReads(self: *Spiller, loaded_from: usize) !void {
        const reads = try self.arena.alloc(u32, self.vregs.items.len);
        @memset(reads, 0);
        var counter = CountSink{ .reads = reads };
        for (self.func.blocks) |block| {
            for (block.insts) |inst| try mir_flow.visitUses(inst, .{}, &counter);
        }

        const renamed = try self.arena.alloc(mir.VReg, self.vregs.items.len);
        for (renamed, 0..) |*name, vreg| name.* = @intCast(vreg);
        const here = try self.arena.alloc(u32, self.vregs.items.len);
        @memset(here, 0);
        var local = CountSink{ .reads = here };

        for (self.func.blocks) |*block| {
            for (block.insts) |inst| try mir_flow.visitUses(inst, .{}, &local);

            var kept: usize = 0;
            for (block.insts) |inst| {
                if (inst.op == .mov and inst.dst != null) {
                    const dst = inst.dst.?;
                    if (dst >= loaded_from and reads[dst] == 1 and here[dst] == 1) {
                        renamed[dst] = inst.operands[0];
                        continue;
                    }
                }
                block.insts[kept] = inst;
                try ssa_rewrite.rewriteInstUses(self.arena, &block.insts[kept], renamed);
                kept += 1;
            }
            for (block.insts) |inst| try mir_flow.visitUses(inst, .{}, &ClearSink{ .reads = here });
            block.insts = block.insts[0..kept];
        }
    }

    fn isUnreadConstant(self: *const Spiller, value: mir.VReg, read: []const bool) bool {
        return value < self.constant.len and self.constant[value] != null and !read[value];
    }

    fn registerReads(self: *const Spiller) ![]bool {
        const read = try self.arena.alloc(bool, self.vregs.items.len);
        @memset(read, false);
        var sink = ReadSink{ .read = read };
        for (self.func.blocks) |block| {
            for (block.insts) |inst| try mir_flow.visitUses(inst, .{}, &sink);
        }
        return read;
    }

    // NOTE: a value nothing reads from a register is itself the stack value, or is not needed at all.
    fn dropUnreadRegisters(self: *Spiller, read: []const bool) ![]const mir.VReg {
        const renamed = try self.arena.alloc(mir.VReg, self.vregs.items.len);
        for (renamed, 0..) |*name, vreg| name.* = @intCast(vreg);
        var own_slot: std.ArrayList(mir.VReg) = .empty;
        for (self.home, 0..) |*home, value| {
            if (home.* == none or read[value]) continue;
            renamed[home.*] = @intCast(value);
            home.* = none;
            try own_slot.append(self.arena, @intCast(value));
        }
        if (own_slot.items.len == 0) return &.{};
        for (self.func.blocks) |block| {
            for (block.insts) |*inst| try ssa_rewrite.rewriteInstUses(self.arena, inst, renamed);
        }
        return own_slot.items;
    }

    // NOTE: each value read from the stack is written there once, right after its definition.
    fn insertStores(self: *Spiller, read: []const bool) !void {
        const origins = try self.edges.origins();
        const placement = try Placement.compute(self.arena, self.func, self.analysis, .{
            .origins = origins,
            .home = self.home,
            .unrenamed = self.unrenamed,
            .vreg_count = self.vregs.items.len,
        });
        for (self.func.blocks, 0..) |*block, block_index| {
            var rebuilt: std.ArrayList(mir.Inst) = .empty;
            try rebuilt.ensureTotalCapacity(self.arena, block.insts.len);
            if (block_index == self.func.entry) {
                for (self.func.params) |param| try self.appendStoreAtDefinition(placement, param, null, &rebuilt);
            }
            for (block.params) |param| try self.appendStoreAtDefinition(placement, param, null, &rebuilt);
            for (placement.moved_to[block_index].items) |value| try self.appendStore(value, null, &rebuilt);

            var defined: std.ArrayList(mir.Inst) = .empty;
            for (block.insts, 0..) |inst, index| {
                const unneeded = if (inst.dst) |dst| self.isUnreadConstant(dst, read) else false;
                if (!unneeded) {
                    try rebuilt.append(self.arena, inst);
                    if (inst.dst) |dst| try self.appendStoreAtDefinition(placement, dst, inst.source_loc, &defined);
                }

                // NOTE: further results are read from registers the instruction left behind.
                const following = if (index + 1 < block.insts.len) block.insts[index + 1].op else .mov;
                if (following == .call_result or following == .asm_result or following == .overflow) continue;
                try rebuilt.appendSlice(self.arena, defined.items);
                defined.clearRetainingCapacity();
            }
            block.insts = try rebuilt.toOwnedSlice(self.arena);
        }
    }
};

const CountSink = struct {
    reads: []u32,

    pub fn use(self: *CountSink, value: mir.VReg) error{}!void {
        if (value < self.reads.len) self.reads[value] += 1;
    }
};

const ClearSink = struct {
    reads: []u32,

    pub fn use(self: *const ClearSink, value: mir.VReg) error{}!void {
        if (value < self.reads.len) self.reads[value] = 0;
    }
};

const ReadSink = struct {
    read: []bool,

    pub fn use(self: *ReadSink, value: mir.VReg) error{}!void {
        if (value < self.read.len) self.read[value] = true;
    }
};

const PositionSink = struct {
    spiller: *Spiller,
    index: u32 = 0,

    pub fn use(self: *PositionSink, value: mir.VReg) !void {
        if (value >= self.spiller.positions.len) return;
        const list = &self.spiller.positions[value];
        if (list.getLastOrNull() == self.index) return;
        if (list.items.len == 0) try self.spiller.touched.append(self.spiller.arena, value);
        try list.append(self.spiller.arena, self.index);
    }
};

const OperandSink = struct {
    spiller: *const Spiller,
    operands: *std.ArrayList(mir.VReg),

    pub fn use(self: *OperandSink, value: mir.VReg) !void {
        if (!self.spiller.isTracked(value)) return;
        if (std.mem.indexOfScalar(mir.VReg, self.operands.items, value) != null) return;
        try self.operands.append(self.spiller.arena, value);
    }
};

fn constantDefinitions(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    vcount: usize,
) ![]?mir.Inst {
    const definitions = try arena.alloc(?mir.Inst, vcount);
    @memset(definitions, null);
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            const dst = inst.dst orelse continue;
            if (dst >= vcount or !aliasing.isRematOp(inst.op)) continue;
            if (inst.operands.len != 0 or inst.addr_index != null) continue;
            definitions[dst] = inst;
        }
    }
    return definitions;
}

// NOTE: rewrites the function so that values are reloaded where registers run short, following
// Belady's rule of giving up the value used farthest ahead. Returns the values that live on the stack.
pub fn insertReloads(
    arena: std.mem.Allocator,
    func: *mir.Function,
    analysis: *const ssa_flow.Analysis,
    config: *const target.Config,
    opt_level: u8,
    forced: ?[]const bool,
    causes: ?*std.ArrayList(SpillCause),
) ![]bool {
    const vcount = analysis.vcount;
    var spiller = Spiller{
        .arena = arena,
        .func = func,
        .analysis = analysis,
        .next = try ssa_next_use.compute(arena, func, analysis),
        .config = config,
        .pools = try ssa_spill.classPools(arena, func, config),
        .forced = forced,
        .edges = .{ .arena = arena, .func = func },
        .causes = try Causes.init(arena, causes, vcount),
        .resident = try mir_flow.LiveSet.init(arena, vcount),
        .name = try arena.alloc(mir.VReg, vcount),
        .home = try arena.alloc(mir.VReg, vcount),
        .constant = try constantDefinitions(arena, func, vcount),
        .renamed = try arena.alloc(mir.VReg, vcount),
        .positions = try arena.alloc(std.ArrayList(u32), vcount),
        .exits = try arena.alloc(?[]const Held, func.blocks.len),
        .unrenamed = try arena.alloc([]const mir.VReg, func.blocks.len),
    };
    try spiller.vregs.appendSlice(arena, func.vregs);
    @memset(spiller.home, none);
    @memset(spiller.positions, .empty);
    @memset(spiller.exits, null);
    @memset(spiller.unrenamed, &.{});
    for (spiller.renamed, 0..) |*name, vreg| name.* = @intCast(vreg);
    if (opt_level < 2) @memset(spiller.constant, null);

    const successors = try arena.alloc(ssa_cfg.Successors, func.blocks.len);
    for (func.blocks, successors) |*block, *out| out.* = ssa_cfg.successorsOf(block);
    const predecessors = try ssa_cfg.buildPredecessors(arena, func.blocks.len, successors);

    const original = try arena.dupe(mir.Block, func.blocks);
    var rewalks: u8 = 0;
    while (true) : (rewalks += 1) {
        for (analysis.rpo) |block| {
            spiller.block = block;
            try spiller.walk(predecessors[block]);
        }
        if (rewalks == max_rewalks or !try spiller.banLost()) break;
        func.blocks = try arena.dupe(mir.Block, original);
        spiller.edges.splits.clearRetainingCapacity();
        spiller.vregs.shrinkRetainingCapacity(vcount);
        spiller.causes.restart();
        func.vregs = spiller.vregs.items;
        @memset(spiller.home, none);
        @memset(spiller.exits, null);
        spiller.headers.clearRetainingCapacity();
    }
    try spiller.foldSingleReads(vcount);
    const read = try spiller.registerReads();
    const own_slot = try spiller.dropUnreadRegisters(read);
    try spiller.insertStores(read);
    for (own_slot) |value| spiller.causes.keep(value);

    const on_stack = try arena.alloc(bool, func.vregs.len);
    @memset(on_stack, false);
    if (forced) |flags| {
        const known = @min(flags.len, vcount);
        @memcpy(on_stack[0..known], flags[0..known]);
    }
    for (spiller.home) |home| {
        if (home != none) on_stack[home] = true;
    }
    for (own_slot) |value| on_stack[value] = true;
    return on_stack;
}
