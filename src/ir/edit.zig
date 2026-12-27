const std = @import("std");
const ir = @import("mod.zig");

pub fn unlinkInstruction(block: *ir.Block, v: *ir.Value) void {
    if (v.prev) |prev| {
        prev.next = v.next;
    } else {
        block.first = v.next;
    }
    if (v.next) |next| {
        next.prev = v.prev;
    } else {
        block.last = v.prev;
    }
    v.prev = null;
    v.next = null;
}

pub fn removeInstruction(block: *ir.Block, v: *ir.Value) void {
    unlinkInstruction(block, v);
    v.block = null;
}

pub fn insertBefore(block: *ir.Block, before: *ir.Value, v: *ir.Value) void {
    v.block = block;
    v.prev = before.prev;
    v.next = before;
    if (before.prev) |previous| {
        previous.next = v;
    } else {
        block.first = v;
    }
    before.prev = v;
}

pub fn removeValue(func: *ir.Function, v: *ir.Value) void {
    for (func.values.items, 0..) |candidate, i| {
        if (candidate == v) {
            _ = func.values.orderedRemove(i);
            return;
        }
    }
}

pub fn removeValues(func: *ir.Function, forwards: *const ir.Forwarding) void {
    if (forwards.count == 0) return;

    var write: usize = 0;
    for (func.values.items) |v| {
        if (forwards.contains(v)) continue;
        func.values.items[write] = v;
        write += 1;
    }
    func.values.shrinkRetainingCapacity(write);
}

pub fn compactValues(func: *ir.Function) void {
    var write: usize = 0;
    for (func.values.items) |v| {
        if (!isLiveValue(func, v)) continue;
        func.values.items[write] = v;
        write += 1;
    }
    func.values.shrinkRetainingCapacity(write);
}

fn isLiveValue(func: *ir.Function, v: *ir.Value) bool {
    if (v.block != null) return true;
    for (func.params.items) |param| {
        if (param == v) return true;
    }
    return false;
}

pub fn rebuildPreds(func: *ir.Function) !void {
    const alloc = func.module.ctx.alloc;
    for (func.blocks.items) |block| {
        block.preds.clearRetainingCapacity();
    }
    for (func.blocks.items) |block| {
        const term = block.last orelse continue;
        var term_edges = term.edges();
        while (term_edges.next()) |edge| {
            const index = term_edges.index - 1;
            try edge.block.preds.append(alloc, .{ .block = block, .edge = term.edgeKind(index) });
        }
    }
}
