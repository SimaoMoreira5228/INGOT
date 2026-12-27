const std = @import("std");
const mir = @import("../mir/mod.zig");
const sched_model = @import("model.zig");
const sched_ready = @import("ready.zig");
const sched_units = @import("units.zig");
const sched_flow = @import("../mir/flow.zig");

const no_unit: u32 = std.math.maxInt(u32);

const Unit = sched_units.Unit;
const buildUnits = sched_units.buildUnits;

const CountSink = struct {
    counts: []u32,

    pub fn use(self: *CountSink, vreg: mir.VReg) !void {
        if (vreg < self.counts.len) {
            self.counts[vreg] += 1;
        }
    }
};

const Graph = struct {
    succs: []std.ArrayList(u32),
    indeg: []u32,
};

const PressureState = struct {
    live_flag: []bool,
    rem_uses: []u32,
    counts: [3]i32,
    vregs: []const mir.VRegInfo,
    live_out: []const mir.VReg,
    ignored: []const bool,

    fn classIndex(ty: mir.MirType) ?usize {
        if (ty.isVoid() or ty.isX87()) {
            return null;
        }
        if (ty.isVector()) {
            return 2;
        }
        if (ty.isFloat()) {
            return 1;
        }
        return 0;
    }

    fn addLive(self: *PressureState, vreg: mir.VReg) void {
        if (vreg >= self.live_flag.len or self.live_flag[vreg]) {
            return;
        }
        const cls = classIndex(self.vregs[vreg].ty) orelse return;
        self.live_flag[vreg] = true;
        self.counts[cls] += 1;
    }

    fn release(self: *PressureState, vreg: mir.VReg) void {
        if (vreg >= self.live_flag.len or !self.live_flag[vreg]) {
            return;
        }
        const cls = classIndex(self.vregs[vreg].ty) orelse return;
        self.live_flag[vreg] = false;
        self.counts[cls] -= 1;
    }

    fn consumeUse(self: *PressureState, vreg: mir.VReg) void {
        if (vreg >= self.rem_uses.len) {
            return;
        }
        if (self.rem_uses[vreg] > 0) {
            self.rem_uses[vreg] -= 1;
        }
        if (self.rem_uses[vreg] == 0 and self.live_flag[vreg] and !sched_flow.BlockFlow.contains(self.live_out, vreg)) {
            self.release(vreg);
        }
    }
};

const ApplySink = struct {
    state: *PressureState,

    pub fn use(self: *ApplySink, vreg: mir.VReg) !void {
        self.state.consumeUse(vreg);
    }
};

fn collectUseCounts(arena: std.mem.Allocator, func: *const mir.Function) ![]u32 {
    const counts = try arena.alloc(u32, func.vregs.len);
    @memset(counts, 0);
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            var sink = CountSink{ .counts = counts };
            try sched_flow.visitUses(inst, .{ .alloca_uses = true }, &sink);
        }
    }
    return counts;
}

fn fusedIcmpIndex(block: *const mir.Block, use_counts: []const u32, vregs: []const mir.VRegInfo) ?usize {
    var index: usize = 0;
    while (index + 1 < block.insts.len) : (index += 1) {
        const inst = block.insts[index];
        if (inst.op != .icmp) {
            continue;
        }
        const dst = inst.dst orelse continue;
        if (dst >= use_counts.len or dst >= vregs.len) {
            continue;
        }
        if (vregs[dst].param != .none or use_counts[dst] != 1) {
            continue;
        }
        const next = block.insts[index + 1];
        if (next.op != .brif or next.operands.len == 0 or next.operands[0] != dst) {
            continue;
        }
        return index;
    }
    return null;
}

fn collectIgnored(arena: std.mem.Allocator, func: *const mir.Function, use_counts: []const u32) ![]bool {
    const ignored = try arena.alloc(bool, func.vregs.len);
    @memset(ignored, false);
    for (func.blocks) |block| {
        const fused = fusedIcmpIndex(&block, use_counts, func.vregs) orelse continue;
        const dst = block.insts[fused].dst orelse continue;
        if (dst < ignored.len) {
            ignored[dst] = true;
        }
    }
    return ignored;
}

