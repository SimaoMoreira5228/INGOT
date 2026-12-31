const std = @import("std");
const mir = @import("../mir/mod.zig");
const regalloc = @import("../regalloc/mod.zig");
const frame = @import("../mir/frame/layout.zig");
const sched_model = @import("model.zig");
const mir_analysis = @import("../mir/analysis.zig");

const max_reads = 16;
const max_writes = 4;
const max_schedule_region = 64;

const LocSet = struct {
    items: [max_reads]u16 = undefined,
    len: usize = 0,

    fn add(self: *LocSet, key: u16) void {
        for (self.items[0..self.len]) |existing| {
            if (existing == key) {
                return;
            }
        }
        if (self.len < self.items.len) {
            self.items[self.len] = key;
            self.len += 1;
        }
    }

    fn has(self: *const LocSet, key: u16) bool {
        for (self.items[0..self.len]) |existing| {
            if (existing == key) {
                return true;
            }
        }
        return false;
    }
};

const LocInfo = struct {
    reads: LocSet = .{},
    writes: LocSet = .{},
    clobbers: u32 = 0,

    fn touched(self: *const LocInfo) u32 {
        var mask: u32 = 0;
        for ([_]LocSet{ self.reads, self.writes }) |set| {
            for (set.items[0..set.len]) |key| {
                if (key < 32) mask |= @as(u32, 1) << @intCast(key);
            }
        }
        return mask;
    }
};

const Graph = struct {
    succs: []std.ArrayList(u32),
    indeg: []u32,
};

fn locationKey(location: regalloc.Location) ?u16 {
    return switch (location) {
        .gpr => |id| @as(u16, id),
        .fpr => |id| 256 + @as(u16, id),
        .slot, .unused => null,
    };
}

fn isMovableOp(op: mir.Op) bool {
    return switch (op) {
        .mov,
        .freeze,
        .const_int,
        .const_float,
        .const_null,
        .add,
        .sub,
        .mul,
        .and_,
        .or_,
        .xor,
        .shl,
        .lshr,
        .ashr,
        .popcount,
        .ctz,
        .clz,
        .byteswap,
        .rotl,
        .fadd,
        .fsub,
        .fmul,
        .fdiv,
        .fneg,
        .fabs,
        .icmp,
        .fcmp,
        .sext,
        .zext,
        .trunc,
        .bitcast,
        .sitofp,
        .uitofp,
        .fptosi,
        .fptoui,
        .fpext,
        .fptrunc,
        .select,
        .ptradd,
        .splat,
        .extract,
        .insert,
        .shuffle,
        => true,
        else => false,
    };
}

fn isRegisterVreg(func: *const mir.Function, alloc: *const regalloc.Alloc, vreg: mir.VReg) bool {
    if (vreg >= func.vregs.len or vreg >= alloc.locations.len) {
        return false;
    }
    const ty = func.vregs[vreg].ty;
    if (ty.isVoid() or ty.isWide()) {
        return false;
    }
    const location = alloc.locations[vreg];
    if (ty.isFloat()) {
        return switch (location) {
            .fpr => true,
            else => false,
        };
    }
    return switch (location) {
        .gpr => true,
        else => false,
    };
}

fn isMovable(func: *const mir.Function, alloc: *const regalloc.Alloc, inst: mir.Inst) bool {
    if (!isMovableOp(inst.op)) {
        return false;
    }
    const dst = inst.dst orelse return false;
    if (!isRegisterVreg(func, alloc, dst)) {
        return false;
    }
    for (inst.operands) |operand| {
        if (!isRegisterVreg(func, alloc, operand)) {
            return false;
        }
    }
    if (inst.addr_index) |index| {
        if (!isRegisterVreg(func, alloc, index)) {
            return false;
        }
    }
    if (inst.addr_alloca != null) {
        return false;
    }
    return switch (inst.extra) {
        .none, .cmp, .shuffle => true,
        else => false,
    };
}

