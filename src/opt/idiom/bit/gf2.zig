const std = @import("std");

pub const max_inputs = 128;

// NOTE: an affine function of the input bits over GF(2).
pub const Bit = struct {
    inputs: u128 = 0,
    one: u1 = 0,

    pub fn isConstant(self: Bit) bool {
        return self.inputs == 0;
    }

    fn eql(a: Bit, b: Bit) bool {
        return a.inputs == b.inputs and a.one == b.one;
    }

    fn xor(a: Bit, b: Bit) Bit {
        return .{ .inputs = a.inputs ^ b.inputs, .one = a.one ^ b.one };
    }

    fn majority(a: Bit, b: Bit, c: Bit) ?Bit {
        const pairs = [_][3]Bit{ .{ a, b, c }, .{ a, c, b }, .{ b, c, a } };
        for (pairs) |pair| {
            if (pair[0].inputs != pair[1].inputs) continue;
            return if (pair[0].one == pair[1].one) pair[0] else pair[2];
        }
        return null;
    }
};

// NOTE: up to 64 affine bits, stored as the constant part and the effect of each input bit.
pub const Word = struct {
    constant: u64,
    columns: []u64,

    pub fn varying(self: Word) u64 {
        var result: u64 = 0;
        for (self.columns) |column| {
            result |= column;
        }
        return result;
    }

    pub fn isConstant(self: Word) bool {
        return self.varying() == 0;
    }

    pub fn bit(self: Word, index: u6) Bit {
        var inputs: u128 = 0;
        for (self.columns, 0..) |column, input| {
            inputs |= @as(u128, (column >> index) & 1) << @intCast(input);
        }
        return .{ .inputs = inputs, .one = @truncate(self.constant >> index) };
    }

    pub fn setConstant(out: *Word, value: u64) void {
        out.constant = value;
        @memset(out.columns, 0);
    }

    // NOTE: the input takes one column for every bit up to the highest one of `ones`.
    pub fn setInput(out: *Word, first: usize, ones: u64) void {
        out.setConstant(0);
        var remaining = ones;
        while (remaining != 0) : (remaining &= remaining - 1) {
            const index = @ctz(remaining);
            out.columns[first + index] = @as(u64, 1) << @intCast(index);
        }
    }

    pub fn set(out: *Word, source: Word) void {
        out.constant = source.constant;
        @memcpy(out.columns, source.columns);
    }

    pub fn setBoolean(out: *Word, value: Bit) void {
        out.constant = value.one;
        for (out.columns, 0..) |*column, input| {
            column.* = @truncate((value.inputs >> @intCast(input)) & 1);
        }
    }

    pub fn setXor(out: *Word, a: Word, b: Word) void {
        out.constant = a.constant ^ b.constant;
        for (out.columns, a.columns, b.columns) |*column, left, right| {
            column.* = left ^ right;
        }
    }

    // NOTE: false if some bit of the result would not be affine.
    pub fn setAnd(out: *Word, a: Word, b: Word) bool {
        const a_varying = a.varying();
        const b_varying = b.varying();
        const both = a_varying & b_varying;
        var differ: u64 = 0;
        for (a.columns, b.columns) |left, right| {
            differ |= left ^ right;
        }
        if (both & differ != 0) return false;

        // NOTE: where both vary they are equal or complements, giving `a` or zero.
        const same = both & ~(a.constant ^ b.constant);
        const only_a = a_varying & ~b_varying & b.constant;
        const only_b = b_varying & ~a_varying & a.constant;
        const neither = ~(a_varying | b_varying);
        out.constant = (a.constant & b.constant & (neither | same)) | (only_a & a.constant) | (only_b & b.constant);
        for (out.columns, a.columns, b.columns) |*column, left, right| {
            column.* = (left & (same | only_a)) | (right & only_b);
        }
        return true;
    }

    pub fn setOr(out: *Word, a: Word, b: Word) bool {
        if (!out.setAnd(a, b)) return false;
        out.constant ^= a.constant ^ b.constant;
        for (out.columns, a.columns, b.columns) |*column, left, right| {
            column.* ^= left ^ right;
        }
        return true;
    }

    pub fn setSum(out: *Word, a: Word, b: Word, width: u16, subtract: bool) bool {
        var carry = Bit{ .one = @intFromBool(subtract) };
        var constant: u64 = 0;
        @memset(out.columns, 0);
        for (0..width) |position| {
            const index: u6 = @intCast(position);
            const x = a.bit(index);
            var y = b.bit(index);
            y.one ^= @intFromBool(subtract);
            const sum = x.xor(y).xor(carry);
            constant |= @as(u64, sum.one) << index;
            for (out.columns, 0..) |*column, input| {
                const set_bit: u64 = @truncate((sum.inputs >> @intCast(input)) & 1);
                column.* |= set_bit << index;
            }
            if (position + 1 == width) break;
            carry = Bit.majority(x, y, carry) orelse return false;
        }
        out.constant = constant;
        return true;
    }

    pub fn setShiftLeft(out: *Word, a: Word, amount: u6, mask: u64) void {
        out.constant = (a.constant << amount) & mask;
        for (out.columns, a.columns) |*column, source| {
            column.* = (source << amount) & mask;
        }
    }

    pub fn setShiftRight(out: *Word, a: Word, amount: u6) void {
        out.constant = a.constant >> amount;
        for (out.columns, a.columns) |*column, source| {
            column.* = source >> amount;
        }
    }

    pub fn setSignExtend(out: *Word, a: Word, from: u16, mask: u64) void {
        const sign: u6 = @intCast(from - 1);
        const high = mask & ~(@as(u64, std.math.maxInt(u64)) >> @intCast(64 - from));
        out.constant = a.constant | (if ((a.constant >> sign) & 1 != 0) high else 0);
        for (out.columns, a.columns) |*column, source| {
            column.* = source | (if ((source >> sign) & 1 != 0) high else 0);
        }
    }

    pub fn setMasked(out: *Word, a: Word, mask: u64) void {
        out.constant = a.constant & mask;
        for (out.columns, a.columns) |*column, source| {
            column.* = source & mask;
        }
    }

    // NOTE: affine only if the arms differ by a constant.
    pub fn setSelect(out: *Word, condition: Bit, if_true: Word, if_false: Word) bool {
        if (condition.isConstant()) {
            out.set(if (condition.one != 0) if_true else if_false);
            return true;
        }
        for (if_true.columns, if_false.columns) |left, right| {
            if (left != right) return false;
        }
        const difference = if_true.constant ^ if_false.constant;
        out.constant = if_false.constant ^ (if (condition.one != 0) difference else 0);
        for (out.columns, if_false.columns, 0..) |*column, source, input| {
            const depends = (condition.inputs >> @intCast(input)) & 1 != 0;
            column.* = source ^ (if (depends) difference else 0);
        }
        return true;
    }

    // NOTE: the bit that is one if the words are equal, if that is affine.
    pub fn equality(a: Word, b: Word) ?Bit {
        const varying_difference = blk: {
            var result: u64 = 0;
            for (a.columns, b.columns) |left, right| {
                result |= left ^ right;
            }
            break :blk result;
        };
        const difference = a.constant ^ b.constant;
        if (difference & ~varying_difference != 0) return .{ .one = 0 };
        if (varying_difference == 0) return .{ .one = 1 };

        var remaining = varying_difference;
        const first: u6 = @intCast(@ctz(remaining));
        const expected = a.bit(first).xor(b.bit(first));
        remaining &= remaining - 1;
        while (remaining != 0) : (remaining &= remaining - 1) {
            const index: u6 = @intCast(@ctz(remaining));
            if (!expected.eql(a.bit(index).xor(b.bit(index)))) return null;
        }
        return .{ .inputs = expected.inputs, .one = expected.one ^ 1 };
    }
};
