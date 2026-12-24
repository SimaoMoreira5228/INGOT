const std = @import("std");
const ir = @import("../ir/mod.zig");
const edit = @import("../ir/edit.zig");

const Value = ir.Value;
const Type = ir.Type;
const Allocator = std.mem.Allocator;

pub const Range = struct {
    lo: u64,
    hi: u64,
    width: u16,

    pub fn full(width: u16) Range {
        return .{ .lo = 0, .hi = maxValue(width), .width = width };
    }

    pub fn singleton(value: u64, width: u16) Range {
        return .{ .lo = value, .hi = value, .width = width };
    }

    pub fn intersection(a: Range, b: Range) ?Range {
        if (a.width != b.width) return null;
        const lo = @max(a.lo, b.lo);
        const hi = @min(a.hi, b.hi);
        if (lo > hi) return null;
        return .{ .lo = lo, .hi = hi, .width = a.width };
    }

    pub fn merge(a: Range, b: Range) ?Range {
        if (a.width != b.width) return null;
        return .{ .lo = @min(a.lo, b.lo), .hi = @max(a.hi, b.hi), .width = a.width };
    }

    pub fn isNarrowerThan(self: Range, other: Range) bool {
        if (self.width != other.width) return false;
        return self.lo >= other.lo and self.hi <= other.hi and (self.lo > other.lo or self.hi < other.hi);
    }
};

pub fn maxValue(width: u16) u64 {
    if (width >= 64) return std.math.maxInt(u64);
    return (@as(u64, 1) << @intCast(width)) - 1;
}

pub fn fullForType(ty: *const Type) ?Range {
    if (!ty.isInt()) return null;
    if (ty.bits == 0 or ty.bits > 64) return null;
    return Range.full(ty.bits);
}

const Refined = struct {
    left: Range,
    right: Range,
};

pub fn refineCmp(pred: ir.CmpPred, is_true: bool, left: Range, right: Range) Refined {
    const unchanged = Refined{ .left = left, .right = right };
    if (left.width != right.width) return unchanged;
    var effective = pred;
    switch (effective) {
        .slt, .sle, .sgt, .sge => {
            const sign_bit: u64 = @as(u64, 1) << @intCast(left.width - 1);
            const both_nonneg = left.hi < sign_bit and right.hi < sign_bit;
            const both_neg = left.lo >= sign_bit and right.lo >= sign_bit;
            if (!both_nonneg and !both_neg) return unchanged;
            effective = switch (effective) {
                .slt => .ult,
                .sle => .ule,
                .sgt => .ugt,
                .sge => .uge,
                else => unreachable,
            };
        },
        .eq, .ne, .ult, .ule, .ugt, .uge => {},
        else => return unchanged,
    }
    if (!is_true) {
        effective = switch (effective) {
            .eq => .ne,
            .ne => .eq,
            .ult => .uge,
            .uge => .ult,
            .ule => .ugt,
            .ugt => .ule,
            else => return unchanged,
        };
    }

    switch (effective) {
        .eq => {
            const left_lo = @max(left.lo, right.lo);
            const left_hi = @min(left.hi, right.hi);
            if (left_lo > left_hi) return unchanged;
            return .{
                .left = .{ .lo = left_lo, .hi = left_hi, .width = left.width },
                .right = .{ .lo = left_lo, .hi = left_hi, .width = right.width },
            };
        },
        .ne => {
            var new_left = left;
            var new_right = right;
            if (right.lo == right.hi) {
                const excluded = right.lo;
                if (left.lo == excluded and left.hi == excluded) return unchanged;
                if (left.lo == excluded) {
                    new_left.lo += 1;
                } else if (left.hi == excluded) {
                    new_left.hi -= 1;
                }
            }
            if (left.lo == left.hi) {
                const excluded = left.lo;
                if (right.lo == excluded and right.hi == excluded) return unchanged;
                if (right.lo == excluded) {
                    new_right.lo += 1;
                } else if (right.hi == excluded) {
                    new_right.hi -= 1;
                }
            }
            return .{ .left = new_left, .right = new_right };
        },
        .ult => return refineLess(left, right),
        .ule => return refineLessEqual(left, right),
        .ugt => {
            const swapped = refineLess(right, left);
            return .{ .left = swapped.right, .right = swapped.left };
        },
        .uge => {
            const swapped = refineLessEqual(right, left);
            return .{ .left = swapped.right, .right = swapped.left };
        },
        else => return unchanged,
    }
}

