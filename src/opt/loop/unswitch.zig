const std = @import("std");
const ir = @import("../../ir/mod.zig");
const loops_mod = @import("../../analysis/loops.zig");
const dominators = @import("../../analysis/dominators.zig");
const edit = @import("../../ir/edit.zig");
const unroll = @import("unroll.zig");
const loop_memory = @import("../../vec/loop/memory.zig");

const Value = ir.Value;
const Block = ir.Block;
const Edge = ir.Edge;
const Function = ir.Function;
const Loop = loops_mod.Loop;
const Loops = loops_mod.Loops;
const Dominators = dominators.Dominators;

pub const guard_prefix = "__ingot_unswitch_guard";
pub const clone_prefix = "__ingot_unswitch_loop";
const max_guards: usize = 4;
const max_unswitch_iterations: usize = 16;

const Candidate = struct {
    branch_block: *Block,
    branch_term: *Value,
    condition: *Value,
    outside_edge: *Edge,
    entered_from: *Block,
    header: *Block,
};

const ClonePair = struct {
    then_header: *Block,
    else_header: *Block,
};

pub fn unswitchLoops(temp: std.mem.Allocator, func: *Function) !bool {
    if (func.entry == null) return false;
    if (func.gc_strategy != null) return false;

    var changed = false;
    var attempts: usize = 0;
    while (attempts < max_unswitch_iterations) : (attempts += 1) {
        if (!try unswitchOnce(temp, func)) break;
        changed = true;
    }
    return changed;
}

fn guardCount(func: *const Function) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        const name = block.name orelse continue;
        if (std.mem.startsWith(u8, name, guard_prefix)) count += 1;
    }
    return count;
}

fn unswitchOnce(temp: std.mem.Allocator, func: *Function) !bool {
    if (guardCount(func) >= max_guards) return false;
    try edit.rebuildPreds(func);

    var dom = Dominators.compute(temp, func) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingEntry => return false,
    };
    defer dom.deinit();

    var loops = try Loops.computeWithDominators(temp, func, &dom);
    defer loops.deinit();
    if (loops.loops.len == 0) return false;

    const block_count: usize = @intCast(func.next_block_id);
    const blocks_by_id = try temp.alloc(?*Block, block_count);
    defer temp.free(blocks_by_id);
    @memset(blocks_by_id, null);
    for (func.blocks.items) |block| {
        if (block.id < block_count) blocks_by_id[block.id] = block;
    }

    const escapes = try loops.escapes(temp, func);
    defer temp.free(escapes);

    for (loops.loops, escapes) |*loop, escape| {
        if (escape.any()) continue;
        const candidate = matchCandidate(func, loop, &dom, blocks_by_id) orelse continue;
        if (decidedBefore(candidate, &dom, blocks_by_id)) |taken| {
            try decide(func, candidate, taken);
            return true;
        }
        if (!try cloneLoopVersions(temp, func, loop, candidate, blocks_by_id)) continue;
        try edit.rebuildPreds(func);
        return true;
    }
    return false;
}

