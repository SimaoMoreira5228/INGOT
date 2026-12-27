const std = @import("std");
const mir = @import("../mir/mod.zig");
const mir_flow = @import("../mir/flow.zig");
const mir_analysis = @import("../mir/analysis.zig");

const DefRef = struct {
    block: u32,
    index: u32,
};

const Successors = struct {
    targets: [2]u32 = undefined,
    len: usize = 0,
};

// NOTE: which of the registers that a copy could join must stay apart: those live at once, and those
// where the instruction that defines one cannot write over the other. Others are never asked about.
const Interference = struct {
    arena: std.mem.Allocator,
    candidate: []const bool,
    pairs: std.AutoHashMapUnmanaged(u64, void) = .empty,
    // NOTE: per root once registers merge, so an entry may name a register that has since been merged.
    neighbors: []std.ArrayList(mir.VReg),

    fn add(self: *Interference, a: mir.VReg, b: mir.VReg) !void {
        if (a == b or !self.candidate[a] or !self.candidate[b]) return;

        const key = @as(u64, @min(a, b)) << 32 | @max(a, b);
        const found = try self.pairs.getOrPut(self.arena, key);
        if (found.found_existing) return;

        try self.neighbors[a].append(self.arena, b);
        try self.neighbors[b].append(self.arena, a);
    }
};

const Coalescer = struct {
    arena: std.mem.Allocator,
    func: *const mir.Function,
    vcount: usize,
    parent: []mir.VReg,
    uses: []u32,
    defs: []?DefRef,
    is_alloca: []bool,
    interference: Interference,

    fn find(self: *Coalescer, vreg: mir.VReg) mir.VReg {
        var current = vreg;
        var steps: usize = 0;
        while (self.parent[current] != current and steps <= self.vcount) : (steps += 1) {
            current = self.parent[current];
        }
        const root = current;
        current = vreg;
        while (self.parent[current] != current) {
            const next = self.parent[current];
            self.parent[current] = root;
            current = next;
        }
        return root;
    }

    fn defInst(self: *const Coalescer, vreg: mir.VReg) ?*const mir.Inst {
        if (vreg >= self.defs.len) return null;
        const ref = self.defs[vreg] orelse return null;
        return &self.func.blocks[ref.block].insts[ref.index];
    }

    // NOTE: walking the shorter list keeps a long chain of copies from costing its square.
    fn canMerge(self: *Coalescer, root_a: mir.VReg, root_b: mir.VReg) bool {
        const neighbors = self.interference.neighbors;
        const a_is_shorter = neighbors[root_a].items.len <= neighbors[root_b].items.len;
        const walked = if (a_is_shorter) root_a else root_b;
        const other = if (a_is_shorter) root_b else root_a;

        for (neighbors[walked].items) |neighbor| {
            if (self.find(neighbor) == other) return false;
        }
        return true;
    }

    // NOTE: separates each definition from the registers it uses and may not share a location with.
    fn separateUnsafeAliases(self: *Coalescer) !void {
        for (0..self.vcount) |index| {
            const vreg: mir.VReg = @intCast(index);
            const inst = self.defInst(vreg) orelse continue;
            for (inst.operands) |operand| {
                try self.separateUnsafe(inst, vreg, operand);
            }
            if (inst.addr_index) |address_index| {
                try self.separateUnsafe(inst, vreg, address_index);
            }
            switch (inst.extra) {
                .call => |target| switch (target) {
                    .indirect => |callee| try self.separateUnsafe(inst, vreg, callee),
                    .symbol => {},
                },
                else => {},
            }
        }
    }

    fn separateUnsafe(self: *Coalescer, inst: *const mir.Inst, defined: mir.VReg, used: mir.VReg) !void {
        if (used >= self.vcount or instSafeAlias(inst, used)) return;
        try self.interference.add(defined, used);
    }

    fn merge(self: *Coalescer, a: mir.VReg, b: mir.VReg) !void {
        var root_a = self.find(a);
        var root_b = self.find(b);
        if (root_a == root_b) return;
        if (root_b < root_a) {
            const tmp = root_a;
            root_a = root_b;
            root_b = tmp;
        }
        self.parent[root_b] = root_a;

        const neighbors = self.interference.neighbors;
        if (neighbors[root_a].items.len < neighbors[root_b].items.len) {
            std.mem.swap(std.ArrayList(mir.VReg), &neighbors[root_a], &neighbors[root_b]);
        }
        try neighbors[root_a].appendSlice(self.arena, neighbors[root_b].items);
        neighbors[root_b].clearRetainingCapacity();
    }

    fn tryMerge(self: *Coalescer, a: mir.VReg, b: mir.VReg) !bool {
        if (a == b) return false;
        if (a >= self.vcount or b >= self.vcount) return false;
        if (self.uses[a] == 0 or self.uses[b] == 0) return false;
        if (self.is_alloca[a] or self.is_alloca[b]) return false;
        const ty_a = self.func.vregs[a].ty;
        const ty_b = self.func.vregs[b].ty;
        if (ty_a.isVoid() or ty_b.isVoid()) return false;
        if (!sameType(ty_a, ty_b)) return false;
        const root_a = self.find(a);
        const root_b = self.find(b);
        if (root_a == root_b) return false;
        if (!self.canMerge(root_a, root_b)) return false;
        try self.merge(root_a, root_b);
        return true;
    }
};

