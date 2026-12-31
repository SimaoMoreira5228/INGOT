const std = @import("std");
const ir = @import("../../ir/mod.zig");
const known_bits = @import("../../analysis/known_bits.zig");
const conditions = @import("conditions.zig");

const Value = ir.Value;
const Rewriter = conditions.Rewriter;

const max_intervals = 8;
const max_depth = 12;
const bit_test_width = 64;

const Interval = struct {
    first: u64,
    last: u64,

    fn before(_: void, lhs: Interval, rhs: Interval) bool {
        return lhs.first < rhs.first;
    }
};

// NOTE: the unsigned values of `subject` for which a flag is set, and how many compares spell them.
pub const Set = struct {
    subject: *Value,
    intervals: [max_intervals]Interval = undefined,
    len: usize = 0,
    compares: usize = 1,

    fn add(self: *Set, interval: Interval) bool {
        if (self.len == max_intervals) return false;
        self.intervals[self.len] = interval;
        self.len += 1;
        return true;
    }

    fn normalize(self: *Set) void {
        std.mem.sort(Interval, self.intervals[0..self.len], {}, Interval.before);
        var kept: usize = 1;
        for (self.intervals[1..self.len]) |interval| {
            const previous = &self.intervals[kept - 1];
            if (interval.first <= previous.last or interval.first - previous.last == 1) {
                previous.last = @max(previous.last, interval.last);
                continue;
            }
            self.intervals[kept] = interval;
            kept += 1;
        }
        self.len = kept;
    }

    pub fn joined(self: Set, other: Set) ?Set {
        if (self.subject != other.subject) return null;
        var result = self;
        result.compares += other.compares;
        for (other.intervals[0..other.len]) |interval| {
            if (!result.add(interval)) return null;
        }
        result.normalize();
        return result;
    }

    pub fn fitsBitTest(self: Set) bool {
        return self.intervals[self.len - 1].last - self.intervals[0].first < bit_test_width;
    }

    fn isPair(self: Set) bool {
        if (self.len != 2) return false;
        const low = self.intervals[0];
        const high = self.intervals[1];
        return low.first == low.last and high.first == high.last and @popCount(low.first ^ high.first) == 1;
    }
};

// NOTE: flags whose compare no longer spells their set, such as bit tests.
pub const Known = std.AutoHashMapUnmanaged(*Value, Set);

fn single(subject: *Value, first: u64, last: u64) Set {
    var set = Set{ .subject = subject };
    _ = set.add(.{ .first = first, .last = last });
    return set;
}

fn ofCompare(value: *const Value) ?Set {
    const limit = conditions.comparedConstant(value) orelse return null;
    const tested = value.operands[0];
    const mask = known_bits.widthMask(tested.ty.bits);
    if (value.extra.cmp == .ule and tested.op == .sub) {
        const first = known_bits.constantOf(tested.operands[1]) orelse return null;
        if (limit > mask - first) return null;
        return single(tested.operands[0], first, first + limit);
    }
    if (value.extra.cmp != .eq) return null;

    if (tested.op == .and_) {
        const kept = known_bits.constantOf(tested.operands[1]) orelse return single(tested, limit, limit);
        const dropped = ~kept & mask;
        if (@popCount(dropped) != 1 or limit & dropped != 0) return single(tested, limit, limit);
        var set = single(tested.operands[0], limit, limit);
        _ = set.add(.{ .first = limit | dropped, .last = limit | dropped });
        set.compares = 2;
        return set;
    }
    return single(tested, limit, limit);
}

fn ofBounds(value: *const Value) ?Set {
    const first = conditions.boundOf(value.operands[0]) orelse return null;
    const second = conditions.boundOf(value.operands[1]) orelse return null;
    if (first.subject != second.subject or first.signed != second.signed or first.lower == second.lower) return null;
    const low = if (first.lower) first else second;
    const high = if (first.lower) second else first;
    // NOTE: a signed range is one unsigned interval only if both of its ends have the same sign.
    const sign_bit = (known_bits.widthMask(low.subject.ty.bits) >> 1) + 1;
    if (low.limit > high.limit or (low.signed and (low.limit ^ high.limit) & sign_bit != 0)) return null;
    var set = single(low.subject, low.limit, high.limit);
    set.compares = 2;
    return set;
}