fn refineLess(left: Range, right: Range) Refined {
    const unchanged = Refined{ .left = left, .right = right };
    var new_left = left;
    var new_right = right;
    if (right.hi > 0) {
        const cap = right.hi - 1;
        if (cap < new_left.hi) new_left.hi = cap;
    }
    if (new_left.lo > new_left.hi) return unchanged;
    const max_value = maxValue(left.width);
    if (left.lo < max_value) {
        const floor = left.lo + 1;
        if (floor > new_right.lo) new_right.lo = floor;
    }
    if (new_right.lo > new_right.hi) return unchanged;
    return .{ .left = new_left, .right = new_right };
}

fn refineLessEqual(left: Range, right: Range) Refined {
    const unchanged = Refined{ .left = left, .right = right };
    var new_left = left;
    var new_right = right;
    if (right.hi < new_left.hi) new_left.hi = right.hi;
    if (left.lo > new_right.lo) new_right.lo = left.lo;
    if (new_left.lo > new_left.hi or new_right.lo > new_right.hi) return unchanged;
    return .{ .left = new_left, .right = new_right };
}

pub const Analysis = struct {
    allocator: Allocator,
    ranges: []?Range,

    pub fn rangeOf(self: *const Analysis, value: *const Value) ?Range {
        if (value.id >= self.ranges.len) return null;
        return self.ranges[value.id];
    }

    pub fn deinit(self: *Analysis) void {
        self.allocator.free(self.ranges);
    }
};

const max_iterations: usize = 32;

pub fn analyze(allocator: Allocator, func: *ir.Function) !Analysis {
    const count: usize = func.next_value_id;
    const ranges = try allocator.alloc(?Range, count);
    errdefer allocator.free(ranges);
    @memset(ranges, null);

    for (func.values.items) |value| {
        if (value.id >= count) continue;
        if (fullForType(value.ty)) |full| ranges[value.id] = full;
    }
    for (func.params.items) |param| {
        if (param.id >= count) continue;
        if (fullForType(param.ty)) |full| ranges[param.id] = full;
    }
    for (func.blocks.items) |block| {
        for (block.params.items) |param| {
            if (param.id >= count) continue;
            if (fullForType(param.ty)) |full| ranges[param.id] = full;
        }
    }

    try edit.rebuildPreds(func);

    var iteration: usize = 0;
    while (iteration < max_iterations) : (iteration += 1) {
        var changed = false;
        for (func.blocks.items) |block| {
            for (block.params.items, 0..) |param, index| {
                if (fullForType(param.ty)) |full| {
                    if (mergeBlockParam(func, block, index, full, ranges)) |incoming| {
                        if (narrowRange(param, incoming, ranges)) changed = true;
                    }
                }
            }
            var cur = block.first;
            while (cur) |value| : (cur = value.next) {
                if (!value.ty.isInt() or value.ty.bits == 0 or value.ty.bits > 64) continue;
                const computed = evaluate(value, ranges);
                if (computed) |candidate| {
                    if (narrowRange(value, candidate, ranges)) changed = true;
                }
            }
        }
        if (!changed) break;
    }

    return .{ .allocator = allocator, .ranges = ranges };
}

fn narrowRange(value: *const Value, candidate: Range, ranges: []?Range) bool {
    if (value.id >= ranges.len) return false;
    const old = ranges[value.id];
    if (old) |existing| {
        if (existing.width != candidate.width) return false;
        if (existing.lo == candidate.lo and existing.hi == candidate.hi) return false;
        const combined = existing.intersection(candidate) orelse return false;
        if (combined.lo == existing.lo and combined.hi == existing.hi) return false;
        ranges[value.id] = combined;
        return true;
    }
    ranges[value.id] = candidate;
    return true;
}