fn matchCandidate(
    func: *Function,
    loop: *const Loop,
    dom: *const Dominators,
    blocks_by_id: []?*Block,
) ?Candidate {
    if (loop.blocks.len == 0 or loop.blocks.len > unroll.max_loop_blocks) return null;
    if (loop.header_id >= blocks_by_id.len) return null;
    const header = blocks_by_id[loop.header_id] orelse return null;
    if (header == func.entry) return null;
    if (!dom.isReachable(header)) return null;

    var instruction_count: usize = 0;
    for (loop.blocks) |block_id| {
        if (block_id >= blocks_by_id.len) return null;
        const block = blocks_by_id[block_id] orelse return null;
        if (block.name) |name| {
            if (std.mem.startsWith(u8, name, "__ingot_runtime_unroll")) return null;
            if (std.mem.startsWith(u8, name, loop_memory.marker_prefix)) return null;
            if (std.mem.startsWith(u8, name, "__ingot_bit_idiom")) return null;
        }
        if (!dom.dominatesId(header.id, block.id)) return null;

        var current = block.first;
        while (current) |value| : (current = value.next) {
            instruction_count += 1;
            if (instruction_count > unroll.max_loop_instructions) return null;
            if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return null;
            if (unroll.isUnsupportedOp(value.op)) return null;
        }
        if (block != header) {
            for (block.preds.items) |pred| {
                if (!loops_mod.contains(loop, pred.block.id)) return null;
            }
        }
        const term = block.last orelse return null;
        switch (term.extra) {
            .br, .brif => {},
            else => return null,
        }
    }

    var outside_edge: ?*Edge = null;
    var outside_source: ?*Block = null;
    var outside_count: usize = 0;
    var backedge_count: usize = 0;
    for (header.preds.items) |pred| {
        const term = pred.block.last orelse return null;
        const edge = func.edgePtr(term, pred.edge) orelse return null;
        if (edge.block != header) return null;
        if (loops_mod.contains(loop, pred.block.id)) {
            backedge_count += 1;
        } else {
            outside_count += 1;
            outside_edge = edge;
            outside_source = pred.block;
        }
    }
    if (outside_count != 1 or backedge_count == 0) return null;
    const outside = outside_edge orelse return null;
    const source_block = outside_source orelse return null;
    if (outside.args.len != header.params.items.len) return null;
    for (outside.args) |maybe| {
        if (maybe == null) return null;
    }

    for (loop.blocks) |block_id| {
        if (block_id == header.id) continue;
        const block = blocks_by_id[block_id] orelse continue;
        const term = block.last orelse continue;
        if (term.op != .brif or term.operands.len != 1) continue;
        const info = switch (term.extra) {
            .brif => |brif| brif,
            else => continue,
        };
        if (!loops_mod.contains(loop, info.then_edge.block.id)) continue;
        if (!loops_mod.contains(loop, info.else_edge.block.id)) continue;
        const condition = term.operands[0];
        if (condition.op == .const_int) continue;
        if (!isSafeSpeculative(condition, loop, 0)) continue;
        if (condition.block) |condition_block| {
            if (!dom.dominatesId(condition_block.id, source_block.id)) continue;
        }
        return .{
            .branch_block = block,
            .branch_term = term,
            .condition = condition,
            .outside_edge = outside,
            .entered_from = source_block,
            .header = header,
        };
    }
    return null;
}

// NOTE: the way an earlier branch on the same condition went on every path into the loop.
fn decidedBefore(candidate: Candidate, dom: *const Dominators, blocks_by_id: []const ?*Block) ?bool {
    const entered_from = candidate.entered_from;
    var block = entered_from;
    while (true) {
        if (branchOn(block, candidate.condition)) |info| {
            const then_block = info.then_edge.block;
            const else_block = info.else_edge.block;
            if (then_block != else_block) {
                if (block == entered_from) return then_block == candidate.header;
                if (then_block.preds.items.len == 1 and dom.dominates(then_block, entered_from)) return true;
                if (else_block.preds.items.len == 1 and dom.dominates(else_block, entered_from)) return false;
            }
        }
        const id = dom.immediateDominatorId(block) orelse return null;
        if (id == block.id or id >= blocks_by_id.len) return null;
        block = blocks_by_id[id] orelse return null;
    }
}

fn branchOn(block: *const Block, condition: *const Value) ?ir.BrIfInfo {
    const term = block.last orelse return null;
    if (term.op != .brif or term.operands.len != 1 or term.operands[0] != condition) return null;
    return switch (term.extra) {
        .brif => |info| info,
        else => null,
    };
}

fn decide(func: *Function, candidate: Candidate, taken: bool) !void {
    const ty = candidate.condition.ty;
    const value: i128 = @intFromBool(taken);
    const bytes = ir.intConstFromI128(func.module.ctx.alloc, ty, value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable,
    };
    const constant = try func.newValue(.const_int, ty, &.{}, .{}, .{ .int_const = bytes });
    constant.source_loc = candidate.branch_term.source_loc;
    edit.insertBefore(candidate.branch_block, candidate.branch_term, constant);
    candidate.branch_term.operands[0] = constant;
}