fn containsVreg(values: []const mir.VReg, vreg: mir.VReg) bool {
    for (values) |value| {
        if (value == vreg) {
            return true;
        }
    }
    return false;
}

fn collectUseCounts(arena: std.mem.Allocator, func: *const mir.Function) ![]u32 {
    const counts = try arena.alloc(u32, func.vregs.len);
    @memset(counts, 0);
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            mir_analysis.addInstUses(counts, inst);
        }
    }
    return counts;
}

fn passesFlags(inst: mir.Inst, next: mir.Inst) bool {
    if (next.op == .overflow) return true;
    if (inst.op != .icmp and inst.op != .fcmp and inst.op != .overflow) return false;
    if (next.op != .brif and next.op != .select) return false;
    if (next.operands.len == 0) return false;
    const dst = inst.dst orelse return false;
    return next.operands[0] == dst;
}

fn isFusedBarrier(
    block: *const mir.Block,
    index: usize,
    use_counts: []const u32,
) bool {
    const inst = block.insts[index];
    if (index + 1 >= block.insts.len) {
        return false;
    }
    const next = block.insts[index + 1];
    if (passesFlags(inst, next)) {
        return true;
    }
    if (next.op == .call) {
        const dst = inst.dst orelse return false;
        if (dst < use_counts.len and use_counts[dst] == 1 and containsVreg(next.operands, dst)) {
            return true;
        }
    }
    if ((inst.op == .call or inst.op == .call_result) and next.op == .call_result) return true;
    return false;
}

fn locationForVreg(alloc: *const regalloc.Alloc, vreg: mir.VReg) ?u16 {
    if (vreg >= alloc.locations.len) {
        return null;
    }
    return locationKey(alloc.locations[vreg]);
}

fn collectLocInfo(
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    inst: mir.Inst,
) ?LocInfo {
    var info = LocInfo{};
    for (inst.operands) |operand| {
        if (operand >= func.vregs.len) {
            return null;
        }
        const key = locationForVreg(alloc, operand) orelse return null;
        info.reads.add(key);
    }
    if (inst.addr_index) |index| {
        const key = locationForVreg(alloc, index) orelse return null;
        info.reads.add(key);
    }
    switch (inst.extra) {
        .call => |target| switch (target) {
            .indirect => |callee| {
                const key = locationForVreg(alloc, callee) orelse return null;
                info.reads.add(key);
            },
            .symbol => {},
        },
        else => {},
    }
    const dst = inst.dst orelse return null;
    const write_key = locationForVreg(alloc, dst) orelse return null;
    if (info.writes.len < max_writes) {
        info.writes.items[info.writes.len] = write_key;
        info.writes.len += 1;
    }
    return info;
}

fn hasHazard(earlier: *const LocInfo, later: *const LocInfo) bool {
    if (earlier.clobbers & later.touched() != 0 or later.clobbers & earlier.touched() != 0) return true;
    for (later.reads.items[0..later.reads.len]) |read_key| {
        if (earlier.writes.has(read_key)) {
            return true;
        }
    }
    for (later.writes.items[0..later.writes.len]) |write_key| {
        if (earlier.reads.has(write_key)) {
            return true;
        }
        if (earlier.writes.has(write_key)) {
            return true;
        }
    }
    return false;
}

fn addEdge(graph: *Graph, arena: std.mem.Allocator, from: u32, to: u32) !void {
    if (from == to) {
        return;
    }
    for (graph.succs[from].items) |existing| {
        if (existing == to) {
            return;
        }
    }
    try graph.succs[from].append(arena, to);
    graph.indeg[to] += 1;
}