fn sameType(a: mir.MirType, b: mir.MirType) bool {
    return a.kind == b.kind and a.bits == b.bits and a.lanes == b.lanes and a.elem_kind == b.elem_kind;
}

fn isCopyOp(op: mir.Op) bool {
    return op == .mov or op == .freeze;
}

fn successorsOf(block: *const mir.Block) Successors {
    var result = Successors{};
    if (block.insts.len == 0) return result;
    const term = block.insts[block.insts.len - 1];
    switch (term.op) {
        .br => switch (term.extra) {
            .edge => |edge| {
                result.targets[0] = edge.target;
                result.len = 1;
            },
            else => {},
        },
        .brif => switch (term.extra) {
            .brif => |info| {
                result.targets[0] = info.then_edge.target;
                result.targets[1] = info.else_edge.target;
                result.len = 2;
            },
            else => {},
        },
        else => {},
    }
    return result;
}

fn buildInterference(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    flows: []const mir_flow.BlockFlow,
    interference: *Interference,
) !void {
    const vcount = func.vregs.len;
    var live = try mir_flow.LiveSet.init(arena, vcount);

    for (func.blocks, 0..) |block, block_index| {
        try live.reset(flows[block_index].live_out);

        var inst_index = block.insts.len;
        while (inst_index > 0) {
            inst_index -= 1;
            const inst = block.insts[inst_index];
            if (inst.dst) |dst| {
                if (dst < vcount) {
                    const copy_src: ?mir.VReg = if (isCopyOp(inst.op) and inst.operands.len == 1)
                        inst.operands[0]
                    else
                        null;
                    for (live.items.items) |v| {
                        if (v == dst) continue;
                        if (copy_src != null and copy_src.? == v and
                            sameType(func.vregs[dst].ty, func.vregs[v].ty))
                        {
                            continue;
                        }
                        try interference.add(dst, v);
                    }
                    live.remove(dst);
                }
            }
            try mir_flow.visitUses(inst, .{}, &live);
        }

        for (block.params) |param| {
            if (!live.has(param)) continue;
            for (live.items.items) |v| {
                if (v != param) try interference.add(param, v);
            }
        }

        if (block_index == func.entry) {
            for (func.params, 0..) |param_a, index_a| {
                if (!live.has(param_a)) continue;
                for (func.params[index_a + 1 ..]) |param_b| {
                    if (param_b == param_a or !live.has(param_b)) continue;
                    try interference.add(param_a, param_b);
                }
            }
        }
    }
}