fn isSafeSpeculative(value: *const Value, loop: *const Loop, depth: usize) bool {
    if (depth > 32) return false;
    if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return false;
    if (ir.flagsToBits(value.flags) != 0) return false;
    if (value.block) |block| {
        if (loops_mod.contains(loop, block.id)) return false;
    }
    switch (value.op) {
        .const_int, .const_float, .const_null, .param => return true,
        .icmp, .and_, .or_, .xor, .add, .sub, .mul, .select, .sext, .zext, .trunc, .bitcast, .freeze => {
            for (value.operands) |operand| {
                if (!isSafeSpeculative(operand, loop, depth + 1)) return false;
            }
            return true;
        },
        else => return false,
    }
}

fn cloneLoopVersions(
    temp: std.mem.Allocator,
    func: *Function,
    loop: *const Loop,
    candidate: Candidate,
    blocks_by_id: []?*Block,
) !bool {
    const ctx_alloc = func.module.ctx.alloc;
    const loc = candidate.branch_term.source_loc;
    const void_ty = func.module.ctx.typeVoid() catch return error.OutOfMemory;

    const pair = ClonePair{
        .then_header = try cloneLoop(func, temp, loop, blocks_by_id, candidate, true),
        .else_header = try cloneLoop(func, temp, loop, blocks_by_id, candidate, false),
    };
    pair.then_header.name = try std.fmt.allocPrint(ctx_alloc, "{s}_{d}", .{ clone_prefix, pair.then_header.id });
    pair.else_header.name = try std.fmt.allocPrint(ctx_alloc, "{s}_{d}", .{ clone_prefix, pair.else_header.id });

    const guard = try func.createBlock(null);
    guard.name = try std.fmt.allocPrint(ctx_alloc, "{s}_{d}", .{ guard_prefix, guard.id });

    const then_args = try copyEdgeArgs(ctx_alloc, candidate.outside_edge.args);
    const else_args = try copyEdgeArgs(ctx_alloc, candidate.outside_edge.args);
    try unroll.appendBrIf(
        func,
        guard,
        void_ty,
        candidate.condition,
        .{ .block = pair.then_header, .args = then_args },
        .{ .block = pair.else_header, .args = else_args },
        loc,
    );

    const empty_args = try ctx_alloc.alloc(?*Value, 0);
    candidate.outside_edge.* = .{ .block = guard, .args = empty_args };

    removeOriginalLoop(func, loop, blocks_by_id);
    edit.compactValues(func);
    try edit.rebuildPreds(func);
    return true;
}

fn copyEdgeArgs(alloc: std.mem.Allocator, args: []const ?*Value) ![]?*Value {
    const copy = try alloc.alloc(?*Value, args.len);
    @memcpy(copy, args);
    return copy;
}

fn cloneLoop(
    func: *Function,
    temp: std.mem.Allocator,
    loop: *const Loop,
    blocks_by_id: []?*Block,
    candidate: Candidate,
    take_then: bool,
) !*Block {
    const ctx_alloc = func.module.ctx.alloc;
    const old_value_count: usize = @intCast(func.next_value_id);
    const old_block_count: usize = @intCast(func.next_block_id);
    const value_map = try temp.alloc(?*Value, old_value_count);
    defer temp.free(value_map);
    @memset(value_map, null);

    const clone_blocks = try temp.alloc(?*Block, old_block_count);
    defer temp.free(clone_blocks);
    @memset(clone_blocks, null);

    for (loop.blocks) |block_id| {
        const original = blocks_by_id[block_id] orelse return error.InvalidEdge;
        const clone = try unroll.createCloneBlock(func, original);
        clone_blocks[block_id] = clone;
        for (original.params.items, clone.params.items) |old_param, new_param| {
            if (old_param.id >= value_map.len) return error.InvalidOperand;
            value_map[old_param.id] = new_param;
        }
    }

    for (loop.blocks) |block_id| {
        const original = blocks_by_id[block_id] orelse return error.InvalidEdge;
        const clone = clone_blocks[block_id] orelse return error.InvalidEdge;
        try unroll.createCloneInstructions(func, original, clone, value_map);
    }
    for (loop.blocks) |block_id| {
        const original = blocks_by_id[block_id] orelse return error.InvalidEdge;
        try unroll.linkCloneOperands(ctx_alloc, original, value_map);
    }
    for (loop.blocks) |block_id| {
        const original = blocks_by_id[block_id] orelse return error.InvalidEdge;
        var current = original.first;
        while (current) |value| : (current = value.next) {
            if (value.isTerminator()) break;
            const id: usize = @intCast(value.id);
            if (id < value_map.len) {
                if (value_map[id]) |cloned| cloned.name = null;
            }
        }
    }
    for (loop.blocks) |block_id| {
        const original = blocks_by_id[block_id] orelse return error.InvalidEdge;
        const clone = clone_blocks[block_id] orelse return error.InvalidEdge;
        try cloneTerminator(func, ctx_alloc, loop, original, clone, clone_blocks, value_map, candidate, take_then);
    }

    const header_id = loop.header_id;
    if (header_id >= clone_blocks.len) return error.InvalidEdge;
    return clone_blocks[header_id] orelse error.InvalidEdge;
}

