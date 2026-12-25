const std = @import("std");
const ir = @import("../../ir/mod.zig");
const dominators = @import("../../analysis/dominators.zig");
const edit = @import("../../ir/edit.zig");

const Dominators = dominators.Dominators;

pub const long_block_operation_threshold: usize = 64;

pub fn insertPolls(temp: std.mem.Allocator, func: *ir.Function) !bool {
    const name = func.gc_strategy orelse return false;
    const strategy = func.module.findGcStrategy(name) orelse return false;
    if (strategy.poll == null) return false;
    if (func.entry == null) return false;

    var dom = Dominators.compute(temp, func) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingEntry => return false,
    };
    defer dom.deinit();

    var changed = false;
    for (func.blocks.items) |block| {
        const term = block.last orelse continue;
        if (!term.isTerminator()) continue;
        if (containsPoll(block)) continue;

        const needs_backedge = hasBackEdge(func, block, &dom);
        const needs_long_poll = countOperations(block) > long_block_operation_threshold;
        if (!needs_backedge and !needs_long_poll) continue;

        const poll = try createPoll(func, block, term);
        edit.insertBefore(block, term, poll);
        changed = true;
    }
    return changed;
}

fn containsPoll(block: *const ir.Block) bool {
    var current = block.first;
    while (current) |value| : (current = value.next) {
        if (value.op == .safepoint_poll) return true;
    }
    return false;
}

fn hasBackEdge(func: *const ir.Function, block: *const ir.Block, dom: *const Dominators) bool {
    const term = block.last orelse return false;
    switch (term.extra) {
        .br => |edge| return isBackEdgeTarget(func, block, edge.block, dom),
        .brif => |info| {
            if (isBackEdgeTarget(func, block, info.then_edge.block, dom)) return true;
            if (isBackEdgeTarget(func, block, info.else_edge.block, dom)) return true;
            return false;
        },
        else => return false,
    }
}

fn isBackEdgeTarget(
    func: *const ir.Function,
    source: *const ir.Block,
    target: *const ir.Block,
    dom: *const Dominators,
) bool {
    const count: usize = @intCast(func.next_block_id);
    if (source.id >= count or target.id >= count) return false;
    return dom.dominatesId(target.id, source.id);
}

fn countOperations(block: *const ir.Block) usize {
    var count: usize = 0;
    var current = block.first;
    while (current) |value| : (current = value.next) {
        if (value.isTerminator()) continue;
        switch (value.op) {
            .param, .const_int, .const_float, .const_null => continue,
            else => count += 1,
        }
    }
    return count;
}

fn createPoll(func: *ir.Function, block: *const ir.Block, term: *ir.Value) !*ir.Value {
    const void_ty = func.module.ctx.typeVoid() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidType => unreachable,
    };
    const poll = try func.newValue(.safepoint_poll, void_ty, &.{}, .{}, .none);
    poll.source_loc = term.source_loc;
    if (poll.source_loc == null) {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            if (value.source_loc) |loc| poll.source_loc = loc;
        }
    }
    return poll;
}
