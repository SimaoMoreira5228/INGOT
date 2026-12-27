const std = @import("std");
const mir = @import("../../mir/mod.zig");
const mir_flow = @import("../../mir/flow.zig");
const target = @import("../../mir/target.zig");
const aliasing = @import("aliasing.zig");
const ssa_flow = @import("flow.zig");
const ssa_spill = @import("spill.zig");
const Points = @import("points.zig").Points;

const no_pos: u32 = std.math.maxInt(u32);

pub const Segment = struct {
    start: u32,
    end: u32,
};

const Found = struct {
    vreg: mir.VReg,
    segment: Segment,
};

pub const Ranges = struct {
    func: *const mir.Function,
    analysis: *const ssa_flow.Analysis,
    offsets: []u32,
    segments: []Segment,
    def_pos: []u32,
    call_crossing: []bool,
    // NOTE: scratch registers destroyed while live or holding the instruction's operands or result.
    forbidden: []u32,

    pub fn of(self: *const Ranges, vreg: mir.VReg) []const Segment {
        return self.segments[self.offsets[vreg]..self.offsets[vreg + 1]];
    }

    fn covers(self: *const Ranges, vreg: mir.VReg, pos: u32) bool {
        const segments = self.of(vreg);
        const index = firstEndingFrom(segments, pos);
        return index < segments.len and segments[index].start <= pos;
    }

    pub fn interfere(self: *const Ranges, a: mir.VReg, b: mir.VReg) bool {
        if (a == b or self.of(a).len == 0 or self.of(b).len == 0) return false;
        if (self.isCopyOf(a, b)) return self.liveIntoSameBlock(a, b);
        if (self.isCopyOf(b, a)) return self.liveIntoSameBlock(b, a);
        return self.covers(a, self.def_pos[b]) or self.covers(b, self.def_pos[a]);
    }

    fn isCopyOf(self: *const Ranges, dst: mir.VReg, src: mir.VReg) bool {
        const def = self.analysis.defs[dst];
        if (def.kind != .inst) return false;

        const inst = &self.func.blocks[def.block].insts[def.index];
        return aliasing.copiedSource(self.func.vregs, inst) == src;
    }

    // NOTE: a copy and its source hold one value, and clash only where both enter a block.
    pub fn liveIntoSameBlock(self: *const Ranges, copy: mir.VReg, source: mir.VReg) bool {
        const a = self.of(copy);
        const b = self.of(source);
        var i: usize = 0;
        var j: usize = 0;
        while (i < a.len and j < b.len) {
            if (a[i].start < b[j].start) {
                i += 1;
                continue;
            }

            if (a[i].start > b[j].start) {
                j += 1;
                continue;
            }

            if (a[i].start != self.def_pos[copy]) return true;
            i += 1;
            j += 1;
        }
        return false;
    }
};

pub fn firstEndingFrom(segments: []const Segment, pos: u32) usize {
    var low: usize = 0;
    var high: usize = segments.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (segments[middle].end < pos) {
            low = middle + 1;
        } else {
            high = middle;
        }
    }
    return low;
}

