const std = @import("std");
const mir = @import("mod.zig");

const none: u32 = std.math.maxInt(u32);

// NOTE: the registers live at the ends of a block, in ascending order. Lists rather than bit sets, because most
// registers never leave their block.
pub const BlockFlow = struct {
    live_in: []const mir.VReg,
    live_out: []const mir.VReg,

    pub fn contains(sorted: []const mir.VReg, vreg: mir.VReg) bool {
        return std.sort.binarySearch(mir.VReg, sorted, vreg, order) != null;
    }

    fn order(vreg: mir.VReg, item: mir.VReg) std.math.Order {
        return std.math.order(vreg, item);
    }
};

// NOTE: the live registers while walking one block, which costs what is live rather than every register.
pub const LiveSet = struct {
    arena: std.mem.Allocator,
    items: std.ArrayList(mir.VReg) = .empty,
    at: []u32,

    pub fn init(arena: std.mem.Allocator, vcount: usize) !LiveSet {
        const at = try arena.alloc(u32, vcount);
        @memset(at, none);
        return .{ .arena = arena, .at = at };
    }

    pub fn reset(self: *LiveSet, live: []const mir.VReg) !void {
        for (self.items.items) |vreg| {
            self.at[vreg] = none;
        }
        self.items.clearRetainingCapacity();
        for (live) |vreg| {
            try self.add(vreg);
        }
    }

    pub fn has(self: *const LiveSet, vreg: mir.VReg) bool {
        return vreg < self.at.len and self.at[vreg] != none;
    }

    pub fn add(self: *LiveSet, vreg: mir.VReg) !void {
        if (vreg >= self.at.len or self.at[vreg] != none) return;
        self.at[vreg] = @intCast(self.items.items.len);
        try self.items.append(self.arena, vreg);
    }

    pub fn remove(self: *LiveSet, vreg: mir.VReg) void {
        if (!self.has(vreg)) return;
        const index = self.at[vreg];
        _ = self.items.swapRemove(index);
        if (index < self.items.items.len) self.at[self.items.items[index]] = index;
        self.at[vreg] = none;
    }

    pub fn use(self: *LiveSet, vreg: mir.VReg) !void {
        try self.add(vreg);
    }
};

pub const Options = struct {
    // NOTE: whether an access through `addr_alloca` keeps that register live.
    alloca_uses: bool = false,
};

pub fn visitUses(inst: mir.Inst, options: Options, sink: anytype) !void {
    for (inst.operands) |operand| {
        try sink.use(operand);
    }
    if (inst.addr_index) |index| {
        try sink.use(index);
    }
    if (options.alloca_uses) {
        if (inst.addr_alloca) |alloca_vreg| try sink.use(alloca_vreg);
    }
    switch (inst.extra) {
        .call => |target| switch (target) {
            .indirect => |callee| try sink.use(callee),
            .symbol => {},
        },
        .edge => |edge| for (edge.args) |arg| try sink.use(arg),
        .brif => |info| {
            for (info.then_edge.args) |arg| try sink.use(arg);
            for (info.else_edge.args) |arg| try sink.use(arg);
        },
        else => {},
    }
}

const Lists = []std.ArrayList(u32);

// NOTE: for each register, the blocks that read it before writing it, and the blocks that write it.
const Occurrences = struct {
    arena: std.mem.Allocator,
    exposed: Lists,
    defined: Lists,
    block: u32 = 0,

    pub fn use(self: *Occurrences, vreg: mir.VReg) !void {
        if (vreg >= self.exposed.len) return;
        if (self.defined[vreg].getLastOrNull() == self.block) return;
        if (self.exposed[vreg].getLastOrNull() == self.block) return;
        try self.exposed[vreg].append(self.arena, self.block);
    }

    fn def(self: *Occurrences, vreg: mir.VReg) !void {
        if (vreg >= self.defined.len or self.defined[vreg].getLastOrNull() == self.block) return;
        try self.defined[vreg].append(self.arena, self.block);
    }
};

fn predecessorLists(arena: std.mem.Allocator, func: *const mir.Function) !Lists {
    const lists = try arena.alloc(std.ArrayList(u32), func.blocks.len);
    @memset(lists, .empty);
    for (func.blocks, 0..) |block, index| {
        if (block.insts.len == 0) continue;
        const from: u32 = @intCast(index);
        switch (block.insts[block.insts.len - 1].extra) {
            .edge => |edge| if (edge.target < lists.len) try lists[edge.target].append(arena, from),
            .brif => |info| {
                if (info.then_edge.target < lists.len) try lists[info.then_edge.target].append(arena, from);
                if (info.else_edge.target < lists.len) try lists[info.else_edge.target].append(arena, from);
            },
            else => {},
        }
    }
    return lists;
}

// NOTE: walks back from each read of a register to its writes, so the cost is the total size of the live sets.
pub fn computeFlows(arena: std.mem.Allocator, func: *const mir.Function, options: Options) ![]BlockFlow {
    const vcount = func.vregs.len;
    var found = Occurrences{
        .arena = arena,
        .exposed = try arena.alloc(std.ArrayList(u32), vcount),
        .defined = try arena.alloc(std.ArrayList(u32), vcount),
    };
    @memset(found.exposed, .empty);
    @memset(found.defined, .empty);
    for (func.blocks, 0..) |block, index| {
        found.block = @intCast(index);
        for (block.params) |param| {
            try found.def(param);
        }
        if (index == func.entry) {
            for (func.params) |param| {
                try found.def(param);
            }
        }
        for (block.insts) |inst| {
            try visitUses(inst, options, &found);
            if (inst.dst) |dst| try found.def(dst);
        }
    }

    const predecessors = try predecessorLists(arena, func);
    const live_in = try arena.alloc(std.ArrayList(mir.VReg), func.blocks.len);
    const live_out = try arena.alloc(std.ArrayList(mir.VReg), func.blocks.len);
    @memset(live_in, .empty);
    @memset(live_out, .empty);
    // NOTE: each holds the last register that marked the block, which spares clearing them between registers.
    const writes = try arena.alloc(usize, func.blocks.len);
    const entered = try arena.alloc(usize, func.blocks.len);
    const left = try arena.alloc(usize, func.blocks.len);
    @memset(writes, vcount);
    @memset(entered, vcount);
    @memset(left, vcount);
    var work: std.ArrayList(u32) = .empty;

    for (found.exposed, found.defined, 0..) |exposed, defined, index| {
        const vreg: mir.VReg = @intCast(index);
        for (defined.items) |block| {
            writes[block] = index;
        }
        for (exposed.items) |block| {
            entered[block] = index;
            try work.append(arena, block);
        }
        while (work.pop()) |block| {
            try live_in[block].append(arena, vreg);
            for (predecessors[block].items) |from| {
                if (left[from] == index) continue;
                left[from] = index;
                try live_out[from].append(arena, vreg);
                if (writes[from] == index or entered[from] == index) continue;
                entered[from] = index;
                try work.append(arena, from);
            }
        }
    }

    const flows = try arena.alloc(BlockFlow, func.blocks.len);
    for (flows, live_in, live_out) |*flow, in, out| {
        flow.* = .{ .live_in = in.items, .live_out = out.items };
    }
    return flows;
}