fn mergeBlockParam(func: *ir.Function, block: *const ir.Block, index: usize, full: Range, ranges: []const ?Range) ?Range {
    if (block.params.items.len <= index) return null;
    if (block.id == (func.entry orelse return null).id) return null;
    if (block.preds.items.len == 0) return null;
    var merged: ?Range = null;
    var found = false;
    for (block.preds.items) |pred| {
        const term = pred.block.last orelse return null;
        const edge = func.edgePtr(term, pred.edge) orelse return null;
        if (edge.block != block) return null;
        if (index >= edge.args.len) return null;
        const arg = edge.args[index] orelse return null;
        if (!arg.ty.isInt() or arg.ty.bits != full.width) return null;
        const arg_range = valueRange(arg, ranges) orelse full;
        merged = if (merged) |current| current.merge(arg_range) orelse full else arg_range;
        found = true;
    }
    if (!found) return null;
    return merged;
}

fn valueRange(value: *const Value, ranges: []const ?Range) ?Range {
    const full = fullForType(value.ty) orelse return null;
    if (value.id >= ranges.len) return full;
    return ranges[value.id] orelse full;
}

fn operandRange(value: *const Value, ranges: []const ?Range) ?Range {
    return valueRange(value, ranges);
}

fn evaluate(value: *const Value, ranges: []const ?Range) ?Range {
    const full = fullForType(value.ty) orelse return null;
    return switch (value.op) {
        .const_int => blk: {
            const bytes = switch (value.extra) {
                .int_const => |data| data,
                else => break :blk full,
            };
            const raw = ir.intConstToU64(bytes) orelse break :blk full;
            const masked = raw & full.hi;
            break :blk Range.singleton(masked, full.width);
        },
        .add => blk: {
            const left = if (value.operands.len == 2) operandRange(value.operands[0], ranges) orelse break :blk full else break :blk full;
            const right = operandRange(value.operands[1], ranges) orelse break :blk full;
            const lo: u128 = @as(u128, left.lo) + @as(u128, right.lo);
            const hi: u128 = @as(u128, left.hi) + @as(u128, right.hi);
            if (hi > full.hi or lo > full.hi) break :blk full;
            break :blk .{ .lo = @intCast(lo), .hi = @intCast(hi), .width = full.width };
        },
        .sub => blk: {
            if (value.operands.len != 2) break :blk full;
            const left = operandRange(value.operands[0], ranges) orelse break :blk full;
            const right = operandRange(value.operands[1], ranges) orelse break :blk full;
            if (left.lo < right.hi) break :blk full;
            break :blk .{ .lo = left.lo - right.hi, .hi = left.hi - right.lo, .width = full.width };
        },
        .mul => blk: {
            if (value.operands.len != 2) break :blk full;
            const left = operandRange(value.operands[0], ranges) orelse break :blk full;
            const right = operandRange(value.operands[1], ranges) orelse break :blk full;
            if (left.hi == 0 or right.hi == 0) break :blk Range.singleton(0, full.width);
            const lo: u128 = @as(u128, left.lo) * @as(u128, right.lo);
            const hi: u128 = @as(u128, left.hi) * @as(u128, right.hi);
            if (hi > full.hi) break :blk full;
            break :blk .{ .lo = @intCast(lo), .hi = @intCast(hi), .width = full.width };
        },
        .and_ => blk: {
            if (value.operands.len != 2) break :blk full;
            const left = operandRange(value.operands[0], ranges) orelse break :blk full;
            const right = operandRange(value.operands[1], ranges) orelse break :blk full;
            if (left.lo == left.hi and right.lo == right.hi) {
                break :blk Range.singleton(left.lo & right.lo, full.width);
            }
            if (left.lo == left.hi) break :blk andConstant(left.lo, right, full);
            if (right.lo == right.hi) break :blk andConstant(right.lo, left, full);
            break :blk full;
        },
        .or_ => blk: {
            if (value.operands.len != 2) break :blk full;
            const left = operandRange(value.operands[0], ranges) orelse break :blk full;
            const right = operandRange(value.operands[1], ranges) orelse break :blk full;
            if (left.lo == left.hi and right.lo == right.hi) {
                break :blk Range.singleton(left.lo | right.lo, full.width);
            }
            if (left.lo == 0 and left.hi == 0) break :blk right;
            if (right.lo == 0 and right.hi == 0) break :blk left;
            if (left.lo == left.hi) break :blk orConstant(left.lo, right, full);
            if (right.lo == right.hi) break :blk orConstant(right.lo, left, full);
            break :blk full;
        },
        .xor => blk: {
            if (value.operands.len != 2) break :blk full;
            const left = operandRange(value.operands[0], ranges) orelse break :blk full;
            const right = operandRange(value.operands[1], ranges) orelse break :blk full;
            if (left.lo == left.hi and right.lo == right.hi) {
                break :blk Range.singleton(left.lo ^ right.lo, full.width);
            }
            if (left.lo == 0 and left.hi == 0) break :blk right;
            if (right.lo == 0 and right.hi == 0) break :blk left;
            break :blk full;
        },
        .shl, .lshr, .ashr => blk: {
            if (value.operands.len != 2) break :blk full;
            const left = operandRange(value.operands[0], ranges) orelse break :blk full;
            const shift = operandRange(value.operands[1], ranges) orelse break :blk full;
            if (shift.lo != shift.hi or shift.lo >= full.width) break :blk full;
            const amount: u6 = @intCast(shift.lo);
            switch (value.op) {
                .shl => {
                    const max_shift = @as(u64, full.hi) >> amount;
                    if (left.hi > max_shift) break :blk full;
                    break :blk .{
                        .lo = left.lo << amount,
                        .hi = left.hi << amount,
                        .width = full.width,
                    };
                },
                .lshr => break :blk .{
                    .lo = left.lo >> amount,
                    .hi = left.hi >> amount,
                    .width = full.width,
                },
                .ashr => {
                    const sign_bit: u64 = @as(u64, 1) << @intCast(full.width - 1);
                    if (left.hi >= sign_bit) break :blk full;
                    break :blk .{
                        .lo = left.lo >> amount,
                        .hi = left.hi >> amount,
                        .width = full.width,
                    };
                },
                else => unreachable,
            }
        },
        .select => blk: {
            if (value.operands.len != 3) break :blk full;
            const if_true = operandRange(value.operands[1], ranges) orelse break :blk full;
            const if_false = operandRange(value.operands[2], ranges) orelse break :blk full;
            break :blk if_true.merge(if_false) orelse full;
        },
        .freeze => blk: {
            if (value.operands.len != 1) break :blk full;
            break :blk operandRange(value.operands[0], ranges) orelse full;
        },
        .zext => blk: {
            if (value.operands.len != 1) break :blk full;
            const source = operandRange(value.operands[0], ranges) orelse break :blk full;
            if (value.ty.bits < value.operands[0].ty.bits) break :blk full;
            break :blk .{ .lo = source.lo & full.hi, .hi = source.hi & full.hi, .width = full.width };
        },
        .trunc => blk: {
            if (value.operands.len != 1) break :blk full;
            const source = operandRange(value.operands[0], ranges) orelse break :blk full;
            if (source.hi <= full.hi) {
                break :blk .{ .lo = source.lo & full.hi, .hi = source.hi, .width = full.width };
            }
            break :blk full;
        },
        .sext => blk: {
            if (value.operands.len != 1) break :blk full;
            const source_ty = value.operands[0].ty;
            if (!source_ty.isInt() or source_ty.bits == 0 or source_ty.bits > 64) break :blk full;
            const source = operandRange(value.operands[0], ranges) orelse break :blk full;
            const sign_bit: u64 = @as(u64, 1) << @intCast(source_ty.bits - 1);
            if (source.hi < sign_bit) {
                break :blk .{ .lo = source.lo, .hi = source.hi, .width = full.width };
            }
            break :blk full;
        },
        .bitcast => blk: {
            if (value.operands.len != 1) break :blk full;
            if (value.ty.totalBits() != value.operands[0].ty.totalBits()) break :blk full;
            const source = operandRange(value.operands[0], ranges) orelse break :blk full;
            break :blk .{ .lo = source.lo & full.hi, .hi = source.hi & full.hi, .width = full.width };
        },
        .icmp, .fcmp => full,
        else => full,
    };
}

fn andConstant(mask: u64, other: Range, full: Range) Range {
    if (mask == 0) return Range.singleton(0, full.width);
    if (mask == full.hi) return other;
    const hi = @min(mask, other.hi);
    return .{ .lo = 0, .hi = hi, .width = full.width };
}

fn orConstant(mask: u64, other: Range, full: Range) Range {
    if (mask == 0) return other;
    if (mask == full.hi) return Range.singleton(full.hi, full.width);
    const lo = @max(mask, other.lo);
    return .{ .lo = lo, .hi = full.hi, .width = full.width };
}