fn instUsesVreg(inst: *const mir.Inst, vreg: mir.VReg) bool {
    for (inst.operands) |operand| {
        if (operand == vreg) return true;
    }
    if (inst.addr_index) |index| {
        if (index == vreg) return true;
    }
    switch (inst.extra) {
        .call => |target| switch (target) {
            .indirect => |callee| if (callee == vreg) return true,
            .symbol => {},
        },
        else => {},
    }
    return false;
}

fn instSafeAlias(inst: *const mir.Inst, vreg: mir.VReg) bool {
    if (!instUsesVreg(inst, vreg)) return true;
    if (inst.ty.isWide()) {
        return switch (inst.op) {
            .mov, .freeze => inst.operands.len == 1 and inst.operands[0] == vreg,
            else => false,
        };
    }
    switch (inst.op) {
        .mov, .freeze, .sext, .zext, .trunc, .bitcast => {
            return inst.operands.len == 1 and inst.operands[0] == vreg;
        },
        .fneg, .fabs => {
            return inst.operands.len == 1 and inst.operands[0] == vreg;
        },
        .add,
        .mul,
        .and_,
        .or_,
        .xor,
        => {
            if (inst.operands.len >= 1 and inst.operands[0] == vreg) return true;
            return inst.operands.len >= 2 and inst.operands[1] == vreg;
        },
        .sub,
        .shl,
        .lshr,
        .ashr,
        .popcount,
        .ctz,
        .clz,
        .byteswap,
        .rotl,
        => {
            return inst.operands.len >= 1 and inst.operands[0] == vreg;
        },
        .udiv,
        .sdiv,
        .urem,
        .srem,
        .udiv_safe,
        .sdiv_safe,
        .urem_safe,
        .srem_safe,
        => {
            return true;
        },
        .fadd, .fmul => {
            if (inst.operands.len >= 1 and inst.operands[0] == vreg) return true;
            return inst.operands.len >= 2 and inst.operands[1] == vreg;
        },
        .fsub, .fdiv => {
            return inst.operands.len >= 1 and inst.operands[0] == vreg;
        },
        .icmp, .fcmp => {
            return true;
        },
        .select => {
            return inst.operands.len == 3 and inst.operands[2] == vreg;
        },
        .ptradd => {
            return inst.operands.len >= 1 and inst.operands[0] == vreg;
        },
        .load => {
            return true;
        },
        .call => {
            return true;
        },
        else => return false,
    }
}

fn rewriteOperands(
    arena: std.mem.Allocator,
    operands: []const mir.VReg,
    representative: []const mir.VReg,
) ![]const mir.VReg {
    var changed = false;
    for (operands) |operand| {
        if (operand < representative.len and representative[operand] != operand) {
            changed = true;
            break;
        }
    }
    if (!changed) return operands;
    const out = try arena.alloc(mir.VReg, operands.len);
    for (operands, 0..) |operand, i| {
        out[i] = if (operand < representative.len) representative[operand] else operand;
    }
    return out;
}

fn rewriteEdge(
    arena: std.mem.Allocator,
    edge: mir.Edge,
    representative: []const mir.VReg,
) !mir.Edge {
    const args = try rewriteOperands(arena, edge.args, representative);
    if (args.ptr == edge.args.ptr) return edge;
    return .{
        .target = edge.target,
        .args = args,
    };
}

fn rewriteInst(
    arena: std.mem.Allocator,
    inst: *mir.Inst,
    representative: []const mir.VReg,
) !void {
    if (inst.dst) |dst| {
        if (dst < representative.len) {
            inst.dst = representative[dst];
        }
    }
    inst.operands = try rewriteOperands(arena, inst.operands, representative);
    if (inst.addr_index) |index| {
        if (index < representative.len) {
            inst.addr_index = representative[index];
        }
    }
    if (inst.addr_alloca) |alloca_vreg| {
        if (alloca_vreg < representative.len) {
            inst.addr_alloca = representative[alloca_vreg];
        }
    }
    switch (inst.extra) {
        .call => |target| switch (target) {
            .indirect => |callee| {
                if (callee < representative.len) {
                    inst.extra = .{ .call = .{ .indirect = representative[callee] } };
                }
            },
            .symbol => {},
        },
        .edge => |edge| {
            inst.extra = .{ .edge = try rewriteEdge(arena, edge, representative) };
        },
        .brif => |info| {
            const then_edge = try rewriteEdge(arena, info.then_edge, representative);
            const else_edge = try rewriteEdge(arena, info.else_edge, representative);
            inst.extra = .{ .brif = .{
                .then_edge = then_edge,
                .else_edge = else_edge,
            } };
        },
        else => {},
    }
}