// NOTE: null unless the value is 0 or 1 and is 1 exactly on a known set.
pub fn decode(known: *const Known, value: *Value, depth: u32) ?Set {
    if (known.get(value)) |set| return set;
    if (depth == max_depth or !value.ty.isInt() or value.secret or value.frame_state.len != 0) return null;
    return switch (value.op) {
        .icmp => ofCompare(value),
        .zext, .trunc => decode(known, value.operands[0], depth + 1),
        .select => {
            if (known_bits.constantOf(value.operands[1]) != 1) return null;
            const taken = decode(known, value.operands[0], depth + 1) orelse return null;
            if (known_bits.constantOf(value.operands[2]) == 0) return taken;
            const other = decode(known, value.operands[2], depth + 1) orelse return null;
            return taken.joined(other);
        },
        .or_ => {
            const lhs = decode(known, value.operands[0], depth + 1) orelse return null;
            const rhs = decode(known, value.operands[1], depth + 1) orelse return null;
            return lhs.joined(rhs);
        },
        .and_ => if (value.ty.bits == 1) ofBounds(value) else null,
        else => null,
    };
}

fn bitTest(rewriter: Rewriter, ty: *const ir.Type, set: Set) !*Value {
    const context = rewriter.func.module.ctx;
    const subject = set.subject;
    const first = set.intervals[0].first;
    const span = set.intervals[set.len - 1].last - first;

    var members: u64 = 0;
    for (set.intervals[0..set.len]) |interval| {
        var number = interval.first;
        while (number <= interval.last) : (number += 1) {
            members |= @as(u64, 1) << @intCast(number - first);
            if (number == std.math.maxInt(u64)) break;
        }
    }

    const base = try rewriter.constant(subject.ty, first);
    const index = try rewriter.emit(.sub, subject.ty, &.{ subject, base }, .none);
    const limit = try rewriter.constant(subject.ty, span);
    const inside = try rewriter.compare(.ule, ty, index, limit);

    const word = context.typeInt(if (span < 32) 32 else 64) catch return error.OutOfMemory;
    var amount = index;
    if (subject.ty.bits < word.bits) amount = try rewriter.emit(.zext, word, &.{index}, .none);
    if (subject.ty.bits > word.bits) amount = try rewriter.emit(.trunc, word, &.{index}, .none);
    // NOTE: the shift is evaluated outside the range too, where the amount must stay below the width.
    const wrap = try rewriter.constant(word, word.bits - 1);
    const bounded = try rewriter.emit(.and_, word, &.{ amount, wrap }, .none);
    const table = try rewriter.constant(word, members);
    const shifted = try rewriter.emit(.lshr, word, &.{ table, bounded }, .none);
    const one = try rewriter.constant(word, 1);
    const bit = try rewriter.emit(.and_, word, &.{ shifted, one }, .none);
    const zero = try rewriter.constant(word, 0);
    const member = try rewriter.compare(.ne, ty, bit, zero);
    return rewriter.emit(.and_, ty, &.{ inside, member }, .none);
}

// NOTE: null when the compares that spell the set are no worse than what would replace them.
pub fn membership(rewriter: Rewriter, known: *Known, temp: std.mem.Allocator, ty: *const ir.Type, set: Set) !?*Value {
    const subject = set.subject;
    const first = set.intervals[0];
    if (set.compares < 2 or subject.ty.bits < 8 or subject.ty.bits > 64) return null;

    if (set.len == 1) {
        if (first.first == first.last) return null;
        const base = try rewriter.constant(subject.ty, first.first);
        const distance = try rewriter.emit(.sub, subject.ty, &.{ subject, base }, .none);
        const span = try rewriter.constant(subject.ty, first.last - first.first);
        return try rewriter.compare(.ule, ty, distance, span);
    }

    if (set.isPair()) {
        const other = set.intervals[1].first;
        const kept = try rewriter.constant(subject.ty, ~(first.first ^ other));
        const masked = try rewriter.emit(.and_, subject.ty, &.{ subject, kept }, .none);
        const expected = try rewriter.constant(subject.ty, first.first & other);
        return try rewriter.compare(.eq, ty, masked, expected);
    }

    if (set.compares < 3 or !set.fitsBitTest()) return null;
    const result = try bitTest(rewriter, ty, set);
    try known.put(temp, result, set);
    return result;
}
