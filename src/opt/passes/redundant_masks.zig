const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");
const known_bits = @import("../../analysis/known_bits.zig");
const demanded_bits = @import("../../analysis/demanded_bits.zig");

const Value = ir.Value;
const Function = ir.Function;
const Replacements = ir.Forwarding;

fn maskedOperand(func: *Function, value: *Value) ?*Value {
    if (value.op != .and_ or !value.ty.isInt() or value.ty.bits > 64) return null;
    for (0..2) |side| {
        const kept = known_bits.constantOf(value.operands[side]) orelse continue;
        const source = value.operands[1 - side];
        const cleared = known_bits.widthMask(value.ty.bits) & ~kept;
        if (cleared & ~known_bits.knownZeros(func, source) == 0) return source;
    }
    return null;
}

fn reextendedOperand(func: *Function, value: *Value) ?*Value {
    if (value.op != .zext or value.operands[0].op != .trunc) return null;
    const narrow = value.operands[0];
    const source = narrow.operands[0];
    if (!source.ty.eql(value.ty) or !value.ty.isInt() or value.ty.bits > 64) return null;
    const dropped = known_bits.widthMask(value.ty.bits) & ~known_bits.widthMask(narrow.ty.bits);
    if (dropped & ~known_bits.knownZeros(func, source) != 0) return null;
    return source;
}

fn undemandedMask(demanded: demanded_bits.DemandedBits, value: *Value) ?*Value {
    if (value.op != .and_ or !value.ty.isInt() or value.ty.bits > 64) return null;
    for (0..2) |side| {
        const kept = known_bits.constantOf(value.operands[side]) orelse continue;
        const cleared = known_bits.widthMask(value.ty.bits) & ~kept;
        if (cleared & demanded.of(value) == 0) return value.operands[1 - side];
    }
    return null;
}

fn apply(func: *Function, replacements: *const Replacements) bool {
    if (replacements.count == 0) return false;

    replacements.apply(func);

    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| {
            current = value.next;
            if (replacements.contains(value)) edit.removeInstruction(block, value);
        }
    }
    edit.compactValues(func);
    return true;
}
fn removeKnownZeroMasks(temp: std.mem.Allocator, func: *Function) !bool {
    var replacements: Replacements = .{};
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            const source = maskedOperand(func, value) orelse reextendedOperand(func, value) orelse continue;
            if (source.secret != value.secret or source == value) continue;
            if (source.name == null) source.name = value.name;
            try replacements.put(temp, value, source);
        }
    }
    return apply(func, &replacements);
}

fn removeUndemandedMasks(temp: std.mem.Allocator, func: *Function) !bool {
    const demanded = try demanded_bits.compute(temp, func);
    var replacements: Replacements = .{};
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            const source = undemandedMask(demanded, value) orelse continue;
            if (source.secret != value.secret or source == value) continue;
            if (source.name == null) source.name = value.name;
            try replacements.put(temp, value, source);
        }
    }
    return apply(func, &replacements);
}

// NOTE: a value known to be 0 or 1 is tested against zero, which needs no compare with a constant.
fn testBooleansAgainstZero(func: *Function) !bool {
    var changed = false;
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            if (value.op != .icmp or value.extra != .cmp or value.ty.isVector()) continue;
            if (value.extra.cmp != .eq and value.extra.cmp != .ne) continue;
            const tested = value.operands[0];
            if (!tested.ty.isInt() or tested.ty.bits < 2 or tested.ty.bits > 64) continue;
            if (known_bits.constantOf(value.operands[1]) != 1) continue;
            const upper = known_bits.widthMask(tested.ty.bits) & ~@as(u64, 1);
            if (upper & ~known_bits.knownZeros(func, tested) != 0) continue;

            const bytes = try func.module.ctx.alloc.alloc(u8, value.operands[1].extra.int_const.len);
            @memset(bytes, 0);
            const zero = try func.newValue(.const_int, tested.ty, &.{}, .{}, .{ .int_const = bytes });
            zero.source_loc = value.source_loc;
            edit.insertBefore(block, value, zero);
            value.operands[1] = zero;
            value.extra = .{ .cmp = if (value.extra.cmp == .eq) .ne else .eq };
            changed = true;
        }
    }
    return changed;
}

// NOTE: two rounds, because one must not remove a mask the other counted on.
pub fn removeRedundantMasks(temp: std.mem.Allocator, func: *Function) !bool {
    if (func.entry == null) return false;
    try edit.rebuildPreds(func);

    const known = try removeKnownZeroMasks(temp, func);
    const undemanded = try removeUndemandedMasks(temp, func);
    const booleans = try testBooleansAgainstZero(func);
    return known or undemanded or booleans;
}
