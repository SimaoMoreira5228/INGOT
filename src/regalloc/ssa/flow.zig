const std = @import("std");
const mir = @import("../../mir/mod.zig");
const ssa_cfg = @import("cfg.zig");
const ssa_verify = @import("verify.zig");

const max_u32: u32 = std.math.maxInt(u32);

pub const Successors = ssa_cfg.Successors;
pub const Loop = ssa_cfg.Loop;

pub const Bits = struct {
    words: []u64,
    bit_count: usize,

    pub fn init(arena: std.mem.Allocator, bit_count: usize) !Bits {
        const word_count = (bit_count + 63) / 64;
        const words = try arena.alloc(u64, word_count);
        @memset(words, 0);
        return .{
            .words = words,
            .bit_count = bit_count,
        };
    }

    pub fn wrap(words: []u64, bit_count: usize) Bits {
        return .{
            .words = words,
            .bit_count = bit_count,
        };
    }

    pub fn set(self: Bits, index: usize) void {
        if (index >= self.bit_count) return;
        self.words[index / 64] |= @as(u64, 1) << @intCast(index % 64);
    }

    pub fn clear(self: Bits, index: usize) void {
        if (index >= self.bit_count) return;
        self.words[index / 64] &= ~(@as(u64, 1) << @intCast(index % 64));
    }

    pub fn has(self: Bits, index: usize) bool {
        if (index >= self.bit_count) return false;
        return (self.words[index / 64] & (@as(u64, 1) << @intCast(index % 64))) != 0;
    }

    pub const Iterator = struct {
        words: []const u64,
        index: usize = 0,
        current: u64 = 0,

        // NOTE: the set bits in ascending order.
        pub fn next(self: *Iterator) ?usize {
            while (self.current == 0) {
                if (self.index == self.words.len) return null;
                self.current = self.words[self.index];
                self.index += 1;
            }
            const bit = @ctz(self.current);
            self.current &= self.current - 1;
            return (self.index - 1) * 64 + bit;
        }
    };

    pub fn iterator(self: Bits) Iterator {
        return .{ .words = self.words };
    }

    pub fn expand(self: Bits, flags: []bool) void {
        @memset(flags, false);
        var set_bits = self.iterator();
        while (set_bits.next()) |index| {
            flags[index] = true;
        }
    }

    pub fn clearAll(self: Bits) void {
        @memset(self.words, 0);
    }

    pub fn copyFrom(self: Bits, other: Bits) void {
        @memcpy(self.words, other.words);
    }

    pub fn unionWith(self: Bits, other: Bits) void {
        for (self.words, other.words) |*word, addend| {
            word.* |= addend;
        }
    }

    pub fn equals(self: Bits, other: Bits) bool {
        return std.mem.eql(u64, self.words, other.words);
    }
};

pub const DefKind = ssa_verify.DefKind;
pub const DefRef = ssa_verify.DefRef;

pub const Interference = struct {
    words: usize,
    bits: []u64,

    pub fn init(arena: std.mem.Allocator, count: usize) !Interference {
        const words = (count + 63) / 64;
        const bits = try arena.alloc(u64, count * words);
        @memset(bits, 0);
        return .{
            .words = words,
            .bits = bits,
        };
    }

    pub fn add(self: *Interference, a: usize, b: usize) void {
        if (a == b) return;
        self.bits[a * self.words + b / 64] |= @as(u64, 1) << @intCast(b % 64);
        self.bits[b * self.words + a / 64] |= @as(u64, 1) << @intCast(a % 64);
    }

    pub fn has(self: *const Interference, a: usize, b: usize) bool {
        if (a == b) return false;
        return (self.bits[a * self.words + b / 64] & (@as(u64, 1) << @intCast(b % 64))) != 0;
    }

    pub fn row(self: *const Interference, a: usize) []const u64 {
        return self.bits[a * self.words ..][0..self.words];
    }
};

