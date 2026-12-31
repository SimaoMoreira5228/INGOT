const std = @import("std");
const ir = @import("../../../ir/mod.zig");
const loops_mod = @import("../../../analysis/loops.zig");
const loop_legality = @import("../../../vec/loop/legality.zig");
const gf2 = @import("gf2.zig");
const pattern = @import("pattern.zig");

const Value = ir.Value;
const Block = ir.Block;
const Edge = ir.Edge;
const Function = ir.Function;
const Loop = loops_mod.Loop;
const Word = gf2.Word;
const Bit = gf2.Bit;

const max_block_visits = 1024;

pub const Error = std.mem.Allocator.Error || error{Unsupported};

pub const Input = struct {
    value: *Value,
    first: u8,
    width: u8,
};

// NOTE: runs a loop with a constant trip count on symbolic inputs.
pub const Evaluator = struct {
    temp: std.mem.Allocator,
    func: *Function,
    loop: *const Loop,
    words: std.AutoHashMapUnmanaged(*Value, Word) = .empty,
    inputs: std.ArrayList(Input) = .empty,
    input_bits: u16 = 0,
    scratch: std.ArrayList(Word) = .empty,
    executed: u32 = 0,

    pub fn addInput(self: *Evaluator, value: *Value) Error!void {
        if (value.op == .const_int) return;
        for (self.inputs.items) |input| {
            if (input.value == value) return;
        }
        const width = try widthOf(value);
        if (self.input_bits + width > gf2.max_inputs) return error.Unsupported;
        try self.inputs.append(self.temp, .{
            .value = value,
            .first = @intCast(self.input_bits),
            .width = @intCast(width),
        });
        self.input_bits += width;
    }

    // NOTE: returns the edge that leaves the loop. All inputs have to be added first.
    pub fn run(self: *Evaluator, preheader_edge: *const Edge) Error!*Edge {
        for (self.inputs.items) |input| {
            const word = try self.define(input.value);
            word.setInput(input.first, knownOnes(input.value));
        }

        var block = preheader_edge.block;
        try self.assignParams(preheader_edge);
        var visits: u32 = 0;
        while (visits < max_block_visits) : (visits += 1) {
            try self.runBlock(block);
            const term = block.last orelse return error.Unsupported;
            var edge: *Edge = undefined;
            switch (term.op) {
                .br => edge = term.edgeAt(0).?,
                .brif => {
                    const condition = (try self.wordOf(term.operands[0])).bit(0);
                    if (!condition.isConstant()) {
                        block = try self.runDiamond(term, condition);
                        continue;
                    }
                    edge = term.edgeAt(if (condition.one != 0) 0 else 1).?;
                },
                else => return error.Unsupported,
            }
            if (!loops_mod.contains(self.loop, edge.block.id)) return edge;
            try self.assignParams(edge);
            block = edge.block;
        }
        return error.Unsupported;
    }

    // NOTE: follows the straight blocks of one side of a branch to the edge that enters the join.
    fn armEnd(self: *const Evaluator, edge: *Edge) *Edge {
        var current = edge;
        for (0..self.loop.blocks.len) |_| {
            const block = current.block;
            if (!loops_mod.contains(self.loop, block.id) or block.id == self.loop.header_id) break;
            if (block.params.items.len != 0 or block.preds.items.len != 1) break;
            const term = block.last orelse break;
            if (term.op != .br) break;
            current = term.edgeAt(0).?;
        }
        return current;
    }

    fn runArm(self: *Evaluator, edge: *const Edge, join: *Block) Error!void {
        var block = edge.block;
        while (block != join) {
            try self.runBlock(block);
            block = block.last.?.edgeAt(0).?.block;
        }
    }

    // NOTE: merges the two sides of a branch on a symbolic bit and returns the block they join in.
    fn runDiamond(self: *Evaluator, term: *Value, condition: Bit) Error!*Block {
        const then_edge = term.edgeAt(0).?;
        const else_edge = term.edgeAt(1).?;
        const then_out = self.armEnd(then_edge);
        const else_out = self.armEnd(else_edge);
        const join = then_out.block;
        if (else_out.block != join or !loops_mod.contains(self.loop, join.id)) return error.Unsupported;
        try self.runArm(then_edge, join);
        try self.runArm(else_edge, join);

        const count = join.params.items.len;
        if (then_out.args.len != count or else_out.args.len != count) return error.Unsupported;
        try self.reserveScratch(count);
        for (0..count) |index| {
            const if_true = try self.wordOf(then_out.args[index] orelse return error.Unsupported);
            const if_false = try self.wordOf(else_out.args[index] orelse return error.Unsupported);
            if (!self.scratch.items[index].setSelect(condition, if_true, if_false)) return error.Unsupported;
        }
        for (join.params.items, 0..) |param, index| {
            const word = try self.define(param);
            word.set(self.scratch.items[index]);
        }
        return join;
    }

    fn reserveScratch(self: *Evaluator, count: usize) Error!void {
        while (self.scratch.items.len < count) {
            const columns = try self.temp.alloc(u64, self.input_bits);
            try self.scratch.append(self.temp, .{ .constant = 0, .columns = columns });
        }
    }

    fn assignParams(self: *Evaluator, edge: *const Edge) Error!void {
        const params = edge.block.params.items;
        if (edge.args.len != params.len) return error.Unsupported;
        try self.reserveScratch(params.len);
        for (edge.args, 0..) |arg, index| {
            const source = try self.wordOf(arg orelse return error.Unsupported);
            self.scratch.items[index].set(source);
        }
        for (params, 0..) |param, index| {
            const word = try self.define(param);
            word.set(self.scratch.items[index]);
        }
    }

    // NOTE: the bits of an input that can be set, so that a masked or widened state stays affine.
    fn knownOnes(value: *const Value) u64 {
        const all = pattern.widthMask(value.ty.bits);
        switch (value.op) {
            .zext => return pattern.widthMask(value.operands[0].ty.bits),
            .and_ => {
                for (value.operands) |operand| {
                    if (pattern.constU64(operand)) |mask| return mask & all;
                }
                return all;
            },
            else => return all,
        }
    }

    fn widthOf(value: *const Value) Error!u16 {
        if (!loop_legality.cleanValue(value)) return error.Unsupported;
        if (!value.ty.isInt() or value.ty.bits == 0 or value.ty.bits > 64) return error.Unsupported;
        return value.ty.bits;
    }

    fn define(self: *Evaluator, value: *Value) Error!*Word {
        _ = try widthOf(value);
        const entry = try self.words.getOrPut(self.temp, value);
        if (!entry.found_existing) {
            const columns = try self.temp.alloc(u64, self.input_bits);
            entry.value_ptr.* = .{ .constant = 0, .columns = columns };
        }
        return entry.value_ptr;
    }

    pub fn wordOf(self: *Evaluator, value: *Value) Error!Word {
        if (self.words.get(value)) |word| return word;
        if (value.op != .const_int) return error.Unsupported;
        const constant = pattern.constU64(value) orelse return error.Unsupported;
        const word = try self.define(value);
        word.setConstant(constant & pattern.widthMask(value.ty.bits));
        return word.*;
    }

    fn runBlock(self: *Evaluator, block: *Block) Error!void {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            if (value.isTerminator()) continue;
            if (value.op == .const_int) continue;
            try self.runInstruction(value);
            self.executed += 1;
        }
    }

    fn runInstruction(self: *Evaluator, value: *Value) Error!void {
        const width = try widthOf(value);
        const mask = pattern.widthMask(width);
        var operands: [3]Word = undefined;
        if (value.operands.len > operands.len) return error.Unsupported;
        for (value.operands, 0..) |operand, index| {
            operands[index] = try self.wordOf(operand);
        }
        // NOTE: a map growth moves the entries but not the columns, so the copies above stay valid.
        const out = try self.define(value);

        const a = operands[0];
        const b = operands[1];
        switch (value.op) {
            .add, .sub => {
                if (!out.setSum(a, b, width, value.op == .sub)) return error.Unsupported;
            },
            .mul => try multiply(out, a, b, mask),
            .and_ => {
                if (!out.setAnd(a, b)) return error.Unsupported;
            },
            .or_ => {
                if (!out.setOr(a, b)) return error.Unsupported;
            },
            .xor => out.setXor(a, b),
            .shl, .lshr, .ashr => {
                if (!b.isConstant() or b.constant >= width) return error.Unsupported;
                const amount: u6 = @intCast(b.constant);
                if (value.op == .shl) {
                    out.setShiftLeft(a, amount, mask);
                } else {
                    out.setShiftRight(a, amount);
                    if (value.op == .ashr) out.setSignExtend(out.*, width - amount, mask);
                }
            },
            .zext, .freeze => out.set(a),
            .trunc => out.setMasked(a, mask),
            .sext => out.setSignExtend(a, value.operands[0].ty.bits, mask),
            .byteswap => {
                const unused: u6 = @intCast(64 - width);
                out.constant = @byteSwap(a.constant) >> unused;
                for (out.columns, a.columns) |*column, source| {
                    column.* = @byteSwap(source) >> unused;
                }
            },
            .select => {
                if (!out.setSelect(a.bit(0), b, operands[2])) return error.Unsupported;
            },
            .icmp => {
                const pred = switch (value.extra) {
                    .cmp => |cmp| cmp,
                    else => return error.Unsupported,
                };
                const operand_width = value.operands[0].ty.bits;
                out.setBoolean(try compare(pred, a, b, operand_width));
            },
            else => return error.Unsupported,
        }
    }

    fn multiply(out: *Word, a: Word, b: Word, mask: u64) Error!void {
        var factor = b;
        var other = a;
        if (!factor.isConstant()) {
            factor = a;
            other = b;
        }
        if (!factor.isConstant()) return error.Unsupported;
        const constant = factor.constant;
        if (other.isConstant()) {
            out.setConstant((other.constant *% constant) & mask);
            return;
        }
        if (constant == 0) {
            out.setConstant(0);
            return;
        }
        if (std.math.isPowerOfTwo(constant)) {
            out.setShiftLeft(other, @intCast(@ctz(constant)), mask);
            return;
        }
        // NOTE: a single bit times a constant, as in `(crc & 1) * polynomial`.
        if (other.varying() != 1 or other.constant & ~@as(u64, 1) != 0) return error.Unsupported;
        out.constant = if (other.constant != 0) constant else 0;
        for (out.columns, other.columns) |*column, source| {
            column.* = if (source != 0) constant else 0;
        }
    }

    fn compare(pred: ir.CmpPred, a: Word, b: Word, width: u16) Error!Bit {
        if (a.isConstant() and b.isConstant()) {
            return .{ .one = @intFromBool(compareConstants(pred, a.constant, b.constant, width)) };
        }
        if (pred == .eq or pred == .ne) {
            var result = Word.equality(a, b) orelse return error.Unsupported;
            result.one ^= @intFromBool(pred == .ne);
            return result;
        }

        var x = a;
        var limit = b;
        var ordered = pred;
        if (a.isConstant()) {
            x = b;
            limit = a;
            ordered = loop_legality.flipPred(pred);
        }
        if (!limit.isConstant()) return error.Unsupported;

        const all = pattern.widthMask(width);
        const sign: u6 = @intCast(width - 1);
        const smallest = @as(u64, 1) << sign;
        const c = limit.constant;
        var sign_test = x.bit(sign);
        const is_set = (ordered == .slt and c == 0) or (ordered == .sle and c == all) or
            (ordered == .uge and c == smallest) or (ordered == .ugt and c == smallest - 1);
        const is_clear = (ordered == .sge and c == 0) or (ordered == .sgt and c == all) or
            (ordered == .ult and c == smallest) or (ordered == .ule and c == smallest - 1);
        if (is_set) return sign_test;
        if (is_clear) {
            sign_test.one ^= 1;
            return sign_test;
        }
        return error.Unsupported;
    }

    fn compareConstants(pred: ir.CmpPred, a: u64, b: u64, width: u16) bool {
        const unused: u6 = @intCast(64 - width);
        const signed_a = @as(i64, @bitCast(a << unused));
        const signed_b = @as(i64, @bitCast(b << unused));
        return switch (pred) {
            .eq => a == b,
            .ne => a != b,
            .ult => a < b,
            .ule => a <= b,
            .ugt => a > b,
            .uge => a >= b,
            .slt => signed_a < signed_b,
            .sle => signed_a <= signed_b,
            .sgt => signed_a > signed_b,
            .sge => signed_a >= signed_b,
            else => unreachable,
        };
    }
};
