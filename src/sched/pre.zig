const std = @import("std");
const mir = @import("../mir/mod.zig");
const sched_model = @import("model.zig");
const sched_flow = @import("../mir/flow.zig");

const no_unit: u32 = std.math.maxInt(u32);

const UseEntry = struct {
    vreg: mir.VReg,
    count: u32,
};

const CountSink = struct {
    counts: []u32,

    pub fn use(self: *CountSink, vreg: mir.VReg) !void {
        if (vreg < self.counts.len) {
            self.counts[vreg] += 1;
        }
    }
};

const UseListSink = struct {
    list: *std.ArrayList(UseEntry),
    arena: std.mem.Allocator,
    vcount: usize,

    pub fn use(self: *UseListSink, vreg: mir.VReg) !void {
        if (vreg >= self.vcount) {
            return;
        }
        for (self.list.items) |*entry| {
            if (entry.vreg == vreg) {
                entry.count += 1;
                return;
            }
        }
        try self.list.append(self.arena, .{ .vreg = vreg, .count = 1 });
    }
};

const Unit = struct {
    start: u32,
    count: u8,
    effectful: bool,
    terminator: bool,
    forced_last: bool,
    latency: u32,
    uses: []const UseEntry,
    dst: ?mir.VReg,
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
        // NOTE: an `x87` value takes no register.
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

fn isEffectful(op: mir.Op) bool {
    return switch (op) {
        .load,
        .store,
        .gc_load_ref,
        .gc_store_ref,
        .atomic_load,
        .atomic_store,
        .atomic_rmw,
        .atomic_cmpxchg,
        .fence,
        .call,
        .call_result,
        .check_bounds,
        .alloca,
        .alloca_dynamic,
        .stack_save,
        .stack_restore,
        .prefetch,
        .asm_,
        .asm_result,
        .udiv,
        .sdiv,
        .urem,
        .srem,
        .br,
        .brif,
        .ret,
        .unreachable_,
        => true,
        else => false,
    };
}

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

fn containsVreg(values: []const mir.VReg, vreg: mir.VReg) bool {
    for (values) |value| {
        if (value == vreg) {
            return true;
        }
    }
    return false;
}

fn isFusedCallProducer(producer: mir.Inst, next: mir.Inst, use_counts: []const u32) bool {
    if (producer.op.isTerminator()) {
        return false;
    }
    if (next.op != .call) {
        return false;
    }
    const dst = producer.dst orelse return false;
    if (dst >= use_counts.len or use_counts[dst] != 1) {
        return false;
    }
    return containsVreg(next.operands, dst);
}

fn buildUnits(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    block: *const mir.Block,
    model: *const sched_model.Model,
    use_counts: []const u32,
    forced_icmp: ?usize,
) ![]Unit {
    var list: std.ArrayList(Unit) = .empty;
    var index: usize = 0;
    while (index < block.insts.len) {
        const inst = block.insts[index];
        var count: u8 = 1;
        var effectful = isEffectful(inst.op);
        var dst = inst.dst;
        if (index + 1 < block.insts.len and isFusedCallProducer(inst, block.insts[index + 1], use_counts)) {
            count = 2;
            effectful = true;
            dst = block.insts[index + 1].dst;
        }
        // NOTE: a `call_result` reads the registers its call returned in, so nothing may come between them.
        // NOTE: the same holds for an `asm_result` and its `asm_`.
        const results: ?mir.Op = switch (block.insts[index + count - 1].op) {
            .call => .call_result,
            .asm_ => .asm_result,
            else => null,
        };
        if (results) |result| {
            while (index + count < block.insts.len and block.insts[index + count].op == result) {
                effectful = true;
                count += 1;
            }
        }

        var uses_list: std.ArrayList(UseEntry) = .empty;
        var latency: u32 = 0;
        var offset: usize = 0;
        while (offset < count) : (offset += 1) {
            const part = block.insts[index + offset];
            var sink = UseListSink{
                .list = &uses_list,
                .arena = arena,
                .vcount = func.vregs.len,
            };
            try sched_flow.visitUses(part, .{ .alloca_uses = true }, &sink);
            const sched = model.schedule(&part);
            latency += @max(@as(u32, sched.latency), 1);
        }
        const terminator = inst.op.isTerminator();
        try list.append(arena, .{
            .start = @intCast(index),
            .count = count,
            .effectful = effectful or terminator,
            .terminator = terminator,
            .forced_last = forced_icmp != null and forced_icmp.? == index,
            .latency = latency,
            .uses = try arena.dupe(UseEntry, uses_list.items),
            .dst = dst,
        });
        index += count;
    }
    return try arena.dupe(Unit, list.items);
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

fn buildGraph(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    block: *const mir.Block,
    units: []const Unit,
) !Graph {
    const succs = try arena.alloc(std.ArrayList(u32), units.len);
    for (succs) |*list| {
        list.* = .empty;
    }
    const indeg = try arena.alloc(u32, units.len);
    @memset(indeg, 0);
    var graph = Graph{ .succs = succs, .indeg = indeg };

    const def_unit = try arena.alloc(u32, func.vregs.len);
    @memset(def_unit, no_unit);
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

    for (units, 0..) |unit, unit_index| {
        for (unit.uses) |entry| {
            if (entry.vreg >= def_unit.len) {
                continue;
            }
            const def = def_unit[entry.vreg];
            if (def != no_unit and def != @as(u32, @intCast(unit_index))) {
                try addEdge(&graph, arena, def, @intCast(unit_index));
            }
        }
    }

    var previous_effect: ?u32 = null;
    for (units, 0..) |unit, unit_index| {
        if (!unit.effectful) {
            continue;
        }
        if (previous_effect) |previous| {
            try addEdge(&graph, arena, previous, @intCast(unit_index));
        }
        previous_effect = @intCast(unit_index);
    }
    return graph;
}

// NOTE: one entry per register, shared by the blocks, each of which clears what it touched.
const Scratch = struct {
    live_flag: []bool,
    rem_uses: []u32,

    fn init(arena: std.mem.Allocator, vcount: usize) !Scratch {
        const scratch = Scratch{ .live_flag = try arena.alloc(bool, vcount), .rem_uses = try arena.alloc(u32, vcount) };
        @memset(scratch.live_flag, false);
        @memset(scratch.rem_uses, 0);
        return scratch;
    }

    pub fn use(self: *const Scratch, vreg: mir.VReg) error{}!void {
        self.touch(vreg);
    }

    fn touch(self: *const Scratch, vreg: mir.VReg) void {
        if (vreg >= self.live_flag.len) return;
        self.live_flag[vreg] = false;
        self.rem_uses[vreg] = 0;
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

    const graph = try buildGraph(arena, func, block, units);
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

    const caps = [3]?u32{
        effectiveCap(config.gpr_cap, config.pressure_slack),
        effectiveCap(config.fpr_cap, config.pressure_slack),
        effectiveCap(config.vector_cap, config.pressure_slack),
    };
    var state = try initPressure(func, block, block_index, flow, ignored, scratch);
    // NOTE: the schedule keeps the block's instructions, so clearing through them finds what was touched.
    defer scratch.clear(block, flow.live_in);
    const scheduled = try arena.alloc(bool, units.len);
    @memset(scheduled, false);
    const order = try arena.alloc(u32, units.len);
    var order_len: usize = 0;
    var output: std.ArrayList(mir.Inst) = .empty;
    var remaining_regular: usize = 0;
    for (units[0..terminator_unit]) |unit| {
        if (!unit.forced_last) {
            remaining_regular += 1;
        }
    }

    var scheduled_count: usize = 0;
    while (scheduled_count < terminator_unit) {
        var best: ?usize = null;
        var best_candidate = Candidate{
            .within = false,
            .overflow = 0,
            .delta = 0,
            .height = 0,
        };
        for (0..terminator_unit) |unit_index| {
            if (scheduled[unit_index] or graph.indeg[unit_index] != 0) {
                continue;
            }
            const unit = units[unit_index];
            if (unit.forced_last and remaining_regular > 0) {
                continue;
            }
            const delta = unitDelta(&state, unit);
            var after = [3]i32{
                state.counts[0] + delta[0],
                state.counts[1] + delta[1],
                state.counts[2] + delta[2],
            };
            var within = true;
            var overflow: i32 = 0;
            for (0..3) |cls| {
                if (after[cls] < 0) {
                    after[cls] = 0;
                }
                if (caps[cls]) |limit| {
                    const over = after[cls] - @as(i32, @intCast(limit));
                    if (over > 0) {
                        overflow += over;
                        within = false;
                    }
                }
            }
            const candidate = Candidate{
                .within = within,
                .overflow = overflow,
                .delta = delta[0] + delta[1] + delta[2],
                .height = height[unit_index],
            };
            if (best == null or candidateBetter(candidate, best_candidate, unit_index, best.?)) {
                best = unit_index;
                best_candidate = candidate;
            }
        }
        const chosen = best orelse return error.InvalidBlock;
        const unit = units[chosen];
        var offset: usize = 0;
        while (offset < unit.count) : (offset += 1) {
            try output.append(arena, block.insts[unit.start + offset]);
        }
        try applyUnit(&state, block, unit);
        scheduled[chosen] = true;
        scheduled_count += 1;
        if (!unit.forced_last) {
            remaining_regular -= 1;
        }
        order[order_len] = @intCast(chosen);
        order_len += 1;
        for (graph.succs[chosen].items) |succ| {
            graph.indeg[succ] -= 1;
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