fn rewriteFunction(arena: std.mem.Allocator, func: *mir.Function, representative: []const mir.VReg) !void {
    for (func.params, 0..) |param, i| {
        if (param < representative.len) {
            func.params[i] = representative[param];
        }
    }
    for (func.blocks) |*block| {
        for (block.params, 0..) |param, i| {
            if (param < representative.len) {
                block.params[i] = representative[param];
            }
        }
        for (block.insts) |*inst| {
            try rewriteInst(arena, inst, representative);
        }
    }
}

fn collectDefs(arena: std.mem.Allocator, func: *const mir.Function) ![]?DefRef {
    const defs = try arena.alloc(?DefRef, func.vregs.len);
    @memset(defs, null);
    for (func.blocks, 0..) |block, block_index| {
        for (block.insts, 0..) |inst, inst_index| {
            const dst = inst.dst orelse continue;
            if (dst >= defs.len) continue;
            defs[dst] = .{
                .block = @intCast(block_index),
                .index = @intCast(inst_index),
            };
        }
    }
    return defs;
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

fn collectAllocas(arena: std.mem.Allocator, func: *const mir.Function) ![]bool {
    const is_alloca = try arena.alloc(bool, func.vregs.len);
    @memset(is_alloca, false);
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .alloca) continue;
            const dst = inst.dst orelse continue;
            if (dst < is_alloca.len) {
                is_alloca[dst] = true;
            }
        }
    }
    return is_alloca;
}

fn tryCoalesceEdge(coalescer: *Coalescer, edge: mir.Edge) !void {
    if (edge.target >= coalescer.func.blocks.len) return;
    const target = &coalescer.func.blocks[edge.target];
    if (edge.args.len != target.params.len) return;
    for (edge.args, 0..) |arg, i| {
        _ = try coalescer.tryMerge(target.params[i], arg);
    }
}

fn tryCoalesceTerminator(coalescer: *Coalescer, block: *const mir.Block) !void {
    if (block.insts.len == 0) return;
    const term = block.insts[block.insts.len - 1];
    switch (term.op) {
        .br => switch (term.extra) {
            .edge => |edge| try tryCoalesceEdge(coalescer, edge),
            else => {},
        },
        .brif => switch (term.extra) {
            .brif => |info| {
                try tryCoalesceEdge(coalescer, info.then_edge);
                try tryCoalesceEdge(coalescer, info.else_edge);
            },
            else => {},
        },
        else => {},
    }
}

// NOTE: the registers some instruction or edge pairs with another of the same type, which `tryMerge` needs.
fn collectCandidates(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    uses: []const u32,
    is_alloca: []const bool,
) ![]bool {
    const candidate = try arena.alloc(bool, func.vregs.len);
    @memset(candidate, false);
    const Pair = struct {
        func: *const mir.Function,
        uses: []const u32,
        is_alloca: []const bool,
        candidate: []bool,
        dst: mir.VReg = 0,

        fn note(self: @This(), a: mir.VReg, b: mir.VReg) void {
            if (a == b or a >= self.candidate.len or b >= self.candidate.len) return;
            if (self.uses[a] == 0 or self.uses[b] == 0 or self.is_alloca[a] or self.is_alloca[b]) return;
            if (!sameType(self.func.vregs[a].ty, self.func.vregs[b].ty)) return;
            self.candidate[a] = true;
            self.candidate[b] = true;
        }

        fn edge(self: @This(), taken: mir.Edge) void {
            if (taken.target >= self.func.blocks.len) return;
            const params = self.func.blocks[taken.target].params;
            if (taken.args.len != params.len) return;
            for (params, taken.args) |param, arg| {
                self.note(param, arg);
            }
        }

        pub fn use(self: *@This(), vreg: mir.VReg) !void {
            self.note(self.dst, vreg);
        }
    };
    var pair = Pair{ .func = func, .uses = uses, .is_alloca = is_alloca, .candidate = candidate };
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            switch (inst.extra) {
                .edge => |taken| pair.edge(taken),
                .brif => |info| {
                    pair.edge(info.then_edge);
                    pair.edge(info.else_edge);
                },
                else => {},
            }
            pair.dst = inst.dst orelse continue;
            try mir_flow.visitUses(inst, .{}, &pair);
        }
    }
    return candidate;
}

