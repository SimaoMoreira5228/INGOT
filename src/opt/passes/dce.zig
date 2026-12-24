const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");

const Value = ir.Value;

pub fn deadCodeElimination(temp: std.mem.Allocator, func: *ir.Function) !bool {
    const counts = try temp.alloc(u32, func.next_value_id);
    @memset(counts, 0);

    for (func.values.items) |v| {
        addAllUses(counts, v);
    }

    var work: std.ArrayList(*Value) = .empty;
    for (func.values.items) |v| {
        if (!isRemovableCandidate(v)) continue;
        if (counts[v.id] != 0) continue;
        try work.append(temp, v);
    }

    var changed = false;
    while (work.pop()) |v| {
        if (v.block == null) continue;
        if (counts[v.id] != 0) continue;
        const block = v.block.?;
        edit.unlinkInstruction(block, v);
        v.block = null;
        try releaseAllUses(counts, v, temp, &work);
        changed = true;
    }

    if (changed) edit.compactValues(func);
    return changed;
}

fn isRemovableCandidate(v: *const Value) bool {
    if (v.block == null) return false;
    if (v.op == .param) return false;
    if (!v.op.isPure()) return false;
    return true;
}

fn addAllUses(counts: []u32, v: *const Value) void {
    for (v.operands) |operand| increment(counts, operand);
    for (v.frame_state) |operand| increment(counts, operand);
    switch (v.extra) {
        .br => |edge| incrementEdge(counts, edge),
        .brif => |info| {
            incrementEdge(counts, info.then_edge);
            incrementEdge(counts, info.else_edge);
        },
        else => {},
    }
}

fn incrementEdge(counts: []u32, edge: ir.Edge) void {
    for (edge.args) |maybe_arg| {
        const arg = maybe_arg orelse continue;
        increment(counts, arg);
    }
}

fn increment(counts: []u32, value: *const Value) void {
    const id: usize = @intCast(value.id);
    if (id >= counts.len) return;
    counts[id] += 1;
}

fn releaseAllUses(counts: []u32, v: *const Value, temp: std.mem.Allocator, work: *std.ArrayList(*Value)) !void {
    for (v.operands) |operand| {
        try decrement(counts, operand, temp, work);
    }
    for (v.frame_state) |operand| {
        try decrement(counts, operand, temp, work);
    }
    switch (v.extra) {
        .br => |edge| try releaseEdge(counts, edge, temp, work),
        .brif => |info| {
            try releaseEdge(counts, info.then_edge, temp, work);
            try releaseEdge(counts, info.else_edge, temp, work);
        },
        else => {},
    }
}

fn releaseEdge(counts: []u32, edge: ir.Edge, temp: std.mem.Allocator, work: *std.ArrayList(*Value)) !void {
    for (edge.args) |maybe_arg| {
        const arg = maybe_arg orelse continue;
        try decrement(counts, arg, temp, work);
    }
}

fn decrement(counts: []u32, value: *Value, temp: std.mem.Allocator, work: *std.ArrayList(*Value)) !void {
    const id: usize = @intCast(value.id);
    if (id >= counts.len) return;
    if (counts[id] == 0) return;
    counts[id] -= 1;
    if (counts[id] != 0) return;
    if (!isRemovableCandidate(value)) return;
    try work.append(temp, value);
}