fn scheduleRegion(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    block: *mir.Block,
    start: usize,
    end: usize,
    model: *const sched_model.Model,
    config: anytype,
) !bool {
    const count = end - start;
    if (count < 2) {
        return false;
    }
    // TODO: regions over 64 instructions are skipped to cap pairwise hazards; index dependencies if profiled.
    if (count > max_schedule_region) return false;
    const infos = try arena.alloc(LocInfo, count);
    for (0..count) |offset| {
        const inst = block.insts[start + offset];
        infos[offset] = collectLocInfo(func, alloc, inst) orelse return false;
        if (config.clobbers) |query| infos[offset].clobbers = query(func, inst);
    }

    const succs = try arena.alloc(std.ArrayList(u32), count);
    for (succs) |*list| {
        list.* = .empty;
    }
    const indeg = try arena.alloc(u32, count);
    @memset(indeg, 0);
    var graph = Graph{ .succs = succs, .indeg = indeg };

    for (0..count) |i| {
        for (i + 1..count) |j| {
            if (hasHazard(&infos[i], &infos[j])) {
                try addEdge(&graph, arena, @intCast(i), @intCast(j));
            }
        }
    }

    const latency = try arena.alloc(u32, count);
    for (0..count) |offset| {
        const sched = model.schedule(&block.insts[start + offset]);
        latency[offset] = @max(@as(u32, sched.latency), 1);
    }
    const height = try arena.alloc(u32, count);
    var index = count;
    while (index > 0) {
        index -= 1;
        var value = latency[index];
        for (graph.succs[index].items) |succ| {
            value = @max(value, latency[index] + height[succ]);
        }
        height[index] = value;
    }

    const scheduled = try arena.alloc(bool, count);
    @memset(scheduled, false);
    const order = try arena.alloc(u32, count);
    var order_len: usize = 0;
    var placed: usize = 0;
    while (placed < count) {
        var best: ?usize = null;
        for (0..count) |local_index| {
            if (scheduled[local_index] or graph.indeg[local_index] != 0) {
                continue;
            }
            if (best == null or height[local_index] > height[best.?]) {
                best = local_index;
            }
        }
        const chosen = best orelse return error.InvalidBlock;
        order[order_len] = @intCast(chosen);
        order_len += 1;
        scheduled[chosen] = true;
        placed += 1;
        for (graph.succs[chosen].items) |succ| {
            graph.indeg[succ] -= 1;
        }
    }

    var changed = false;
    for (order, 0..) |local_index, position| {
        if (local_index != position) {
            changed = true;
            break;
        }
    }
    if (!changed) {
        return false;
    }
    const replacement = try arena.alloc(mir.Inst, count);
    for (order, 0..) |local_index, position| {
        replacement[position] = block.insts[start + local_index];
    }
    @memcpy(block.insts[start..end], replacement);
    return true;
}

fn scheduleBlock(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    block: *mir.Block,
    model: *const sched_model.Model,
    use_counts: []const u32,
    config: anytype,
) !bool {
    if (block.insts.len < 2) {
        return false;
    }
    const movable = try arena.alloc(bool, block.insts.len);
    for (block.insts, 0..) |inst, index| {
        const reads_flags = index > 0 and passesFlags(block.insts[index - 1], inst);
        movable[index] = !reads_flags and !isFusedBarrier(block, index, use_counts) and
            isMovable(func, alloc, inst);
    }

    var changed = false;
    var index: usize = 0;
    while (index < block.insts.len) {
        if (!movable[index]) {
            index += 1;
            continue;
        }
        const start = index;
        while (index < block.insts.len and movable[index]) : (index += 1) {}
        if (try scheduleRegion(arena, func, alloc, block, start, index, model, config)) {
            changed = true;
        }
    }
    return changed;
}

pub fn schedule(
    arena: std.mem.Allocator,
    func: *mir.Function,
    alloc: *const regalloc.Alloc,
    frame_info: *const frame.FrameInfo,
    model: ?*const sched_model.Model,
    config: anytype,
) !bool {
    _ = frame_info;
    const active_model = model orelse return false;
    if (func.blocks.len == 0) {
        return false;
    }
    const use_counts = try collectUseCounts(arena, func);
    var changed = false;
    for (func.blocks) |*block| {
        if (try scheduleBlock(arena, func, alloc, block, active_model, use_counts, config)) {
            changed = true;
        }
    }
    return changed;
}