pub const Analysis = struct {
    vcount: usize,
    block_count: usize,
    words: usize,
    ignored: []bool,
    defs: []DefRef,
    use_count: []u32,
    block_inst_base: []u32,
    live_before_words: []u64,
    entry_live_words: []u64,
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

    pub fn liveBefore(self: *const Analysis, block: u32, index: u32) Bits {
        const flat_index = @as(usize, self.block_inst_base[block]) + index;
        const start = flat_index * self.words;
        return Bits.wrap(self.live_before_words[start..][0..self.words], self.vcount);
    }

    pub fn entryLive(self: *const Analysis, block: u32) Bits {
        const start = @as(usize, block) * self.words;
        return Bits.wrap(self.entry_live_words[start..][0..self.words], self.vcount);
    }

    pub fn dominates(self: *const Analysis, a: u32, b: u32) bool {
        return ssa_cfg.dominatesWithIdom(self.idom, self.block_count, a, b);
    }
};

pub fn sameType(a: mir.MirType, b: mir.MirType) bool {
    return a.kind == b.kind and a.bits == b.bits and a.lanes == b.lanes and a.elem_kind == b.elem_kind;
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
        .sub, .shl, .lshr, .ashr, .popcount, .byteswap, .rotl => {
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

fn addEdgeLiveUses(edge: mir.Edge, ignored: []const bool, live: Bits) void {
    for (edge.args) |arg| {
        if (arg < live.bit_count and !ignored[arg]) live.set(arg);
    }
}

fn addInstLiveUses(inst: mir.Inst, ignored: []const bool, live: Bits) void {
    for (inst.operands) |operand| {
        if (operand < live.bit_count and !ignored[operand]) live.set(operand);
    }
    if (inst.addr_index) |index| {
        if (index < live.bit_count and !ignored[index]) live.set(index);
    }
    switch (inst.extra) {
        .call => |target| switch (target) {
            .indirect => |callee| {
                if (callee < live.bit_count and !ignored[callee]) live.set(callee);
            },
            .symbol => {},
        },
        .edge => |edge| addEdgeLiveUses(edge, ignored, live),
        .brif => |info| {
            addEdgeLiveUses(info.then_edge, ignored, live);
            addEdgeLiveUses(info.else_edge, ignored, live);
        },
        else => {},
    }
}

fn addBitInterference(interference: *Interference, a: usize, b: usize, ignored: []const bool) void {
    if (a == b) return;
    if (a < ignored.len and ignored[a]) return;
    if (b < ignored.len and ignored[b]) return;
    interference.add(a, b);
}

fn addLiveInterference(
    interference: *Interference,
    live: Bits,
    dst: usize,
    ignored: []const bool,
    skip_partner: ?usize,
) void {
    for (live.words, 0..) |word_value, word_index| {
        var word = word_value;
        while (word != 0) {
            const bit: usize = @intCast(@ctz(word));
            word &= word - 1;
            const other = word_index * 64 + bit;
            if (other >= live.bit_count or other == dst) continue;
            if (skip_partner) |partner| {
                if (other == partner) continue;
            }
            addBitInterference(interference, dst, other, ignored);
        }
    }
}

fn addDstSafetyInterference(
    interference: *Interference,
    inst: mir.Inst,
    dst: mir.VReg,
    vregs: []const mir.VRegInfo,
    ignored: []const bool,
    copied_src: ?usize,
) void {
    for (inst.operands) |operand| {
        if (operand == dst or operand >= vregs.len) continue;
        if (copied_src) |src| {
            if (operand == src) continue;
        }
        if (!sameType(vregs[dst].ty, vregs[operand].ty) or !aliasSafe(&inst, operand)) {
            addBitInterference(interference, dst, operand, ignored);
        }
    }
    if (inst.addr_index) |index| {
        if (index != dst and index < vregs.len) {
            if (copied_src == null or copied_src.? != index) {
                if (!sameType(vregs[dst].ty, vregs[index].ty) or !aliasSafe(&inst, index)) {
                    addBitInterference(interference, dst, index, ignored);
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
                            addBitInterference(interference, dst, callee, ignored);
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

fn addCliqueInterference(
    interference: *Interference,
    members: Bits,
    ignored: []const bool,
) void {
    const word_count = members.words.len;
    for (0..word_count) |word_index| {
        var word = members.words[word_index];
        while (word != 0) {
            const bit: usize = @intCast(@ctz(word));
            word &= word - 1;
            const a = word_index * 64 + bit;
            if (a >= members.bit_count or ignored[a]) continue;

            if (bit < 63) {
                const mask = ~((@as(u64, 1) << @intCast(bit + 1)) - 1);
                var same = members.words[word_index] & mask;
                while (same != 0) {
                    const other_bit: usize = @intCast(@ctz(same));
                    same &= same - 1;
                    const b = word_index * 64 + other_bit;
                    if (b < members.bit_count and !ignored[b]) {
                        interference.add(a, b);
                    }
                }
            }

            for (word_index + 1..word_count) |later_index| {
                var later = members.words[later_index];
                while (later != 0) {
                    const other_bit: usize = @intCast(@ctz(later));
                    later &= later - 1;
                    const b = later_index * 64 + other_bit;
                    if (b < members.bit_count and !ignored[b]) {
                        interference.add(a, b);
                    }
                }
            }
        }
    }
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

    const live_before_words = try arena.alloc(u64, total_insts * word_count);
    @memset(live_before_words, 0);
    const entry_live_words = try arena.alloc(u64, block_count * word_count);
    @memset(entry_live_words, 0);
    var interference = try Interference.init(arena, vcount);

    const live = try Bits.init(arena, vcount);
    const block_out = try Bits.init(arena, vcount);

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
                    addLiveInterference(&interference, live, dst, ignored, copied_src);
                    addDstSafetyInterference(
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
            addInstLiveUses(inst, ignored, live);
            const flat_index = @as(usize, block_inst_base[block_index]) + inst_index;
            @memcpy(
                live_before_words[flat_index * word_count ..][0..word_count],
                live.words,
            );
        }

        const entry_live = Bits.wrap(entry_live_words[block_index * word_count ..][0..word_count], vcount);
        const clean_in = Bits.wrap(live_in_words[block_index * word_count ..][0..word_count], vcount);
        entry_live.copyFrom(clean_in);
        for (block.params) |param| {
            if (param < vcount and !ignored[param]) entry_live.set(param);
        }
        if (block_index == entry) {
            for (func.params) |param| {
                if (param < vcount and !ignored[param]) entry_live.set(param);
            }
        }
        addCliqueInterference(&interference, entry_live, ignored);
    }

    const positions = try computePositions(arena, func, rpo);
    const call_crossing = try arena.alloc(bool, vcount);
    @memset(call_crossing, false);
    for (func.blocks, 0..) |block, block_index| {
        for (block.insts, 0..) |inst, inst_index| {
            if (!inst.op.isCallLike()) continue;
            if (inst_index + 1 >= block.insts.len) continue;
            const flat_index = @as(usize, block_inst_base[block_index]) + inst_index + 1;
            const after_words = live_before_words[flat_index * word_count ..][0..word_count];
            for (after_words, 0..) |word_value, word_index| {
                var word = word_value;
                while (word != 0) {
                    const bit: usize = @intCast(@ctz(word));
                    word &= word - 1;
                    const vreg = word_index * 64 + bit;
                    if (vreg >= vcount or ignored[vreg]) continue;
                    if (inst.dst) |dst| {
                        if (vreg == dst) continue;
                    }
                    call_crossing[vreg] = true;
                }
            }
        }
    }

    return Analysis{
        .vcount = vcount,
        .block_count = block_count,
        .words = word_count,
        .ignored = ignored,
        .defs = defs,
        .use_count = use_count,
        .block_inst_base = block_inst_base,
        .live_before_words = live_before_words,
        .entry_live_words = entry_live_words,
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
}