const Builder = struct {
    arena: std.mem.Allocator,
    open: mir_flow.LiveSet,
    end_at: []u32,
    ignored: []const bool,
    found: std.ArrayList(Found) = .empty,
    def_pos: []u32,
    call_crossing: []bool,
    forbidden: []u32,
    next_call: u32 = no_pos,
    next_clobber: [32]u32 = @splat(no_pos),
    clobbered: u32 = 0,
    use_pos: u32 = 0,

    pub fn use(self: *Builder, vreg: mir.VReg) !void {
        try self.openAt(vreg, self.use_pos);
    }

    fn openAt(self: *Builder, vreg: mir.VReg, end: u32) !void {
        if (vreg >= self.ignored.len or self.ignored[vreg] or self.open.has(vreg)) return;
        try self.open.add(vreg);
        self.end_at[vreg] = end;
    }

    fn close(self: *Builder, vreg: mir.VReg, start: u32) !void {
        const end = if (self.open.has(vreg)) self.end_at[vreg] else start;
        self.open.remove(vreg);
        try self.found.append(self.arena, .{ .vreg = vreg, .segment = .{ .start = start, .end = end } });

        if (self.next_call != no_pos and self.next_call + 1 < end) self.call_crossing[vreg] = true;

        var bits = self.clobbered;
        while (bits != 0) : (bits &= bits - 1) {
            const bit = @ctz(bits);
            if (self.next_clobber[bit] <= end) self.forbidden[vreg] |= @as(u32, 1) << @intCast(bit);
        }
    }

    fn define(self: *Builder, vreg: mir.VReg, pos: u32) !void {
        if (vreg >= self.ignored.len or self.ignored[vreg]) return;
        self.def_pos[vreg] = pos;
        try self.close(vreg, pos);
    }

    fn block(
        self: *Builder,
        func: *const mir.Function,
        config: *const target.Config,
        points: *const Points,
        index: u32,
        live_out: []const mir.VReg,
    ) !void {
        const current = &func.blocks[index];
        const end = points.endPos(func, index);
        try self.open.reset(live_out);
        for (live_out) |vreg| {
            self.end_at[vreg] = end;
        }
        self.next_call = no_pos;
        self.next_clobber = @splat(no_pos);
        self.clobbered = 0;

        var inst_index = current.insts.len;
        while (inst_index > 0) {
            inst_index -= 1;
            const inst = current.insts[inst_index];
            const mask = ssa_spill.clobbered(func, config, inst);
            self.use_pos = points.usePos(index, inst_index);

            if (inst.dst) |dst| {
                const def_pos = points.defPos(index, inst_index);
                if (!self.ignored[dst]) {
                    self.forbidden[dst] |= mask;
                    try self.defineClashes(func, &inst, def_pos);
                }
                try self.define(dst, def_pos);
            }

            try mir_flow.visitUses(inst, .{}, self);

            if (inst.op.isCallLike() and inst_index + 1 < current.insts.len) self.next_call = self.use_pos;
            if (mask == 0) continue;

            self.clobbered |= mask;
            var bits = mask;
            while (bits != 0) : (bits &= bits - 1) {
                self.next_clobber[@ctz(bits)] = self.use_pos;
            }

            for (inst.operands) |operand| self.forbidden[operand] |= mask;
            if (inst.addr_index) |address| self.forbidden[address] |= mask;
        }

        const start = points.starts[index];
        for (current.params) |param| {
            try self.define(param, start);
        }

        if (index == func.entry) {
            for (func.params) |param| {
                try self.define(param, start);
            }
        }

        while (self.open.items.items.len > 0) {
            try self.close(self.open.items.items[self.open.items.items.len - 1], start);
        }
    }

    fn defineClashes(self: *Builder, func: *const mir.Function, inst: *const mir.Inst, def_pos: u32) !void {
        for (inst.operands) |operand| {
            if (aliasing.clashesWithDst(func.vregs, inst, operand)) try self.openAt(operand, def_pos);
        }

        if (inst.addr_index) |address| {
            if (aliasing.clashesWithDst(func.vregs, inst, address)) try self.openAt(address, def_pos);
        }

        switch (inst.extra) {
            .call => |callee_target| switch (callee_target) {
                .indirect => |callee| {
                    if (aliasing.clashesWithDst(func.vregs, inst, callee)) try self.openAt(callee, def_pos);
                },
                .symbol => {},
            },
            else => {},
        }
    }
};

pub fn build(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    analysis: *const ssa_flow.Analysis,
    config: *const target.Config,
    points: *const Points,
) !Ranges {
    const vcount = analysis.vcount;
    const def_pos = try arena.alloc(u32, vcount);
    @memset(def_pos, no_pos);
    const call_crossing = try arena.alloc(bool, vcount);
    @memset(call_crossing, false);
    const forbidden = try arena.alloc(u32, vcount);
    @memset(forbidden, 0);

    var builder = Builder{
        .arena = arena,
        .open = try mir_flow.LiveSet.init(arena, vcount),
        .end_at = try arena.alloc(u32, vcount),
        .ignored = analysis.ignored,
        .def_pos = def_pos,
        .call_crossing = call_crossing,
        .forbidden = forbidden,
    };

    var order_index = analysis.rpo.len;
    while (order_index > 0) {
        order_index -= 1;
        const block = analysis.rpo[order_index];
        try builder.block(func, config, points, block, analysis.live[block].live_out);
    }

    const offsets = try arena.alloc(u32, vcount + 1);
    @memset(offsets, 0);
    for (builder.found.items) |found| {
        offsets[found.vreg] += 1;
    }

    var total: u32 = 0;
    for (offsets) |*offset| {
        total += offset.*;
        offset.* = total;
    }

    const segments = try arena.alloc(Segment, builder.found.items.len);
    for (builder.found.items) |found| {
        offsets[found.vreg] -= 1;
        segments[offsets[found.vreg]] = found.segment;
    }

    return .{
        .func = func,
        .analysis = analysis,
        .offsets = offsets,
        .segments = segments,
        .def_pos = def_pos,
        .call_crossing = call_crossing,
        .forbidden = forbidden,
    };
}
