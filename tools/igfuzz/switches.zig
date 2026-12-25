const std = @import("std");
const generator = @import("generator.zig");

const Fn = generator.Fn;
const Val = generator.Val;
const arithmetic_kinds = generator.arithmetic_kinds;
const arithmetic_ops = generator.arithmetic_ops;
const cloneValues = generator.cloneValues;
const randomScalarValue = generator.randomScalarValue;

const max_switch_cases = 12;

// NOTE: dense cases that only pass constants are what becomes a table. The range may wrap through zero,
// and a skipped value leaves a hole for the default to fill.
fn emitConstantSwitch(f: *Fn, values: *std.ArrayList(Val)) !void {
    const kind = arithmetic_kinds[f.rng.below(arithmetic_kinds.len)];
    const selector = try f.pickVal(values, kind);
    const first = f.rng.signed(-6, 6);
    const count = 4 + f.rng.below(8);

    var constants: std.ArrayList([]const u8) = .empty;
    for (0..count + 1) |_| {
        const constant = try f.emitConst(.i64, randomScalarValue(f.rng, .i64), values);
        try constants.append(f.alloc, constant.name);
    }

    const join_label = try f.newLabel();
    try f.print("    switch {s}, {s}({s})", .{ selector.name, join_label, constants.items[count] });
    for (0..count) |index| {
        if (index > 0 and index + 1 < count and f.rng.chance(1, 6)) continue;
        const number = first + @as(i64, @intCast(index));
        try f.print(", {d} {s}({s})", .{ number, join_label, constants.items[index] });
    }
    try f.write("\n");

    const joined = try f.newName();
    try f.print("  {s}({s}: i64):\n", .{ join_label, joined });
    try values.append(f.alloc, .{ .name = joined, .kind = .i64 });
}

pub fn emitSwitch(f: *Fn, values: *std.ArrayList(Val)) !void {
    if (f.rng.chance(1, 2)) return emitConstantSwitch(f, values);
    const kind = arithmetic_kinds[f.rng.below(arithmetic_kinds.len)];
    const selector = try f.pickVal(values, kind);
    // NOTE: enough close cases that run code are what becomes a jump table.
    const dense = f.rng.chance(1, 3);
    const arm_count = 1 + f.rng.below(if (dense) 8 else 4);
    const first = f.rng.signed(-20, 20);
    var labels: std.ArrayList([]const u8) = .empty;
    for (0..arm_count + 1) |_| {
        try labels.append(f.alloc, try f.newLabel());
    }
    const join_label = try f.newLabel();

    try f.print("    switch {s}, {s}", .{ selector.name, labels.items[arm_count] });
    var used: std.ArrayList(i64) = .empty;
    const case_count = if (dense) 8 + f.rng.below(24) else f.rng.below(max_switch_cases);
    for (0..case_count) |index| {
        const number = if (dense)
            first + @as(i64, @intCast(index))
        else if (f.rng.chance(1, 2))
            f.rng.signed(-4, 8)
        else
            randomScalarValue(f.rng, kind);
        if (std.mem.findScalar(i64, used.items, number) != null) continue;
        try used.append(f.alloc, number);
        try f.print(", {d} {s}", .{ number, labels.items[f.rng.below(arm_count)] });
    }
    try f.write("\n");

    for (labels.items) |label| {
        try f.print("  {s}:\n", .{label});
        var arm_values = try cloneValues(f.alloc, values.items);
        try f.emitScalarOps(&arm_values, f.rng.between(1, 3));
        const result = try f.emitI64Binary(&arm_values, arithmetic_ops[f.rng.below(arithmetic_ops.len)]);
        try f.print("    br {s}({s})\n", .{ join_label, result.name });
    }

    const joined = try f.newName();
    try f.print("  {s}({s}: i64):\n", .{ join_label, joined });
    try values.append(f.alloc, .{ .name = joined, .kind = .i64 });
}