fn addEdge(graph: *Graph, arena: std.mem.Allocator, linked: []u32, from: u32, to: u32) !void {
    if (from == to or linked[from] == to) {
        return;
    }
    linked[from] = to;
    try graph.succs[from].append(arena, to);
    graph.indeg[to] += 1;
}

fn buildGraph(
    arena: std.mem.Allocator,
    block: *const mir.Block,
    units: []const Unit,
    def_unit: []u32,
) !Graph {
    const succs = try arena.alloc(std.ArrayList(u32), units.len);
    for (succs) |*list| {
        list.* = .empty;
    }
    const indeg = try arena.alloc(u32, units.len);
    @memset(indeg, 0);
    var graph = Graph{ .succs = succs, .indeg = indeg };

    for (units, 0..) |unit, unit_index| {
        var offset: usize = 0;
        while (offset < unit.count) : (offset += 1) {
            const inst = block.insts[unit.start + offset];
            if (inst.dst) |dst| {
                if (dst < def_unit.len) {
                    def_unit[dst] = @intCast(unit_index);
                }
            }
        }
    }

    const linked = try arena.alloc(u32, units.len);
    @memset(linked, no_unit);
    var previous_effect: ?u32 = null;
    for (units, 0..) |unit, unit_index| {
        const to: u32 = @intCast(unit_index);
        for (unit.uses) |entry| {
            if (entry.vreg >= def_unit.len) {
                continue;
            }
            const def = def_unit[entry.vreg];
            if (def != no_unit) {
                try addEdge(&graph, arena, linked, def, to);
            }
        }
        if (!unit.effectful) {
            continue;
        }
        if (previous_effect) |previous| {
            try addEdge(&graph, arena, linked, previous, to);
        }
        previous_effect = to;
    }
    return graph;
}

const User = struct {
    unit: u32,
    next: u32,
};

// NOTE: shared by the blocks, each of which must clear what it touched.
const Scratch = struct {
    live_flag: []bool,
    rem_uses: []u32,
    def_unit: []u32,
    first_user: []u32,
    user_count: []u32,

    fn init(arena: std.mem.Allocator, vcount: usize) !Scratch {
        const scratch = Scratch{
            .live_flag = try arena.alloc(bool, vcount),
            .rem_uses = try arena.alloc(u32, vcount),
            .def_unit = try arena.alloc(u32, vcount),
            .first_user = try arena.alloc(u32, vcount),
            .user_count = try arena.alloc(u32, vcount),
        };
        @memset(scratch.live_flag, false);
        @memset(scratch.rem_uses, 0);
        @memset(scratch.def_unit, no_unit);
        @memset(scratch.first_user, no_unit);
        @memset(scratch.user_count, 0);
        return scratch;
    }

    pub fn use(self: *const Scratch, vreg: mir.VReg) error{}!void {
        self.touch(vreg);
    }

    fn touch(self: *const Scratch, vreg: mir.VReg) void {
        if (vreg >= self.live_flag.len) return;
        self.live_flag[vreg] = false;
        self.rem_uses[vreg] = 0;
        self.def_unit[vreg] = no_unit;
        self.first_user[vreg] = no_unit;
        self.user_count[vreg] = 0;
    }

    fn clear(self: *const Scratch, block: *const mir.Block, live_in: []const mir.VReg) void {
        for (block.insts) |inst| {
            sched_flow.visitUses(inst, .{ .alloca_uses = true }, self) catch |err| switch (err) {};
            if (inst.dst) |dst| self.touch(dst);
        }
        for (block.params) |param| {
            self.touch(param);
        }
        for (live_in) |vreg| {
            self.touch(vreg);
        }
    }

    fn collectUsers(self: *const Scratch, arena: std.mem.Allocator, units: []const Unit) ![]User {
        var users: std.ArrayList(User) = .empty;
        for (units, 0..) |unit, unit_index| {
            for (unit.uses) |entry| {
                try users.append(arena, .{ .unit = @intCast(unit_index), .next = self.first_user[entry.vreg] });
                self.first_user[entry.vreg] = @intCast(users.items.len - 1);
                self.user_count[entry.vreg] += 1;
            }
        }
        return users.items;
    }
};

