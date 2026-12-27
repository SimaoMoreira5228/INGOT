const std = @import("std");
const ir = @import("../../ir/mod.zig");
const ir_clone = @import("../../ir/clone.zig");
const edit = @import("../../ir/edit.zig");
const inliner = @import("inline.zig");

const Function = ir.Function;
const Value = ir.Value;

const max_expanded_cost: u64 = 160;

pub fn expandSelfRecursion(temp: std.mem.Allocator, func: *Function) !bool {
    if (func.variadic) return false;
    if (!inliner.calleeAllowed(func)) return false;

    const body_cost = inliner.analyzeFunction(func).cost;
    var total_cost = body_cost;
    var snapshot: ?*Function = null;
    var changed = false;

    var sites: std.ArrayList(*Value) = .empty;
    var forwards: inliner.Forwards = .empty;
    while (total_cost + body_cost <= max_expanded_cost) {
        sites.clearRetainingCapacity();
        try collectSelfCalls(temp, func, &sites);
        if (sites.items.len == 0) break;

        if (snapshot == null) {
            snapshot = try snapshotOf(func);
        }

        for (sites.items) |call| {
            if (total_cost + body_cost > max_expanded_cost) break;
            try inliner.performInline(temp, func, call, snapshot.?, &forwards);
            total_cost += body_cost;
            changed = true;
        }
    }

    if (!changed) return false;
    if (forwards.count() != 0) func.replaceAllUsesMapped(&forwards);
    try edit.rebuildPreds(func);
    edit.compactValues(func);
    return true;
}

fn collectSelfCalls(temp: std.mem.Allocator, func: *Function, sites: *std.ArrayList(*Value)) !void {
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            if (value.op != .call or value.extra != .call) continue;

            const info = value.extra.call;
            if (info.tail or info.callee != .function) continue;
            if (info.callee.function != func) continue;
            if (value.operands.len != func.params.items.len) continue;

            try sites.append(temp, value);
        }
    }
}

fn snapshotOf(func: *Function) !*Function {
    const snapshot = try func.module.ctx.alloc.create(Function);
    snapshot.* = .{
        .id = func.id,
        .module = func.module,
        .name = func.name,
        .cc = func.cc,
        .ret_type = func.ret_type,
    };
    try ir_clone.cloneInto(snapshot, func);
    return snapshot;
}