pub fn coalesce(arena: std.mem.Allocator, func: *mir.Function) ![]mir.VReg {
    const vcount = func.vregs.len;
    const representative = try arena.alloc(mir.VReg, vcount);
    for (representative, 0..) |*entry, i| {
        entry.* = @intCast(i);
    }
    if (vcount == 0) return representative;

    const flows = try mir_flow.computeFlows(arena, func, .{});

    const parent = try arena.alloc(mir.VReg, vcount);
    for (parent, 0..) |*entry, i| {
        entry.* = @intCast(i);
    }
    const neighbors = try arena.alloc(std.ArrayList(mir.VReg), vcount);
    @memset(neighbors, .empty);

    const uses = try collectUseCounts(arena, func);
    const defs = try collectDefs(arena, func);
    const is_alloca = try collectAllocas(arena, func);
    const candidate = try collectCandidates(arena, func, uses, is_alloca);
    var interference = Interference{ .arena = arena, .candidate = candidate, .neighbors = neighbors };
    try buildInterference(arena, func, flows, &interference);

    var coalescer = Coalescer{
        .arena = arena,
        .func = func,
        .vcount = vcount,
        .parent = parent,
        .uses = uses,
        .defs = defs,
        .is_alloca = is_alloca,
        .interference = interference,
    };
    try coalescer.separateUnsafeAliases();

    for (func.blocks, 0..) |block, block_index| {
        if (block.insts.len == 0) continue;
        const term = block.insts[block.insts.len - 1];
        const pred_index: u32 = @intCast(block_index);
        switch (term.op) {
            .br => switch (term.extra) {
                .edge => |edge| if (edge.target < pred_index) {
                    try tryCoalesceEdge(&coalescer, edge);
                },
                else => {},
            },
            .brif => switch (term.extra) {
                .brif => |info| {
                    if (info.then_edge.target < pred_index) {
                        try tryCoalesceEdge(&coalescer, info.then_edge);
                    }
                    if (info.else_edge.target < pred_index) {
                        try tryCoalesceEdge(&coalescer, info.else_edge);
                    }
                },
                else => {},
            },
            else => {},
        }
    }

    for (func.blocks) |block| {
        try tryCoalesceTerminator(&coalescer, &block);
    }

    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (!isCopyOp(inst.op) or inst.operands.len != 1) continue;
            const dst = inst.dst orelse continue;
            _ = try coalescer.tryMerge(dst, inst.operands[0]);
        }
    }

    for (func.blocks) |block| {
        for (block.insts) |inst| {
            const dst = inst.dst orelse continue;
            for (inst.operands) |operand| {
                _ = try coalescer.tryMerge(dst, operand);
            }
            if (inst.addr_index) |index| {
                _ = try coalescer.tryMerge(dst, index);
            }
            switch (inst.extra) {
                .call => |target| switch (target) {
                    .indirect => |callee| {
                        _ = try coalescer.tryMerge(dst, callee);
                    },
                    .symbol => {},
                },
                else => {},
            }
        }
    }

    for (0..vcount) |v| {
        representative[v] = coalescer.find(@intCast(v));
    }

    var changed = false;
    for (representative, 0..) |rep, v| {
        if (rep != v) {
            changed = true;
            break;
        }
    }
    if (!changed) return representative;

    try rewriteFunction(arena, func, representative);
    return representative;
}
