const std = @import("std");
const mir = @import("../../mir/mod.zig");
const ssa_cfg = @import("cfg.zig");
const ssa_verify = @import("verify.zig");
const live_store = @import("live_store.zig");

const max_u32: u32 = std.math.maxInt(u32);

pub const Successors = ssa_cfg.Successors;
pub const Loop = ssa_cfg.Loop;

pub const Bits = live_store.Bits;
pub const LiveSpan = live_store.LiveSpan;
pub const LiveSet = live_store.LiveSet;
pub const Interference = live_store.Interference;

pub const DefKind = ssa_verify.DefKind;
pub const DefRef = ssa_verify.DefRef;

pub const Analysis = struct {
    vcount: usize,
    block_count: usize,
    words: usize,
    ignored: []bool,
    defs: []DefRef,
    use_count: []u32,
    block_inst_base: []u32,
    sparse_live: bool,
    live_before_words: []u64,
    live_before_sparse: []u32,
    live_before_spans: []LiveSpan,
    entry_live_words: []u64,
    entry_live_sparse: []u32,
    entry_live_spans: []LiveSpan,
    interference: Interference,
    successors: []Successors,
    rpo: []u32,
    idom: []u32,
    dom_preorder: []u32,
    block_depth: []u32,
    loops: []Loop,
    start_pos: []u32,
    end_pos: []u32,
    call_crossing: []bool,
    entry: u32,

    pub fn liveBefore(self: *const Analysis, block: u32, index: u32) LiveSet {
        const flat_index = @as(usize, self.block_inst_base[block]) + index;
        if (self.sparse_live) {
            const span = self.live_before_spans[flat_index];
            return .{
                .sparse = self.live_before_sparse[span.start..][0..span.len],
                .bit_count = self.vcount,
            };
        }
        const start = flat_index * self.words;
        return .{
            .words = self.live_before_words[start..][0..self.words],
            .bit_count = self.vcount,
        };
    }

    pub fn entryLive(self: *const Analysis, block: u32) LiveSet {
        if (self.sparse_live) {
            const span = self.entry_live_spans[block];
            return .{
                .sparse = self.entry_live_sparse[span.start..][0..span.len],
                .bit_count = self.vcount,
            };
        }
        const start = @as(usize, block) * self.words;
        return .{
            .words = self.entry_live_words[start..][0..self.words],
            .bit_count = self.vcount,
        };
    }

    pub fn dominates(self: *const Analysis, a: u32, b: u32) bool {
        return ssa_cfg.dominatesWithIdom(self.idom, self.block_count, a, b);
    }
};

pub fn sameType(a: mir.MirType, b: mir.MirType) bool {
    return a.kind == b.kind and a.bits == b.bits and a.lanes == b.lanes and a.elem_kind == b.elem_kind;
}

// NOTE: whether a result may take the register of an operand that dies where it is made. A narrow
// integer is held zero-extended, so a cast in place costs nothing or one instruction.
pub fn shareable(inst: *const mir.Inst, dst: mir.MirType, operand: mir.MirType) bool {
    return switch (inst.op) {
        .sext, .zext, .trunc, .bitcast => !isFpr(dst) and !isFpr(operand),
        else => sameType(dst, operand),
    };
}

fn isFpr(ty: mir.MirType) bool {
    return ty.isFloat() or ty.isVector();
}

pub fn isCopyOp(op: mir.Op) bool {
    return op == .mov or op == .freeze;
}

pub fn isRematOp(op: mir.Op) bool {
    return switch (op) {
        .const_int, .const_float, .const_null, .global_addr => true,
        else => false,
    };
}

fn instUsesVreg(inst: *const mir.Inst, vreg: mir.VReg) bool {
    for (inst.operands) |operand| {
        if (operand == vreg) return true;
    }
    if (inst.addr_index) |index| {
        if (index == vreg) return true;
    }
    return switch (inst.extra) {
        .call => |target| switch (target) {
            .indirect => |callee| callee == vreg,
            .symbol => false,
        },
        else => false,
    };
}