fn initPressure(
    func: *const mir.Function,
    block: *const mir.Block,
    block_index: usize,
    flow: *const sched_flow.BlockFlow,
    ignored: []const bool,
    scratch: Scratch,
) !PressureState {
    const live_flag = scratch.live_flag;
    const rem_uses = scratch.rem_uses;
    for (block.insts) |inst| {
        var sink = CountSink{ .counts = rem_uses };
        try sched_flow.visitUses(inst, .{ .alloca_uses = true }, &sink);
    }

    var state = PressureState{
        .live_flag = live_flag,
        .rem_uses = rem_uses,
        .counts = .{ 0, 0, 0 },
        .vregs = func.vregs,
        .live_out = flow.live_out,
        .ignored = ignored,
    };
    for (flow.live_in) |vreg| {
        addIfTracked(&state, func, ignored, vreg);
    }
    const entry_params: []const mir.VReg = if (block_index == func.entry) func.params else &.{};
    for ([_][]const mir.VReg{ block.params, entry_params }) |params| {
        for (params) |vreg| {
            const used = vreg < rem_uses.len and rem_uses[vreg] > 0;
            if (used or sched_flow.BlockFlow.contains(flow.live_out, vreg)) addIfTracked(&state, func, ignored, vreg);
        }
    }
    return state;
}

fn addIfTracked(state: *PressureState, func: *const mir.Function, ignored: []const bool, vreg: mir.VReg) void {
    if (vreg >= ignored.len or ignored[vreg] or func.vregs[vreg].ty.isVoid()) return;
    state.addLive(vreg);
}

fn unitDelta(state: *const PressureState, unit: Unit) [3]i32 {
    var delta = [3]i32{ 0, 0, 0 };
    for (unit.uses) |entry| {
        const vreg = entry.vreg;
        if (vreg >= state.live_flag.len or state.ignored[vreg]) {
            continue;
        }
        if (!state.live_flag[vreg] or sched_flow.BlockFlow.contains(state.live_out, vreg)) {
            continue;
        }
        if (state.rem_uses[vreg] != entry.count) {
            continue;
        }
        const cls = PressureState.classIndex(state.vregs[vreg].ty) orelse continue;
        delta[cls] -= 1;
    }
    if (unit.dst) |dst| {
        if (dst < state.live_flag.len and !state.ignored[dst] and !state.live_flag[dst]) {
            if (state.rem_uses[dst] > 0 or sched_flow.BlockFlow.contains(state.live_out, dst)) {
                const cls = PressureState.classIndex(state.vregs[dst].ty) orelse return delta;
                delta[cls] += 1;
            }
        }
    }
    return delta;
}

fn applyUnit(
    state: *PressureState,
    block: *const mir.Block,
    unit: Unit,
) !void {
    var offset: usize = 0;
    while (offset < unit.count) : (offset += 1) {
        const inst = block.insts[unit.start + offset];
        var sink = ApplySink{ .state = state };
        try sched_flow.visitUses(inst, .{ .alloca_uses = true }, &sink);
        if (inst.dst) |dst| {
            if (dst < state.live_flag.len and !state.ignored[dst] and !state.live_flag[dst]) {
                if (state.rem_uses[dst] > 0 or sched_flow.BlockFlow.contains(state.live_out, dst)) {
                    state.addLive(dst);
                }
            }
        }
    }
}

fn effectiveCap(cap: ?u16, slack: u16) ?u32 {
    const value = cap orelse return null;
    return @as(u32, value) + @as(u32, slack);
}