fn cloneTerminator(
    func: *Function,
    alloc: std.mem.Allocator,
    loop: *const Loop,
    original: *Block,
    clone: *Block,
    clone_blocks: []const ?*Block,
    value_map: []const ?*Value,
    candidate: Candidate,
    take_then: bool,
) !void {
    const term = original.last orelse return error.InvalidEdge;
    switch (term.extra) {
        .br => |edge| {
            const mapped = try mapEdge(alloc, edge, loop, clone_blocks, value_map);
            try unroll.appendBr(func, clone, term.ty, mapped, term.source_loc);
        },
        .brif => |info| {
            if (original == candidate.branch_block and term == candidate.branch_term) {
                const chosen = if (take_then) info.then_edge else info.else_edge;
                const mapped = try mapEdge(alloc, chosen, loop, clone_blocks, value_map);
                try unroll.appendBr(func, clone, term.ty, mapped, term.source_loc);
                return;
            }
            if (term.operands.len != 1) return error.InvalidEdge;
            const condition = unroll.mapValue(value_map, term.operands[0]);
            const then_edge = try mapEdge(alloc, info.then_edge, loop, clone_blocks, value_map);
            const else_edge = try mapEdge(alloc, info.else_edge, loop, clone_blocks, value_map);
            try unroll.appendBrIf(func, clone, term.ty, condition, then_edge, else_edge, term.source_loc);
        },
        else => return error.InvalidEdge,
    }
}

fn mapEdge(
    alloc: std.mem.Allocator,
    edge: Edge,
    loop: *const Loop,
    clone_blocks: []const ?*Block,
    value_map: []const ?*Value,
) !Edge {
    const target: *Block = if (loops_mod.contains(loop, edge.block.id)) blk: {
        if (edge.block.id >= clone_blocks.len) return error.InvalidEdge;
        break :blk clone_blocks[edge.block.id] orelse return error.InvalidEdge;
    } else edge.block;
    if (edge.args.len != target.params.items.len) return error.InvalidEdge;
    const args = try alloc.alloc(?*Value, edge.args.len);
    for (edge.args, 0..) |maybe_arg, index| {
        const arg = maybe_arg orelse return error.InvalidEdge;
        args[index] = unroll.mapValue(value_map, arg);
    }
    return .{ .block = target, .args = args };
}

fn removeOriginalLoop(func: *Function, loop: *const Loop, blocks_by_id: []const ?*Block) void {
    for (loop.blocks) |block_id| {
        if (block_id >= blocks_by_id.len) continue;
        const block = blocks_by_id[block_id] orelse continue;
        var current = block.first;
        while (current) |value| : (current = value.next) {
            value.block = null;
        }
        for (block.params.items) |param| {
            param.block = null;
            param.param_index = 0;
        }
        block.first = null;
        block.last = null;
        unroll.removeBlockFromFunction(func, block);
    }
}