pub fn aliasSafe(inst: *const mir.Inst, vreg: mir.VReg) bool {
    if (!instUsesVreg(inst, vreg)) return true;
    if (inst.ty.isVector()) {
        return switch (inst.op) {
            .mov, .freeze => inst.operands.len == 1 and inst.operands[0] == vreg,
            else => false,
        };
    }
    return switch (inst.op) {
        .mov, .freeze, .sext, .zext, .trunc, .bitcast => {
            return inst.operands.len == 1 and inst.operands[0] == vreg;
        },
        .fneg, .fabs => {
            return inst.operands.len == 1 and inst.operands[0] == vreg;
        },
        .add, .mul, .and_, .or_, .xor => {
            if (inst.operands.len >= 1 and inst.operands[0] == vreg) return true;
            return inst.operands.len >= 2 and inst.operands[1] == vreg;
        },
        .sub, .shl, .lshr, .ashr, .popcount, .ctz, .clz, .byteswap, .rotl => {
            return inst.operands.len >= 1 and inst.operands[0] == vreg;
        },
        .udiv, .sdiv, .urem, .srem, .udiv_safe, .sdiv_safe, .urem_safe, .srem_safe => {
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
        else => false,
    };
}

fn addEdgeUseBits(edge: mir.Edge, ignored: []const bool, defined: Bits, use_set: Bits) void {
    for (edge.args) |arg| {
        if (arg >= defined.bit_count) continue;
        if (ignored[arg]) continue;
        if (!defined.has(arg)) use_set.set(arg);
    }
}

fn addBlockFlow(inst: mir.Inst, ignored: []const bool, defined: Bits, use_set: Bits, def_set: Bits) void {
    for (inst.operands) |operand| {
        if (operand >= defined.bit_count or ignored[operand]) continue;
        if (!defined.has(operand)) use_set.set(operand);
    }
    if (inst.addr_index) |index| {
        if (index < defined.bit_count and !ignored[index] and !defined.has(index)) {
            use_set.set(index);
        }
    }
    switch (inst.extra) {
        .call => |target| switch (target) {
            .indirect => |callee| {
                if (callee < defined.bit_count and !ignored[callee] and !defined.has(callee)) {
                    use_set.set(callee);
                }
            },
            .symbol => {},
        },
        .edge => |edge| addEdgeUseBits(edge, ignored, defined, use_set),
        .brif => |info| {
            addEdgeUseBits(info.then_edge, ignored, defined, use_set);
            addEdgeUseBits(info.else_edge, ignored, defined, use_set);
        },
        else => {},
    }
    if (inst.dst) |dst| {
        if (dst < defined.bit_count and !ignored[dst]) {
            defined.set(dst);
            def_set.set(dst);
        }
    }
}

fn addBitInterference(
    arena: std.mem.Allocator,
    interference: *Interference,
    a: usize,
    b: usize,
    ignored: []const bool,
) !void {
    if (a == b) return;
    if (a < ignored.len and ignored[a]) return;
    if (b < ignored.len and ignored[b]) return;
    try interference.add(arena, a, b);
}

fn addLiveInterference(
    arena: std.mem.Allocator,
    interference: *Interference,
    live: Bits,
    dst: usize,
    ignored: []const bool,
    skip_partner: ?usize,
) !void {
    var set_bits = live.iterator();
    while (set_bits.next()) |other| {
        if (other >= live.bit_count or other == dst) continue;
        if (skip_partner) |partner| {
            if (other == partner) continue;
        }
        try addBitInterference(arena, interference, dst, other, ignored);
    }
}

fn addDstSafetyInterference(
    arena: std.mem.Allocator,
    interference: *Interference,
    inst: mir.Inst,
    dst: mir.VReg,
    vregs: []const mir.VRegInfo,
    ignored: []const bool,
    copied_src: ?usize,
) !void {
    for (inst.operands) |operand| {
        if (operand == dst or operand >= vregs.len) continue;
        if (copied_src) |src| {
            if (operand == src) continue;
        }
        if (!shareable(&inst, vregs[dst].ty, vregs[operand].ty) or !aliasSafe(&inst, operand)) {
            try addBitInterference(arena, interference, dst, operand, ignored);
        }
    }
    if (inst.addr_index) |index| {
        if (index != dst and index < vregs.len) {
            if (copied_src == null or copied_src.? != index) {
                if (!sameType(vregs[dst].ty, vregs[index].ty) or !aliasSafe(&inst, index)) {
                    try addBitInterference(arena, interference, dst, index, ignored);
                }
            }
        }
    }
    switch (inst.extra) {
        .call => |target| switch (target) {
            .indirect => |callee| {
                if (callee != dst and callee < vregs.len) {
                    if (copied_src == null or copied_src.? != callee) {
                        if (!sameType(vregs[dst].ty, vregs[callee].ty) or !aliasSafe(&inst, callee)) {
                            try addBitInterference(arena, interference, dst, callee, ignored);
                        }
                    }
                }
            },
            .symbol => {},
        },
        else => {},
    }
}

fn raiseEdgeUses(edge: mir.Edge, pos: u32, end_pos: []u32) void {
    for (edge.args) |arg| {
        if (arg < end_pos.len and pos > end_pos[arg]) end_pos[arg] = pos;
    }
}

fn raiseInstUses(inst: mir.Inst, pos: u32, end_pos: []u32) void {
    for (inst.operands) |operand| {
        if (operand < end_pos.len and pos > end_pos[operand]) end_pos[operand] = pos;
    }
    if (inst.addr_index) |index| {
        if (index < end_pos.len and pos > end_pos[index]) end_pos[index] = pos;
    }
    switch (inst.extra) {
        .call => |target| switch (target) {
            .indirect => |callee| {
                if (callee < end_pos.len and pos > end_pos[callee]) end_pos[callee] = pos;
            },
            .symbol => {},
        },
        .edge => |edge| raiseEdgeUses(edge, pos, end_pos),
        .brif => |info| {
            raiseEdgeUses(info.then_edge, pos, end_pos);
            raiseEdgeUses(info.else_edge, pos, end_pos);
        },
        else => {},
    }
}

fn computePositions(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    rpo: []const u32,
) !struct { start: []u32, end: []u32 } {
    const vcount = func.vregs.len;
    const start_pos = try arena.alloc(u32, vcount);
    @memset(start_pos, max_u32);
    const end_pos = try arena.alloc(u32, vcount);
    @memset(end_pos, 0);

    for (func.params) |param| {
        if (param < vcount) start_pos[param] = 0;
    }

    var cursor: u32 = 1;
    for (rpo) |block_index| {
        const block = &func.blocks[block_index];
        const block_start = cursor;
        const inst_base = cursor + 1;
        const inst_count: u32 = @intCast(block.insts.len);
        cursor = inst_base + inst_count + 2;

        for (block.params) |param| {
            if (param >= vcount) continue;
            if (block_start < start_pos[param]) start_pos[param] = block_start;
            if (block_start > end_pos[param]) end_pos[param] = block_start;
        }
        for (block.insts, 0..) |inst, inst_index| {
            const pos = inst_base + @as(u32, @intCast(inst_index));
            if (inst.dst) |dst| {
                if (dst < vcount) {
                    if (pos < start_pos[dst]) start_pos[dst] = pos;
                    if (pos > end_pos[dst]) end_pos[dst] = pos;
                }
            }
            raiseInstUses(inst, pos, end_pos);
        }
    }

    for (0..vcount) |index| {
        if (start_pos[index] == max_u32) start_pos[index] = 0;
        if (end_pos[index] < start_pos[index]) end_pos[index] = start_pos[index];
    }
    return .{
        .start = start_pos,
        .end = end_pos,
    };
}

pub fn analyze(arena: std.mem.Allocator, func: *const mir.Function) !?Analysis {
    const vcount = func.vregs.len;
    const block_count = func.blocks.len;
    const entry = func.entry;
    if (block_count == 0 or entry >= block_count) return null;

    const verified = (try ssa_verify.verifySsa(arena, func)) orelse return null;
    const ignored = verified.ignored;
    const defs = verified.defs;
    const use_count = verified.use_count;

    const successors = try arena.alloc(Successors, block_count);
    for (func.blocks, 0..) |block, block_index| {
        const succ = ssa_cfg.successorsOf(&block);
        if (block.insts.len == 0) return null;
        const term = block.insts[block.insts.len - 1];
        if (!term.op.isTerminator()) return null;
        for (succ.slice()) |target| {
            if (target >= block_count) return null;
        }
        successors[block_index] = succ;
    }

    const rpo_result = try ssa_cfg.collectRpo(arena, block_count, entry, successors);
    const rpo = rpo_result.order;
    const reachable = rpo_result.reachable;
    const predecessors = try ssa_cfg.buildPredecessors(arena, block_count, successors);
    const dom = try ssa_cfg.computeDominators(
        arena,
        block_count,
        entry,
        predecessors,
        rpo,
        reachable,
    );
    const block_depth = try arena.alloc(u32, block_count);
    @memset(block_depth, 0);
    const loops = try ssa_cfg.buildLoops(
        arena,
        block_count,
        predecessors,
        successors,
        dom.idom,
        reachable,
        block_depth,
    );

    const word_count = (vcount + 63) / 64;
    const block_use_words = try arena.alloc(u64, word_count * block_count);
    @memset(block_use_words, 0);
    const block_def_words = try arena.alloc(u64, word_count * block_count);
    @memset(block_def_words, 0);
    const live_in_words = try arena.alloc(u64, word_count * block_count);
    @memset(live_in_words, 0);
    const live_out_words = try arena.alloc(u64, word_count * block_count);
    @memset(live_out_words, 0);

    for (func.blocks, 0..) |block, block_index| {
        const use_set = Bits.wrap(block_use_words[block_index * word_count ..][0..word_count], vcount);
        const def_set = Bits.wrap(block_def_words[block_index * word_count ..][0..word_count], vcount);
        const defined = try Bits.init(arena, vcount);
        for (block.params) |param| {
            if (param < vcount and !ignored[param]) {
                defined.set(param);
                def_set.set(param);
            }
        }
        for (block.insts) |inst| {
            addBlockFlow(inst, ignored, defined, use_set, def_set);
        }
    }

    var new_out = try Bits.init(arena, vcount);
    var new_in = try Bits.init(arena, vcount);
    var changed = true;
    while (changed) {
        changed = false;
        for (0..block_count) |block_index| {
            const out_view = Bits.wrap(live_out_words[block_index * word_count ..][0..word_count], vcount);
            const in_view = Bits.wrap(live_in_words[block_index * word_count ..][0..word_count], vcount);
            new_out.clearAll();
            for (successors[block_index].slice()) |target| {
                const target_in = Bits.wrap(live_in_words[target * word_count ..][0..word_count], vcount);
                new_out.unionWith(target_in);
            }
            const use_set = Bits.wrap(block_use_words[block_index * word_count ..][0..word_count], vcount);
            const def_set = Bits.wrap(block_def_words[block_index * word_count ..][0..word_count], vcount);
            for (new_in.words, 0..) |*word, word_index| {
                word.* = use_set.words[word_index] | (new_out.words[word_index] & ~def_set.words[word_index]);
            }
            if (!new_out.equals(out_view)) {
                out_view.copyFrom(new_out);
                changed = true;
            }
            if (!new_in.equals(in_view)) {
                in_view.copyFrom(new_in);
                changed = true;
            }
        }
    }

    const block_inst_base = try arena.alloc(u32, block_count);
    var total_insts: usize = 0;
    for (func.blocks, 0..) |block, block_index| {
        if (total_insts > max_u32) return null;
        block_inst_base[block_index] = @intCast(total_insts);
        total_insts += block.insts.len;
    }

    const live_rows = total_insts + block_count;
    const dense_words_total = live_rows * word_count;
    const small_dense = dense_words_total <= (1 << 20) / @sizeOf(u64);
    var sparse_live = false;
    var live_before_words: []u64 = &.{};
    var live_before_sparse: []u32 = &.{};
    var live_before_spans: []LiveSpan = &.{};
    var entry_live_words: []u64 = &.{};
    var entry_live_sparse: []u32 = &.{};
    var entry_live_spans: []LiveSpan = &.{};
    var interference = try Interference.init(arena, vcount);

    const live = try Bits.init(arena, vcount);
    const block_out = try Bits.init(arena, vcount);
    const entry_scratch = try Bits.init(arena, vcount);

    if (small_dense) {
        live_before_words = try arena.alloc(u64, total_insts * word_count);
        @memset(live_before_words, 0);
        entry_live_words = try arena.alloc(u64, block_count * word_count);
        @memset(entry_live_words, 0);

        for (func.blocks, 0..) |block, block_index| {
            block_out.clearAll();
            for (successors[block_index].slice()) |target| {
                const target_in = Bits.wrap(live_in_words[target * word_count ..][0..word_count], vcount);
                block_out.unionWith(target_in);
            }
            live.copyFrom(block_out);

            var inst_index = block.insts.len;
            while (inst_index > 0) {
                inst_index -= 1;
                const inst = block.insts[inst_index];
                if (inst.dst) |dst| {
                    if (dst < vcount and !ignored[dst]) {
                        var copied_src: ?usize = null;
                        if (isCopyOp(inst.op) and inst.operands.len == 1) {
                            const src = inst.operands[0];
                            if (src < vcount and sameType(func.vregs[dst].ty, func.vregs[src].ty)) {
                                copied_src = src;
                            }
                        }
                        try addLiveInterference(arena, &interference, live, dst, ignored, copied_src);
                        try addDstSafetyInterference(
                            arena,
                            &interference,
                            inst,
                            dst,
                            func.vregs,
                            ignored,
                            copied_src,
                        );
                        live.clear(dst);
                    }
                }
                live_store.addInstLiveUses(inst, ignored, live);
                const flat_index = @as(usize, block_inst_base[block_index]) + inst_index;
                @memcpy(
                    live_before_words[flat_index * word_count ..][0..word_count],
                    live.words,
                );
            }

            const entry_live = Bits.wrap(entry_live_words[block_index * word_count ..][0..word_count], vcount);
            live_store.fillEntryLive(entry_live, live_in_words, block_index, entry, func, &block, ignored, vcount, word_count);
            try live_store.addCliqueInterference(arena, &interference, entry_live, ignored);
        }
    } else {
        var live_entries: usize = 0;
        var entry_entries: usize = 0;
        for (func.blocks, 0..) |block, block_index| {
            block_out.clearAll();
            for (successors[block_index].slice()) |target| {
                const target_in = Bits.wrap(live_in_words[target * word_count ..][0..word_count], vcount);
                block_out.unionWith(target_in);
            }
            live.copyFrom(block_out);

            var inst_index = block.insts.len;
            while (inst_index > 0) {
                inst_index -= 1;
                const inst = block.insts[inst_index];
                if (inst.dst) |dst| {
                    if (dst < vcount and !ignored[dst]) {
                        var copied_src: ?usize = null;
                        if (isCopyOp(inst.op) and inst.operands.len == 1) {
                            const src = inst.operands[0];
                            if (src < vcount and sameType(func.vregs[dst].ty, func.vregs[src].ty)) {
                                copied_src = src;
                            }
                        }
                        try addLiveInterference(arena, &interference, live, dst, ignored, copied_src);
                        try addDstSafetyInterference(
                            arena,
                            &interference,
                            inst,
                            dst,
                            func.vregs,
                            ignored,
                            copied_src,
                        );
                        live.clear(dst);
                    }
                }
                live_store.addInstLiveUses(inst, ignored, live);
                for (live.words) |word| live_entries += @popCount(word);
            }

            live_store.fillEntryLive(entry_scratch, live_in_words, block_index, entry, func, &block, ignored, vcount, word_count);
            try live_store.addCliqueInterference(arena, &interference, entry_scratch, ignored);
            for (entry_scratch.words) |word| entry_entries += @popCount(word);
        }

        const sparse_bytes = (live_entries + entry_entries) * @sizeOf(u32) + live_rows * @sizeOf(LiveSpan);
        const dense_bytes = dense_words_total * @sizeOf(u64);
        sparse_live = sparse_bytes < dense_bytes;
        if (sparse_live) {
            live_before_sparse = try arena.alloc(u32, live_entries);
            live_before_spans = try arena.alloc(LiveSpan, total_insts);
            entry_live_sparse = try arena.alloc(u32, entry_entries);
            entry_live_spans = try arena.alloc(LiveSpan, block_count);
        } else {
            live_before_words = try arena.alloc(u64, total_insts * word_count);
            entry_live_words = try arena.alloc(u64, block_count * word_count);
        }
        if (sparse_live) {
            live_store.fillSparseLive(
                func,
                successors,
                live_in_words,
                ignored,
                block_inst_base,
                vcount,
                word_count,
                entry,
                live,
                block_out,
                entry_scratch,
                live_before_sparse,
                live_before_spans,
                entry_live_sparse,
                entry_live_spans,
            );
        } else {
            live_store.fillDenseLive(
                func,
                successors,
                live_in_words,
                ignored,
                block_inst_base,
                vcount,
                word_count,
                entry,
                live,
                block_out,
                entry_scratch,
                live_before_words,
                entry_live_words,
            );
        }
    }
    interference.finalize();

    const positions = try computePositions(arena, func, rpo);
    const call_crossing = try arena.alloc(bool, vcount);
    @memset(call_crossing, false);
    var analysis = Analysis{
        .vcount = vcount,
        .block_count = block_count,
        .words = word_count,
        .ignored = ignored,
        .defs = defs,
        .use_count = use_count,
        .block_inst_base = block_inst_base,
        .sparse_live = sparse_live,
        .live_before_words = live_before_words,
        .live_before_sparse = live_before_sparse,
        .live_before_spans = live_before_spans,
        .entry_live_words = entry_live_words,
        .entry_live_sparse = entry_live_sparse,
        .entry_live_spans = entry_live_spans,
        .interference = interference,
        .successors = successors,
        .rpo = rpo,
        .idom = dom.idom,
        .dom_preorder = dom.preorder,
        .block_depth = block_depth,
        .loops = loops,
        .start_pos = positions.start,
        .end_pos = positions.end,
        .call_crossing = call_crossing,
        .entry = entry,
    };
    for (func.blocks, 0..) |block, block_index| {
        for (block.insts, 0..) |inst, inst_index| {
            if (!inst.op.isCallLike()) continue;
            if (inst_index + 1 >= block.insts.len) continue;
            const after = analysis.liveBefore(@intCast(block_index), @intCast(inst_index + 1));
            var set_bits = after.iterator();
            while (set_bits.next()) |vreg| {
                if (vreg >= vcount or ignored[vreg]) continue;
                if (inst.dst) |dst| {
                    if (vreg == dst) continue;
                }
                call_crossing[vreg] = true;
            }
        }
    }
    return analysis;
}
