const std = @import("std");
const mir = @import("../mir/mod.zig");
const mir_analysis = @import("../mir/analysis.zig");

const Flow = struct {
    use_set: []bool,
    def_set: []bool,
    live_in: []bool,
    live_out: []bool,
};

const DefRef = struct {
    block: u32,
    index: u32,
};

const Successors = struct {
    targets: [2]u32 = undefined,
    len: usize = 0,
};

const Interference = struct {
    words: usize,
    bits: []u64,

    fn init(arena: std.mem.Allocator, count: usize) !Interference {
        const words = (count + 63) / 64;
        const bits = try arena.alloc(u64, count * words);
        @memset(bits, 0);
        return .{
            .words = words,
            .bits = bits,
        };
    }

    fn add(self: *Interference, a: usize, b: usize) void {
        if (a == b) return;
        self.bits[a * self.words + b / 64] |= @as(u64, 1) << @intCast(b % 64);
        self.bits[b * self.words + a / 64] |= @as(u64, 1) << @intCast(a % 64);
    }

    fn has(self: *const Interference, a: usize, b: usize) bool {
        if (a == b) return false;
        return (self.bits[a * self.words + b / 64] & (@as(u64, 1) << @intCast(b % 64))) != 0;
    }
};

const Coalescer = struct {
    arena: std.mem.Allocator,
    func: *const mir.Function,
    vcount: usize,
    parent: []mir.VReg,
    members: []std.ArrayList(mir.VReg),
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

    fn canMerge(self: *Coalescer, root_a: mir.VReg, root_b: mir.VReg) bool {
        for (self.members[root_a].items) |a| {
            for (self.members[root_b].items) |b| {
                if (self.interference.has(a, b)) return false;
                if (self.defInst(a)) |inst| {
                    if (!instSafeAlias(inst, b)) return false;
                }
                if (self.defInst(b)) |inst| {
                    if (!instSafeAlias(inst, a)) return false;
                }
            }
        }
        return true;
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
        try self.members[root_a].appendSlice(self.arena, self.members[root_b].items);
        self.members[root_b].clearRetainingCapacity();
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

fn markUse(flow: *Flow, defined: []const bool, vreg: mir.VReg, vcount: usize) void {
    if (vreg >= vcount) return;
    if (!defined[vreg]) {
        flow.use_set[vreg] = true;
    }
}

fn collectFlows(arena: std.mem.Allocator, func: *const mir.Function) ![]Flow {
    const vcount = func.vregs.len;
    const flows = try arena.alloc(Flow, func.blocks.len);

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

        var flow = Flow{
            .use_set = use_set,
            .def_set = def_set,
            .live_in = live_in,
            .live_out = live_out,
        };

        for (block.params) |param| {
            if (param >= vcount) return error.MissingSlot;
            def_set[param] = true;
            defined[param] = true;
        }

        for (block.insts) |inst| {
            for (inst.operands) |operand| {
                markUse(&flow, defined, operand, vcount);
            }
            if (inst.addr_index) |index| {
                markUse(&flow, defined, index, vcount);
            }
            switch (inst.extra) {
                .call => |target| switch (target) {
                    .indirect => |vreg| markUse(&flow, defined, vreg, vcount),
                    .symbol => {},
                },
                .edge => |edge| {
                    for (edge.args) |arg| {
                        markUse(&flow, defined, arg, vcount);
                    }
                },
                .brif => |info| {
                    for (info.then_edge.args) |arg| {
                        markUse(&flow, defined, arg, vcount);
                    }
                    for (info.else_edge.args) |arg| {
                        markUse(&flow, defined, arg, vcount);
                    }
                },
                else => {},
            }
            if (inst.dst) |dst| {
                if (dst >= vcount) return error.MissingSlot;
                def_set[dst] = true;
                defined[dst] = true;
            }
        }

        flows[block_index] = flow;
    }
    return flows;
}

fn solveFlows(func: *const mir.Function, flows: []Flow) !void {
    const vcount = func.vregs.len;
    var changed = true;
    while (changed) {
        changed = false;
        for (func.blocks, 0..) |block, block_index| {
            const flow = &flows[block_index];
            @memset(flow.live_out, false);

            const succs = successorsOf(&block);
            for (succs.targets[0..succs.len]) |target| {
                if (target >= func.blocks.len) return error.InvalidBlock;
                const target_flow = &flows[target];
                for (0..vcount) |v| {
                    if (target_flow.live_in[v]) {
                        flow.live_out[v] = true;
                    }
                }
            }

            for (0..vcount) |v| {
                const next_in = flow.use_set[v] or (flow.live_out[v] and !flow.def_set[v]);
                if (next_in != flow.live_in[v]) {
                    flow.live_in[v] = next_in;
                    changed = true;
                }
            }
        }
    }
}

fn addLiveUses(inst: *const mir.Inst, live: []bool, vcount: usize) void {
    for (inst.operands) |operand| {
        if (operand < vcount) live[operand] = true;
    }
    if (inst.addr_index) |index| {
        if (index < vcount) live[index] = true;
    }
    switch (inst.extra) {
        .call => |target| switch (target) {
            .indirect => |vreg| if (vreg < vcount) {
                live[vreg] = true;
            },
            .symbol => {},
        },
        .edge => |edge| {
            for (edge.args) |arg| {
                if (arg < vcount) live[arg] = true;
            }
        },
        .brif => |info| {
            for (info.then_edge.args) |arg| {
                if (arg < vcount) live[arg] = true;
            }
            for (info.else_edge.args) |arg| {
                if (arg < vcount) live[arg] = true;
            }
        },
        else => {},
    }
}

fn buildInterference(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    flows: []const Flow,
    interference: *Interference,
) !void {
    const vcount = func.vregs.len;
    const live = try arena.alloc(bool, vcount);

    for (func.blocks, 0..) |block, block_index| {
        @memcpy(live, flows[block_index].live_out);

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
                    for (0..vcount) |v| {
                        if (v == dst or !live[v]) continue;
                        if (copy_src != null and copy_src.? == v and
                            sameType(func.vregs[dst].ty, func.vregs[v].ty))
                        {
                            continue;
                        }
                        interference.add(dst, v);
                    }
                    live[dst] = false;
                }
            }
            addLiveUses(&inst, live, vcount);
        }

        for (block.params) |param| {
            if (param >= vcount or !live[param]) continue;
            for (0..vcount) |v| {
                if (v != param and live[v]) {
                    interference.add(param, @intCast(v));
                }
            }
        }

        if (block_index == func.entry) {
            for (func.params, 0..) |param_a, index_a| {
                if (param_a >= vcount or !live[param_a]) continue;
                for (func.params[index_a + 1 ..]) |param_b| {
                    if (param_b >= vcount or param_b == param_a or !live[param_b]) continue;
                    interference.add(param_a, param_b);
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
    if (inst.ty.isVector()) {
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

pub fn coalesce(arena: std.mem.Allocator, func: *mir.Function) ![]mir.VReg {
    const vcount = func.vregs.len;
    const representative = try arena.alloc(mir.VReg, vcount);
    for (representative, 0..) |*entry, i| {
        entry.* = @intCast(i);
    }
    if (vcount == 0) return representative;

    const flows = try collectFlows(arena, func);
    try solveFlows(func, flows);
    var interference = try Interference.init(arena, vcount);
    try buildInterference(arena, func, flows, &interference);

    const parent = try arena.alloc(mir.VReg, vcount);
    for (parent, 0..) |*entry, i| {
        entry.* = @intCast(i);
    }
    const members = try arena.alloc(std.ArrayList(mir.VReg), vcount);
    for (members, 0..) |*list, i| {
        list.* = .empty;
        try list.append(arena, @intCast(i));
    }

    const uses = try collectUseCounts(arena, func);
    const defs = try collectDefs(arena, func);
    const is_alloca = try collectAllocas(arena, func);

    var coalescer = Coalescer{
        .arena = arena,
        .func = func,
        .vcount = vcount,
        .parent = parent,
        .members = members,
        .uses = uses,
        .defs = defs,
        .is_alloca = is_alloca,
        .interference = interference,
    };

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
