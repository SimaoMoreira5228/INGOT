const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");
const known_bits = @import("../../analysis/known_bits.zig");
const demanded_bits = @import("../../analysis/demanded_bits.zig");

const Value = ir.Value;
const Function = ir.Function;
const Replacements = std.AutoHashMapUnmanaged(*Value, *Value);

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

// NOTE: front ends write `zext(trunc(x))` to reduce a value to a narrow type.
fn reextendedOperand(func: *Function, value: *Value) ?*Value {
    if (value.op != .zext or value.operands[0].op != .trunc) return null;
    const narrow = value.operands[0];
    const source = narrow.operands[0];
    if (!source.ty.eql(value.ty) or !value.ty.isInt() or value.ty.bits > 64) return null;
    const dropped = known_bits.widthMask(value.ty.bits) & ~known_bits.widthMask(narrow.ty.bits);
    if (dropped & ~known_bits.knownZeros(func, source) != 0) return null;
    return source;
}

fn resolve(replacements: *const Replacements, value: *Value) *Value {
    var current = value;
    while (replacements.get(current)) |next| current = next;
    return current;
}

fn resolveArgs(replacements: *const Replacements, args: []?*Value) void {
    for (args) |*slot| {
        if (slot.*) |value| slot.* = resolve(replacements, value);
    }
}

// NOTE: the users see different bits, but only ones none of them observes.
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
    if (replacements.count() == 0) return false;

    for (func.values.items) |value| {
        for (value.operands) |*operand| {
            operand.* = resolve(replacements, operand.*);
        }
        for (@constCast(value.frame_state)) |*operand| {
            operand.* = resolve(replacements, operand.*);
        }
        var value_edges = value.edges();
        while (value_edges.next()) |edge| {
            resolveArgs(replacements, edge.args);
        }
    }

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
    var replacements: Replacements = .empty;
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
    var replacements: Replacements = .empty;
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

// NOTE: in two rounds, because one must not remove a mask the other counted on.
pub fn removeRedundantMasks(temp: std.mem.Allocator, func: *Function) !bool {
    if (func.entry == null) return false;
    try edit.rebuildPreds(func);

    const known = try removeKnownZeroMasks(temp, func);
    const undemanded = try removeUndemandedMasks(temp, func);
    return known or undemanded;
}