const Candidate = struct {
    within: bool,
    overflow: i32,
    delta: i32,
    height: u32,
};

fn candidateBetter(a: Candidate, b: Candidate, a_index: usize, b_index: usize) bool {
    if (a.within != b.within) {
        return a.within;
    }
    if (a.within) {
        if (a.height != b.height) {
            return a.height > b.height;
        }
        if (a.delta != b.delta) {
            return a.delta < b.delta;
        }
        return a_index < b_index;
    }
    if (a.overflow != b.overflow) {
        return a.overflow < b.overflow;
    }
    if (a.delta != b.delta) {
        return a.delta < b.delta;
    }
    if (a.height != b.height) {
        return a.height > b.height;
    }
    return a_index < b_index;
}

const Picker = struct {
    units: []const Unit,
    terminator: usize,
    height: []const u32,
    caps: [3]?u32,
    state: *PressureState,
    scratch: Scratch,
    users: []const User,
    scheduled: []bool,
    ready: sched_ready.Ready,

    fn queue(self: *Picker, unit: u32) !void {
        if (unit == self.terminator or self.units[unit].forced_last) return;
        try self.ready.push(unit, unitDelta(self.state, self.units[unit]), self.height[unit]);
    }

    fn candidate(self: *const Picker, delta: sched_ready.Delta, unit: u32) Candidate {
        var within = true;
        var overflow: i32 = 0;
        for (0..3) |cls| {
            const limit = self.caps[cls] orelse continue;
            const over = @max(self.state.counts[cls] + delta[cls], 0) - @as(i32, @intCast(limit));
            if (over > 0) {
                overflow += over;
                within = false;
            }
        }
        return .{
            .within = within,
            .overflow = overflow,
            .delta = delta[0] + delta[1] + delta[2],
            .height = self.height[unit],
        };
    }

    fn pick(self: *Picker) ?u32 {
        var best: ?u32 = null;
        var best_candidate: Candidate = undefined;
        for (self.ready.buckets.items) |*bucket| {
            const unit = self.ready.top(bucket) orelse continue;
            const offered = self.candidate(bucket.delta, unit);
            if (best == null or candidateBetter(offered, best_candidate, unit, best.?)) {
                best = unit;
                best_candidate = offered;
            }
        }
        return best;
    }

    // NOTE: a delta changes only when one unit is left to use a value, which that unit then kills.
    fn retire(self: *Picker, chosen: u32) !void {
        self.scheduled[chosen] = true;
        self.ready.queued[chosen] = null;
        for (self.units[chosen].uses) |entry| {
            self.scratch.user_count[entry.vreg] -= 1;
            if (self.scratch.user_count[entry.vreg] != 1) continue;

            var node = self.scratch.first_user[entry.vreg];
            while (node != no_unit and self.scheduled[self.users[node].unit]) {
                node = self.users[node].next;
            }
            if (node == no_unit) continue;

            const last = self.users[node].unit;
            const queued = self.ready.queued[last] orelse continue;
            const delta = unitDelta(self.state, self.units[last]);
            if (std.mem.eql(i32, &queued, &delta)) continue;
            try self.ready.push(last, delta, self.height[last]);
        }
    }
};

