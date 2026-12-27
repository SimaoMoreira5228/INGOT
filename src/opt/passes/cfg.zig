const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");

const Value = ir.Value;

pub fn simplifyCfg(temp: std.mem.Allocator, func: *ir.Function) !bool {
    var changed = false;

    const folded = foldBranches(func);
    changed = changed or folded;

    const removed = try removeUnreachable(temp, func);
    changed = changed or removed;

    try edit.rebuildPreds(func);

    const params = try removeTrivialParams(temp, func);
    changed = changed or params;

    return changed;
}

// NOTE: the part of the cleanup that `-O0` runs, which changes no value that is still reachable.
pub fn removeDeadArms(temp: std.mem.Allocator, func: *ir.Function) !bool {
    if (!foldBranches(func)) return false;
    _ = try removeUnreachable(temp, func);
    try edit.rebuildPreds(func);
    return true;
}

fn foldBranches(func: *ir.Function) bool {
    var changed = false;
    for (func.blocks.items) |block| {
        const term = block.last orelse continue;
        if (term.op != .brif) continue;
        if (term.operands.len != 1) continue;
        const cond = term.operands[0];
        if (cond.op != .const_int) continue;
        if (!cond.ty.isInt() or cond.ty.bits != 1) continue;
        const bytes = switch (cond.extra) {
            .int_const => |b| b,
            else => continue,
        };
        if (bytes.len != 1) continue;

        const info = switch (term.extra) {
            .brif => |b| b,
            else => continue,
        };
        const selected = if ((bytes[0] & 1) != 0) info.then_edge else info.else_edge;
        term.op = .br;
        term.operands = &.{};
        term.flags = .{};
        term.trap_code = 0;
        term.extra = .{ .br = selected };
        changed = true;
    }
    return changed;
}

pub fn removeUnreachable(temp: std.mem.Allocator, func: *ir.Function) !bool {
    const entry = func.entry orelse return false;
    const reachable = try temp.alloc(bool, func.next_block_id);
    @memset(reachable, false);

    var stack: std.ArrayList(*ir.Block) = .empty;
    try stack.append(temp, entry);
    reachable[entry.id] = true;

    while (stack.pop()) |block| {
        const term = block.last orelse continue;
        var term_edges = term.edges();
        while (term_edges.next()) |edge| {
            try markReachable(edge.block, reachable, &stack, temp);
        }
    }

    var kept: usize = 0;
    for (func.blocks.items) |block| {
        if (reachable[block.id]) {
            func.blocks.items[kept] = block;
            kept += 1;
            continue;
        }

        var cur = block.first;
        while (cur) |v| : (cur = v.next) {
            v.block = null;
        }
        for (block.params.items) |param| {
            param.block = null;
        }
        block.first = null;
        block.last = null;
    }

    const changed = kept != func.blocks.items.len;
    func.blocks.shrinkRetainingCapacity(kept);
    if (changed) edit.compactValues(func);
    return changed;
}

fn markReachable(
    block: *ir.Block,
    reachable: []bool,
    stack: *std.ArrayList(*ir.Block),
    temp: std.mem.Allocator,
) !void {
    if (reachable[block.id]) return;
    reachable[block.id] = true;
    try stack.append(temp, block);
}

fn removeTrivialParams(temp: std.mem.Allocator, func: *ir.Function) !bool {
    var forwards: std.AutoHashMapUnmanaged(*Value, *Value) = .empty;
    defer forwards.deinit(temp);
    for (func.blocks.items) |block| {
        if (block == func.entry) continue;
        if (block.params.items.len == 0) continue;
        if (block.preds.items.len == 0) continue;

        var index: usize = 0;
        while (index < block.params.items.len) {
            const param = block.params.items[index];
            const incoming = trivialIncoming(func, block, param, index, &forwards);
            if (incoming == null) {
                index += 1;
                continue;
            }

            const replacement = incoming.?;
            try forwards.put(temp, param, replacement);
            for (block.preds.items) |pred| {
                const term = pred.block.last orelse continue;
                const edge = func.edgePtr(term, pred.edge) orelse continue;
                dropEdgeArg(edge, index);
            }

            _ = block.params.orderedRemove(index);
            for (block.params.items[index..], index..) |remaining, remaining_index| {
                remaining.param_index = @intCast(remaining_index);
            }
            param.block = null;
            param.param_index = 0;
        }
    }
    if (forwards.count() == 0) return false;
    func.replaceAllUsesMapped(&forwards);
    var kept: usize = 0;
    for (func.values.items) |value| {
        if (forwards.contains(value)) continue;
        func.values.items[kept] = value;
        kept += 1;
    }
    func.values.shrinkRetainingCapacity(kept);
    return true;
}

fn resolve(forwards: *const std.AutoHashMapUnmanaged(*Value, *Value), initial: *Value) *Value {
    var value = initial;
    while (forwards.get(value)) |replacement| value = replacement;
    return value;
}

fn trivialIncoming(
    func: *ir.Function,
    block: *ir.Block,
    param: *Value,
    index: usize,
    forwards: *const std.AutoHashMapUnmanaged(*Value, *Value),
) ?*Value {
    var same: ?*Value = null;
    for (block.preds.items) |pred| {
        const term = pred.block.last orelse return null;
        const edge = func.edgePtr(term, pred.edge) orelse return null;
        if (index >= edge.args.len) return null;
        const arg = resolve(forwards, edge.args[index] orelse return null);
        if (arg == param) continue;
        if (same == null) {
            same = arg;
        } else if (same.? != arg) {
            return null;
        }
    }
    return same;
}

fn dropEdgeArg(edge: *ir.Edge, index: usize) void {
    if (index >= edge.args.len) return;
    var i = index;
    while (i + 1 < edge.args.len) : (i += 1) {
        edge.args[i] = edge.args[i + 1];
    }
    edge.args = edge.args[0 .. edge.args.len - 1];
}
