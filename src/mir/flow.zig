const std = @import("std");
const mir = @import("mod.zig");
const ssa_flow = @import("../regalloc/ssa/flow.zig");

pub const Bits = ssa_flow.Bits;

pub const BlockFlow = struct {
    use: Bits,
    def: Bits,
    all: Bits,
    live_in: Bits,
    live_out: Bits,
};

const FlowSink = struct {
    use_bits: Bits,
    all_bits: Bits,
    def_bits: Bits,

    pub fn use(self: *FlowSink, vreg: mir.VReg) !void {
        if (vreg >= self.use_bits.bit_count) {
            return;
        }
        self.all_bits.set(vreg);
        if (!self.def_bits.has(vreg)) {
            self.use_bits.set(vreg);
        }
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

// NOTE: liveness per block, as bit sets so that functions with many blocks and registers stay affordable.
pub fn computeFlows(arena: std.mem.Allocator, func: *const mir.Function, options: Options) ![]BlockFlow {
    const vcount = func.vregs.len;
    const flows = try arena.alloc(BlockFlow, func.blocks.len);
    for (func.blocks, 0..) |block, block_index| {
        const use_bits = try Bits.init(arena, vcount);
        const def_bits = try Bits.init(arena, vcount);
        const all_bits = try Bits.init(arena, vcount);
        const live_in = try Bits.init(arena, vcount);
        const live_out = try Bits.init(arena, vcount);

        for (block.params) |param| {
            if (param < vcount) {
                def_bits.set(param);
            }
        }
        if (block_index == func.entry) {
            for (func.params) |param| {
                if (param < vcount) {
                    def_bits.set(param);
                }
            }
        }
        for (block.insts) |inst| {
            var sink = FlowSink{
                .use_bits = use_bits,
                .all_bits = all_bits,
                .def_bits = def_bits,
            };
            try visitUses(inst, options, &sink);
            if (inst.dst) |dst| {
                if (dst < vcount) {
                    def_bits.set(dst);
                }
            }
        }
        flows[block_index] = .{
            .use = use_bits,
            .def = def_bits,
            .all = all_bits,
            .live_in = live_in,
            .live_out = live_out,
        };
    }

    var changed = true;
    while (changed) {
        changed = false;
        // NOTE: successors mostly come later, so going backwards converges in a few passes.
        var block_index = func.blocks.len;
        while (block_index > 0) {
            block_index -= 1;
            const block = func.blocks[block_index];
            const flow = &flows[block_index];
            flow.live_out.clearAll();
            if (block.insts.len > 0) {
                const term = block.insts[block.insts.len - 1];
                switch (term.op) {
                    .br => switch (term.extra) {
                        .edge => |edge| if (edge.target < flows.len) {
                            flow.live_out.unionWith(flows[edge.target].live_in);
                        },
                        else => {},
                    },
                    .brif => switch (term.extra) {
                        .brif => |info| {
                            if (info.then_edge.target < flows.len) {
                                flow.live_out.unionWith(flows[info.then_edge.target].live_in);
                            }
                            if (info.else_edge.target < flows.len) {
                                flow.live_out.unionWith(flows[info.else_edge.target].live_in);
                            }
                        },
                        else => {},
                    },
                    else => {},
                }
            }
            for (
                flow.live_in.words,
                flow.use.words,
                flow.def.words,
                flow.live_out.words,
            ) |*in_word, use_word, def_word, out_word| {
                const next = use_word | (out_word & ~def_word);
                if (in_word.* != next) {
                    in_word.* = next;
                    changed = true;
                }
            }
        }
    }
    return flows;
}