fn scheduleBlock(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    block: *mir.Block,
    block_index: usize,
    flow: *const sched_flow.BlockFlow,
    ignored: []const bool,
    model: *const sched_model.Model,
    config: anytype,
    use_counts: []const u32,
    scratch: Scratch,
) !bool {
    if (block.insts.len <= 2) {
        return false;
    }
    const forced_icmp = fusedIcmpIndex(block, use_counts, func.vregs);
    const units = try buildUnits(arena, func, block, model, use_counts, forced_icmp);
    if (units.len == 0 or !units[units.len - 1].terminator) {
        return false;
    }
    const terminator_unit: usize = units.len - 1;
    if (terminator_unit == 0) {
        return false;
    }

    defer scratch.clear(block, flow.live_in);
    const graph = try buildGraph(arena, block, units, scratch.def_unit);
    const height = try arena.alloc(u32, units.len);
    var height_index = units.len;
    while (height_index > 0) {
        height_index -= 1;
        var value = units[height_index].latency;
        for (graph.succs[height_index].items) |succ| {
            value = @max(value, units[height_index].latency + height[succ]);
        }
        height[height_index] = value;
    }

    var state = try initPressure(func, block, block_index, flow, ignored, scratch);
    const scheduled = try arena.alloc(bool, units.len);
    @memset(scheduled, false);
    var picker = Picker{
        .units = units,
        .terminator = terminator_unit,
        .height = height,
        .caps = .{
            effectiveCap(config.gpr_cap, config.pressure_slack),
            effectiveCap(config.fpr_cap, config.pressure_slack),
            effectiveCap(config.vector_cap, config.pressure_slack),
        },
        .state = &state,
        .scratch = scratch,
        .users = try scratch.collectUsers(arena, units),
        .scheduled = scheduled,
        .ready = try sched_ready.Ready.init(arena, units.len),
    };
    const order = try arena.alloc(u32, units.len);
    var order_len: usize = 0;
    var output: std.ArrayList(mir.Inst) = .empty;
    var remaining_regular: usize = 0;
    var forced: ?u32 = null;
    for (units[0..terminator_unit], 0..) |unit, unit_index| {
        if (unit.forced_last) {
            forced = @intCast(unit_index);
            continue;
        }
        remaining_regular += 1;
        if (graph.indeg[unit_index] == 0) try picker.queue(@intCast(unit_index));
    }

    var scheduled_count: usize = 0;
    while (scheduled_count < terminator_unit) {
        const waiting: ?u32 = if (remaining_regular > 0) picker.pick() else forced;
        const chosen = waiting orelse return error.InvalidBlock;
        if (graph.indeg[chosen] != 0) return error.InvalidBlock;
        const unit = units[chosen];
        var offset: usize = 0;
        while (offset < unit.count) : (offset += 1) {
            try output.append(arena, block.insts[unit.start + offset]);
        }
        try applyUnit(&state, block, unit);
        try picker.retire(chosen);
        scheduled_count += 1;
        if (!unit.forced_last) {
            remaining_regular -= 1;
        }
        order[order_len] = chosen;
        order_len += 1;
        for (graph.succs[chosen].items) |succ| {
            graph.indeg[succ] -= 1;
            if (graph.indeg[succ] == 0) try picker.queue(succ);
        }
    }

    const terminator = units[terminator_unit];
    var offset: usize = 0;
    while (offset < terminator.count) : (offset += 1) {
        try output.append(arena, block.insts[terminator.start + offset]);
    }
    order[order_len] = @intCast(terminator_unit);
    order_len += 1;

    var changed = false;
    for (order, 0..) |unit_index, position| {
        if (unit_index != position) {
            changed = true;
            break;
        }
    }
    if (!changed) {
        return false;
    }
    if (output.items.len != block.insts.len) {
        return error.InvalidBlock;
    }
    const replacement = try arena.dupe(mir.Inst, output.items);
    block.insts = replacement;
    return true;
}

pub fn schedule(
    arena: std.mem.Allocator,
    func: *mir.Function,
    model: ?*const sched_model.Model,
    config: anytype,
) !bool {
    const active_model = model orelse return false;
    if (func.blocks.len == 0) {
        return false;
    }
    const use_counts = try collectUseCounts(arena, func);
    const ignored = try collectIgnored(arena, func, use_counts);
    const flows = try sched_flow.computeFlows(arena, func, .{ .alloca_uses = true });
    const scratch = try Scratch.init(arena, func.vregs.len);
    var changed = false;
    for (func.blocks, 0..) |*block, block_index| {
        if (try scheduleBlock(
            arena,
            func,
            block,
            block_index,
            &flows[block_index],
            ignored,
            active_model,
            config,
            use_counts,
            scratch,
        )) {
            changed = true;
        }
    }
    return changed;
}
