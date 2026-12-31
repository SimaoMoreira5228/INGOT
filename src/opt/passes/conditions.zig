const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");
const known_bits = @import("../../analysis/known_bits.zig");
const branch_join = @import("branch_join.zig");
const value_sets = @import("value_sets.zig");
const masked_tests = @import("masked_tests.zig");

const Value = ir.Value;
const Function = ir.Function;
const Block = ir.Block;
const max_depth = 6;

pub const Bound = struct {
    subject: *Value,
    signed: bool,
    lower: bool,
    limit: u64,
};

pub const Rewriter = struct {
    func: *Function,
    block: *Block,
    before: *Value,

    pub fn emit(self: Rewriter, op: ir.Op, ty: *const ir.Type, operands: []const *Value, extra: ir.Extra) !*Value {
        const value = try self.func.newValue(op, ty, operands, .{}, extra);
        value.source_loc = self.before.source_loc;
        edit.insertBefore(self.block, self.before, value);
        return value;
    }

    pub fn constant(self: Rewriter, ty: *const ir.Type, number: u64) !*Value {
        const bytes = try self.func.module.ctx.alloc.alloc(u8, (ty.bits + 7) / 8);
        var full: [8]u8 = undefined;
        std.mem.writeInt(u64, &full, number & known_bits.widthMask(ty.bits), .little);
        @memcpy(bytes, full[0..bytes.len]);
        return self.emit(.const_int, ty, &.{}, .{ .int_const = bytes });
    }

    pub fn compare(self: Rewriter, predicate: ir.CmpPred, ty: *const ir.Type, lhs: *Value, rhs: *Value) !*Value {
        return self.emit(.icmp, ty, &.{ lhs, rhs }, .{ .cmp = predicate });
    }

    // NOTE: the `i1` that is set exactly when a value holding only 0 or 1 is 1.
    fn flagOf(self: Rewriter, value: *Value, depth: u32) !?*Value {
        if (!value.ty.isInt() or depth == max_depth or !holdsFlag(value, depth)) return null;
        if (value.ty.bits == 1) return value;
        return switch (value.op) {
            .zext, .trunc => self.flagOf(value.operands[0], depth + 1),
            .select => value.operands[0],
            .and_, .or_ => {
                const lhs = (try self.flagOf(value.operands[0], depth + 1)).?;
                const rhs = (try self.flagOf(value.operands[1], depth + 1)).?;
                return try self.emit(value.op, lhs.ty, &.{ lhs, rhs }, .none);
            },
            else => null,
        };
    }
};

fn holdsFlag(value: *const Value, depth: u32) bool {
    if (!value.ty.isInt() or depth == max_depth or value.secret or value.frame_state.len != 0) return false;
    if (value.ty.bits == 1) return true;
    return switch (value.op) {
        .zext, .trunc => holdsFlag(value.operands[0], depth + 1),
        .select => known_bits.constantOf(value.operands[1]) == 1 and known_bits.constantOf(value.operands[2]) == 0,
        .and_, .or_ => holdsFlag(value.operands[0], depth + 1) and holdsFlag(value.operands[1], depth + 1),
        else => false,
    };
}

fn signedValue(bits: u16, number: u64) i64 {
    const shift: u6 = @intCast(64 - bits);
    return @as(i64, @bitCast(number << shift)) >> shift;
}

fn atMost(signed: bool, bits: u16, lhs: u64, rhs: u64) bool {
    if (signed) return signedValue(bits, lhs) <= signedValue(bits, rhs);
    return lhs <= rhs;
}

pub fn comparedConstant(value: *const Value) ?u64 {
    if (value.op != .icmp or value.extra != .cmp or value.ty.isVector() or value.secret) return null;
    const subject = value.operands[0];
    if (!subject.ty.isInt() or subject.ty.bits < 2 or subject.ty.bits > 64) return null;
    return known_bits.constantOf(value.operands[1]);
}

// NOTE: the inclusive bound a compare with a constant puts on its subject.
pub fn boundOf(value: *const Value) ?Bound {
    const limit = comparedConstant(value) orelse return null;
    const subject = value.operands[0];
    const mask = known_bits.widthMask(subject.ty.bits);
    const sign_bit = (mask >> 1) + 1;
    const predicate = value.extra.cmp;
    const signed = switch (predicate) {
        .slt, .sle, .sgt, .sge => true,
        .ult, .ule, .ugt, .uge => false,
        else => return null,
    };
    const lower = switch (predicate) {
        .sgt, .sge, .ugt, .uge => true,
        else => false,
    };
    const strict = switch (predicate) {
        .slt, .ult, .sgt, .ugt => true,
        else => false,
    };
    var inclusive = limit;
    if (strict) {
        const extreme: u64 = if (lower)
            (if (signed) sign_bit - 1 else mask)
        else
            (if (signed) sign_bit else 0);
        if (limit == extreme) return null;
        inclusive = (if (lower) limit +% 1 else limit -% 1) & mask;
    }
    return .{ .subject = subject, .signed = signed, .lower = lower, .limit = inclusive };
}

