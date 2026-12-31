const std = @import("std");
const ir = @import("../../ir/mod.zig");
const known_bits = @import("../../analysis/known_bits.zig");
const conditions = @import("conditions.zig");

const Value = ir.Value;
const Rewriter = conditions.Rewriter;

const max_depth = 6;

// NOTE: `source & mask == expected`, over the bits of the source.
const Test = struct {
    source: *Value,
    mask: u64,
    expected: u64,

    fn of(compare: *const Value, predicate: ir.CmpPred) ?Test {
        const limit = conditions.comparedConstant(compare) orelse return null;
        if (compare.extra.cmp != predicate) return null;

        var current = compare.operands[0];
        var mask = known_bits.widthMask(current.ty.bits);
        var expected = limit;
        for (0..max_depth) |_| {
            if (current.secret or current.frame_state.len != 0) return null;
            const inner = switch (current.op) {
                .zext, .trunc => current.operands[0],
                .and_ => blk: {
                    mask &= known_bits.constantOf(current.operands[1]) orelse break;
                    break :blk current.operands[0];
                },
                .lshr => blk: {
                    const amount = known_bits.constantOf(current.operands[1]) orelse break;
                    if (amount >= current.ty.bits) return null;
                    const width = known_bits.widthMask(current.ty.bits);
                    if (expected > width >> @intCast(amount)) return null;
                    mask = (mask << @intCast(amount)) & width;
                    expected <<= @intCast(amount);
                    break :blk current.operands[0];
                },
                else => break,
            };
            if (!inner.ty.isInt() or inner.ty.bits > 64) return null;
            mask &= known_bits.widthMask(inner.ty.bits);
            current = inner;
        }
        if (expected & ~mask != 0) return null;
        return .{ .source = current, .mask = mask, .expected = expected };
    }

    fn joined(self: Test, other: Test) ?Test {
        if (self.source != other.source) return null;
        if ((self.expected ^ other.expected) & self.mask & other.mask != 0) return null;
        return .{ .source = self.source, .mask = self.mask | other.mask, .expected = self.expected | other.expected };
    }
};

pub fn joinable(first: *const Value, second: *const Value, predicate: ir.CmpPred) bool {
    const lhs = Test.of(first, predicate) orelse return false;
    const rhs = Test.of(second, predicate) orelse return false;
    return lhs.joined(rhs) != null;
}

// NOTE: all of several fields match, or one of them does not.
pub fn joinedFields(rewriter: Rewriter, ty: *const ir.Type, first: *Value, second: *Value, inside: bool) !?*Value {
    const predicate: ir.CmpPred = if (inside) .eq else .ne;
    const lhs = Test.of(first, predicate) orelse return null;
    const rhs = Test.of(second, predicate) orelse return null;
    const both = lhs.joined(rhs) orelse return null;

    const source = both.source;
    var subject = source;
    if (both.mask != known_bits.widthMask(source.ty.bits)) {
        const mask = try rewriter.constant(source.ty, both.mask);
        subject = try rewriter.emit(.and_, source.ty, &.{ source, mask }, .none);
    }
    const expected = try rewriter.constant(source.ty, both.expected);
    return try rewriter.compare(predicate, ty, subject, expected);
}