// NOTE: two bounds on one value are one unsigned compare of its distance from the lower bound.
fn joinedRange(rewriter: Rewriter, ty: *const ir.Type, lhs: *Value, rhs: *Value, inside: bool) !?*Value {
    const first = boundOf(lhs) orelse return null;
    const second = boundOf(rhs) orelse return null;
    if (first.subject != second.subject or first.signed != second.signed or first.lower == second.lower) return null;

    var low = if (first.lower) first else second;
    var high = if (first.lower) second else first;
    const bits = low.subject.ty.bits;
    const mask = known_bits.widthMask(bits);
    if (!inside) {
        // NOTE: `below || above` holds outside the range between the two, so bound that range instead.
        const above = low.limit;
        const below = high.limit;
        const sign_bit = (mask >> 1) + 1;
        const smallest: u64 = if (first.signed) sign_bit else 0;
        const largest: u64 = if (first.signed) sign_bit - 1 else mask;
        // NOTE: a side that always holds leaves no range outside, and stepping past it would wrap.
        if (below == largest or above == smallest) return null;
        low.limit = (below +% 1) & mask;
        high.limit = (above -% 1) & mask;
    }
    if (!atMost(first.signed, bits, low.limit, high.limit)) return null;

    const subject = low.subject;
    const base = try rewriter.constant(subject.ty, low.limit);
    const distance = try rewriter.emit(.sub, subject.ty, &.{ subject, base }, .none);
    const span = try rewriter.constant(subject.ty, high.limit -% low.limit);
    return try rewriter.compare(if (inside) .ule else .ugt, ty, distance, span);
}

// NOTE: two excluded constants one bit apart are one compare with that bit masked off.
fn joinedPair(rewriter: Rewriter, join: *Value) !?*Value {
    const wanted: ir.CmpPred = .ne;
    const first = join.operands[0];
    const second = join.operands[1];
    const lhs = comparedConstant(first) orelse return null;
    const rhs = comparedConstant(second) orelse return null;
    if (first.extra.cmp != wanted or second.extra.cmp != wanted) return null;
    if (first.operands[0] != second.operands[0] or @popCount(lhs ^ rhs) != 1) return null;

    const subject = first.operands[0];
    const kept = try rewriter.constant(subject.ty, ~(lhs ^ rhs));
    const masked = try rewriter.emit(.and_, subject.ty, &.{ subject, kept }, .none);
    const expected = try rewriter.constant(subject.ty, lhs & rhs);
    return try rewriter.compare(wanted, join.ty, masked, expected);
}

const Sets = struct {
    temp: std.mem.Allocator,
    known: value_sets.Known = .empty,
};

// NOTE: a select of flags is how a short circuit looks once its branches are gone.
fn joinedSelect(rewriter: Rewriter, sets: *Sets, value: *Value) !?*Value {
    const taken = value.operands[1];
    const other = value.operands[2];
    const bool_ty = value.operands[0].ty;

    var flag: ?*Value = null;
    if (known_bits.constantOf(taken) == 1 and known_bits.constantOf(other) == null) {
        const set = value_sets.decode(&sets.known, value, 0) orelse return null;
        flag = try value_sets.membership(rewriter, &sets.known, sets.temp, bool_ty, set);
    } else if (known_bits.constantOf(other) == 0 and known_bits.constantOf(taken) == null) {
        if (taken.op != .zext or taken.operands[0].ty.bits != 1) return null;
        flag = try joinedRange(rewriter, bool_ty, value.operands[0], taken.operands[0], true) orelse
            try masked_tests.joinedFields(rewriter, bool_ty, value.operands[0], taken.operands[0], true);
    }
    const joined = flag orelse return null;
    return try rewriter.emit(.zext, value.ty, &.{joined}, .none);
}

fn simplified(rewriter: Rewriter, sets: *Sets, value: *Value) !?*Value {
    if (value.secret or value.frame_state.len != 0 or value.ty.isVector()) return null;
    if (value.op == .icmp and value.extra == .cmp and value.extra.cmp == .ne) {
        if (known_bits.constantOf(value.operands[1]) != 0) return null;
        const tested = value.operands[0];
        if (!tested.ty.isInt() or tested.ty.bits == 1) return null;
        return try rewriter.flagOf(tested, 0);
    }
    if (!value.ty.isInt()) return null;
    if (value.op == .select and value.ty.bits > 1) return try joinedSelect(rewriter, sets, value);
    if (value.ty.bits != 1) return null;

    const lhs = if (value.op == .and_ or value.op == .or_) value.operands[0] else return null;
    const rhs = value.operands[1];
    if (value.op == .and_) {
        if (try joinedRange(rewriter, value.ty, lhs, rhs, true)) |range| return range;
        if (try masked_tests.joinedFields(rewriter, value.ty, lhs, rhs, true)) |fields| return fields;
        return try joinedPair(rewriter, value);
    }
    if (value_sets.decode(&sets.known, value, 0)) |set| {
        if (try value_sets.membership(rewriter, &sets.known, sets.temp, value.ty, set)) |member| return member;
    }
    if (try joinedRange(rewriter, value.ty, lhs, rhs, false)) |range| return range;
    return try masked_tests.joinedFields(rewriter, value.ty, lhs, rhs, false);
}

pub fn simplifyConditions(temp: std.mem.Allocator, func: *Function) !bool {
    if (func.entry == null) return false;

    var replacements: ir.Forwarding = .{};
    var sets = Sets{ .temp = temp };
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            replacements.resolveSlots(value.operands);
            const rewriter = Rewriter{ .func = func, .block = block, .before = value };
            const replacement = try simplified(rewriter, &sets, value) orelse continue;
            try replacements.put(temp, value, replacement);
        }
    }
    if (replacements.count == 0) return branch_join.joinBranches(temp, func);

    replacements.apply(func);
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| {
            current = value.next;
            if (replacements.contains(value)) edit.removeInstruction(block, value);
        }
    }
    edit.compactValues(func);
    _ = try branch_join.joinBranches(temp, func);
    return true;
}
