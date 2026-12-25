const std = @import("std");
const ir = @import("../../ir/mod.zig");
const loops_mod = @import("../../analysis/loops.zig");
const dominators = @import("../../analysis/dominators.zig");
const edit = @import("../../ir/edit.zig");
const unroll = @import("unroll.zig");
const loop_legality = @import("../../vec/loop/legality.zig");

const Value = ir.Value;
const Block = ir.Block;
const Edge = ir.Edge;
const Function = ir.Function;
const Loop = loops_mod.Loop;
const Loops = loops_mod.Loops;
const Dominators = dominators.Dominators;
const CmpPred = ir.CmpPred;

pub const guard_prefix = "__ingot_check_guard";
pub const fast_prefix = "__ingot_check_fast";
const max_versions: usize = 8;
const max_iterations: usize = 32;

const Match = struct {
    header: *Block,
    outside_edge: *Edge,
    bound: *Value,
    initial_iv: *Value,
    enter_pred: CmpPred,
    checks: []Check,
    exit: *Block,
};

// NOTE: a removable check of `iv + offset` against an invariant length.
const Check = struct {
    value: *Value,
    offset: u64,
};

pub fn versionLoops(temp: std.mem.Allocator, func: *Function) !bool {
    if (func.entry == null) return false;
    if (func.gc_strategy != null) return false;

    var changed = false;
    var attempts: usize = 0;
    while (attempts < max_iterations) : (attempts += 1) {
        if (!try versionOnce(temp, func)) break;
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

fn versionOnce(temp: std.mem.Allocator, func: *Function) !bool {
    if (guardCount(func) >= max_versions) return false;
    try edit.rebuildPreds(func);

    var loops = Loops.compute(temp, func) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingEntry => return false,
    };
    defer loops.deinit();
    if (loops.loops.len == 0) return false;

    var dom = Dominators.compute(temp, func) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingEntry => return false,
    };
    defer dom.deinit();

    const block_count: usize = @intCast(func.next_block_id);
    const blocks_by_id = try temp.alloc(?*Block, block_count);
    defer temp.free(blocks_by_id);
    @memset(blocks_by_id, null);
    for (func.blocks.items) |block| {
        if (block.id < block_count) blocks_by_id[block.id] = block;
    }

    for (loops.loops) |*loop| {
        const matched = try matchLoop(temp, func, loop, &dom, blocks_by_id) orelse continue;
        defer temp.free(matched.checks);
        try performVersion(temp, func, loop, matched, blocks_by_id);
        try edit.rebuildPreds(func);
        return true;
    }
    return false;
}

fn matchLoop(
    temp: std.mem.Allocator,
    func: *Function,
    loop: *const Loop,
    dom: *const Dominators,
    blocks_by_id: []?*Block,
) !?Match {
    if (loop.blocks.len == 0 or loop.header_id >= blocks_by_id.len) return null;
    const header = blocks_by_id[loop.header_id] orelse return null;
    if (header == func.entry) return null;
    if (!dom.isReachable(header)) return null;
    if (header.params.items.len == 0) return null;

    for (loop.blocks) |block_id| {
        if (block_id >= blocks_by_id.len) return null;
        const block = blocks_by_id[block_id] orelse return null;
        if (block.name) |name| {
            if (std.mem.startsWith(u8, name, fast_prefix)) return null;
            if (std.mem.startsWith(u8, name, guard_prefix)) return null;
            if (std.mem.startsWith(u8, name, "__ingot_unswitch")) return null;
            if (std.mem.startsWith(u8, name, "__ingot_rotate")) return null;
        }
        if (!dom.dominatesId(header.id, block.id)) return null;
        if (block != header) {
            for (block.preds.items) |pred| {
                if (!loops_mod.contains(loop, pred.block.id)) return null;
            }
        }
        const term = block.last orelse return null;
        if (term.op != .br and term.op != .brif) return null;
        if (term.secret or term.frame_state.len != 0 or term.trap_code != 0) return null;
    }

    const header_term = header.last orelse return null;
    if (header_term.op != .brif or header_term.operands.len != 1) return null;
    const header_info = switch (header_term.extra) {
        .brif => |info| info,
        else => return null,
    };
    const then_in = loops_mod.contains(loop, header_info.then_edge.block.id);
    const else_in = loops_mod.contains(loop, header_info.else_edge.block.id);
    if (then_in == else_in) return null;
    const continue_is_then = then_in;
    const continuation_edge = if (then_in) header_info.then_edge else header_info.else_edge;
    const exit_edge = if (then_in) header_info.else_edge else header_info.then_edge;
    if (loops_mod.contains(loop, exit_edge.block.id)) return null;
    if (!loops_mod.contains(loop, continuation_edge.block.id)) return null;

    var outside_edge: ?*Edge = null;
    var outside_source: ?*Block = null;
    var outside_count: usize = 0;
    var backedge_edge: ?*Edge = null;
    var backedge_count: usize = 0;
    for (header.preds.items) |pred| {
        const term = pred.block.last orelse return null;
        const edge = func.edgePtr(term, pred.edge) orelse return null;
        if (edge.block != header) return null;
        if (loops_mod.contains(loop, pred.block.id)) {
            backedge_count += 1;
            backedge_edge = edge;
        } else {
            outside_count += 1;
            outside_edge = edge;
            outside_source = pred.block;
        }
    }
    if (outside_count != 1 or backedge_count != 1) return null;
    const outside = outside_edge orelse return null;
    const source = outside_source orelse return null;
    const backedge = backedge_edge orelse return null;
    if (outside.args.len != header.params.items.len) return null;
    if (backedge.args.len != header.params.items.len) return null;
    for (outside.args) |maybe| {
        if (maybe == null) return null;
    }
    if (source.name) |name| {
        if (std.mem.startsWith(u8, name, guard_prefix)) return null;
    }

    const unwrapped = loop_legality.unwrapCondition(header_term.operands[0], header) orelse return null;
    const condition = unwrapped.condition;
    if (condition.block != header) return null;
    const inner_pred = switch (condition.extra) {
        .cmp => |cmp| cmp,
        else => return null,
    };
    const raw_pred = if (unwrapped.invert) loop_legality.negatePred(inner_pred) else inner_pred;
    var enter_pred = if (continue_is_then) raw_pred else loop_legality.negatePred(raw_pred);
    if (condition.operands.len != 2) return null;
    const lhs = condition.operands[0];
    const rhs = condition.operands[1];
    var iv: *Value = undefined;
    var bound: *Value = undefined;
    var iv_on_left = false;
    if (loop_legality.isHeaderParam(lhs, header) and !unroll.definedInLoop(rhs, loop)) {
        iv = lhs;
        bound = rhs;
        iv_on_left = true;
    } else if (loop_legality.isHeaderParam(rhs, header) and !unroll.definedInLoop(lhs, loop)) {
        iv = rhs;
        bound = lhs;
        iv_on_left = false;
    } else return null;
    if (!iv_on_left) enter_pred = loop_legality.flipPred(enter_pred);
    switch (enter_pred) {
        .slt, .ult, .sle, .ule => {},
        else => return null,
    }
    if (!iv.ty.isInt() or !bound.ty.eql(iv.ty)) return null;
    const width = iv.ty.bits;
    if (width != 8 and width != 16 and width != 32 and width != 64) return null;
    if (!loop_legality.cleanValue(bound)) return null;
    if (!safeInvariant(bound, loop, 0)) return null;
    if (!valueAvailableBeforeGuard(bound, source, dom)) return null;

    const iv_index: usize = iv.param_index;
    if (iv_index >= header.params.items.len or header.params.items[iv_index] != iv) return null;
    const initial_iv = outside.args[iv_index] orelse return null;
    if (!unroll.isConstOp(initial_iv) or !initial_iv.ty.eql(iv.ty)) return null;
    if (!valueAvailableBeforeGuard(initial_iv, source, dom)) return null;
    const start_bytes = unroll.constBytes(initial_iv) orelse return null;
    const start_raw = ir.intConstToU64(start_bytes) orelse return null;
    if (enter_pred == .slt or enter_pred == .sle) {
        const sign_bit: u64 = @as(u64, 1) << @intCast(width - 1);
        if ((start_raw & sign_bit) != 0) return null;
    }

    const back_iv = backedge.args[iv_index] orelse return null;
    if (!matchesIncrement(back_iv, iv)) return null;
    if (back_iv.block == null or !loops_mod.contains(loop, back_iv.block.?.id)) return null;

    if (!closable(func, loop, header, exit_edge.block)) return null;

    var checks: std.ArrayList(Check) = .empty;
    defer checks.deinit(temp);
    for (loop.blocks) |block_id| {
        const block = blocks_by_id[block_id] orelse continue;
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.secret or value.frame_state.len != 0) return null;
            if (value.op == .check_bounds) {
                if (value.operands.len != 2) return null;
                if (value.trap_code == 0) continue;
                const index_value = value.operands[0];
                const len = value.operands[1];
                if (!index_value.ty.isInt() or !len.ty.eql(index_value.ty)) return null;
                if (index_value.secret or len.secret) return null;
                const offset = offsetFrom(index_value, iv);
                if (offset != null and len.ty.eql(iv.ty) and !unroll.definedInLoop(len, loop) and
                    loop_legality.cleanValue(len) and safeInvariant(len, loop, 0) and
                    valueAvailableBeforeGuard(len, source, dom))
                {
                    try checks.append(temp, .{ .value = value, .offset = offset.? });
                } else {
                    if (index_value != iv and !unroll.definedInLoop(index_value, loop)) {
                        if (!valueAvailableBeforeGuard(index_value, source, dom)) return null;
                    }
                }
                continue;
            }
            if (unroll.isUnsupportedOp(value.op)) return null;
            if (value.trap_code != 0) return null;
            if (value.frame_state.len != 0 or value.secret) return null;
        }
    }
    if (checks.items.len == 0) return null;

    return .{
        .header = header,
        .outside_edge = outside,
        .bound = bound,
        .initial_iv = initial_iv,
        .enter_pred = enter_pred,
        .checks = try temp.dupe(Check, checks.items),
        .exit = exit_edge.block,
    };
}

fn valueAvailableBeforeGuard(value: *const Value, source: *const Block, dom: *const Dominators) bool {
    const block = value.block orelse return true;
    if (!dom.isReachable(block)) return false;
    return dom.dominatesId(block.id, source.id);
}

fn matchesIncrement(next: *Value, iv: *Value) bool {
    if (next.op != .add or !next.ty.eql(iv.ty)) return false;
    if (!loop_legality.cleanValue(next) or !loop_legality.flagsEmpty(next)) return false;
    if (next.operands.len != 2) return false;
    if (next.operands[0] == iv and isOne(next.operands[1], iv.ty)) return true;
    if (next.operands[1] == iv and isOne(next.operands[0], iv.ty)) return true;
    return false;
}

// NOTE: two copies of the loop can only both feed later code through the exit block's parameters. That
// takes an exit reached from the header alone, using nothing but what the header defines.
fn closable(func: *Function, loop: *const Loop, header: *Block, exit: *Block) bool {
    if (!unroll.hasOutsideUses(func, loop)) return true;
    if (exit.preds.items.len != 1 or exit.preds.items[0].block != header) return false;
    for (func.blocks.items) |block| {
        if (loops_mod.contains(loop, block.id)) continue;
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            for (value.frame_state) |used| {
                if (unroll.definedInLoop(used, loop)) return false;
            }
            for (value.operands) |used| {
                if (unroll.definedInLoop(used, loop) and used.block != header) return false;
            }
            var edges = value.edges();
            while (edges.next()) |edge| {
                for (edge.args) |maybe| {
                    const used = maybe orelse continue;
                    if (unroll.definedInLoop(used, loop) and used.block != header) return false;
                }
            }
        }
    }
    return true;
}

// NOTE: the exit block's parameter standing for `value`, made on its first use.
fn exitParam(
    temp: std.mem.Allocator,
    matched: Match,
    params: *std.AutoHashMapUnmanaged(*Value, *Value),
    value: *Value,
) !*Value {
    const entry = try params.getOrPut(temp, value);
    if (entry.found_existing) return entry.value_ptr.*;

    const param = try matched.exit.addParam(value.ty, null);
    entry.value_ptr.* = param;
    var edges = matched.header.last.?.edges();
    while (edges.next()) |edge| {
        if (edge.block == matched.exit) edge.args[param.param_index] = value;
    }
    return param;
}

fn closeLoop(temp: std.mem.Allocator, func: *Function, loop: *const Loop, matched: Match) !void {
    var params: std.AutoHashMapUnmanaged(*Value, *Value) = .empty;
    defer params.deinit(temp);

    for (func.blocks.items) |block| {
        if (loops_mod.contains(loop, block.id)) continue;
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            for (value.operands) |*used| {
                if (unroll.definedInLoop(used.*, loop)) used.* = try exitParam(temp, matched, &params, used.*);
            }
            var edges = value.edges();
            while (edges.next()) |edge| {
                for (edge.args) |*maybe| {
                    const used = maybe.* orelse continue;
                    if (unroll.definedInLoop(used, loop)) maybe.* = try exitParam(temp, matched, &params, used);
                }
            }
        }
    }
}

// NOTE: the constant that `index` adds to `iv`, or null when it is not such a sum.
fn offsetFrom(index: *Value, iv: *Value) ?u64 {
    if (index == iv) return 0;
    if (index.op != .add or !index.ty.eql(iv.ty) or !loop_legality.cleanValue(index)) return null;
    if (index.operands.len != 2) return null;
    const other = if (index.operands[0] == iv)
        index.operands[1]
    else if (index.operands[1] == iv)
        index.operands[0]
    else
        return null;
    if (!unroll.isConstOp(other) or !other.ty.eql(iv.ty)) return null;
    return ir.intConstToU64(unroll.constBytes(other) orelse return null);
}

fn isOne(value: *const Value, ty: *const ir.Type) bool {
    if (!value.ty.eql(ty)) return false;
    if (!unroll.isConstOp(value)) return false;
    const bytes = unroll.constBytes(value) orelse return false;
    const raw = ir.intConstToU64(bytes) orelse return false;
    return raw == 1;
}

fn safeInvariant(value: *const Value, loop: *const Loop, depth: usize) bool {
    if (depth > 32) return false;
    if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return false;
    if (ir.flagsToBits(value.flags) != 0) return false;
    if (value.block) |block| {
        if (loops_mod.contains(loop, block.id)) return false;
    }
    return switch (value.op) {
        .const_int, .const_float, .const_null, .param => true,
        .icmp, .and_, .or_, .xor, .add, .sub, .mul, .select, .sext, .zext, .trunc, .bitcast, .freeze => blk: {
            for (value.operands) |operand| {
                if (!safeInvariant(operand, loop, depth + 1)) break :blk false;
            }
            break :blk true;
        },
        .load => blk: {
            if (value.operands.len != 1) break :blk false;
            const memory = switch (value.extra) {
                .memory => |info| info,
                else => break :blk false,
            };
            if (memory.volatile_) break :blk false;
            break :blk safeInvariant(value.operands[0], loop, depth + 1);
        },
        else => false,
    };
}

fn isRemovedCheck(value: *Value, checks: []const Check) bool {
    for (checks) |check| {
        if (value == check.value) return true;
    }
    return false;
}

fn emitICmp(
    func: *Function,
    block: *Block,
    pred: CmpPred,
    lhs: *Value,
    rhs: *Value,
    loc: ?ir.SourceLoc,
) !*Value {
    const i1_ty = func.module.ctx.typeInt(1) catch return error.OutOfMemory;
    const result = try func.newValue(.icmp, i1_ty, &.{ lhs, rhs }, .{}, .{ .cmp = pred });
    result.source_loc = loc;
    try func.appendInst(block, result);
    return result;
}

fn emitBoolBinary(
    func: *Function,
    block: *Block,
    op: ir.Op,
    lhs: *Value,
    rhs: *Value,
    loc: ?ir.SourceLoc,
) !*Value {
    const i1_ty = func.module.ctx.typeInt(1) catch return error.OutOfMemory;
    const result = try func.newValue(op, i1_ty, &.{ lhs, rhs }, .{}, .none);
    result.source_loc = loc;
    try func.appendInst(block, result);
    return result;
}

fn copyWithChecksRemoved(
    temp: std.mem.Allocator,
    func: *Function,
    loop: *const Loop,
    blocks_by_id: []?*Block,
    checks: []const Check,
) !*Block {
    const ctx_alloc = func.module.ctx.alloc;
    const old_value_count: usize = @intCast(func.next_value_id);
    const old_block_count: usize = @intCast(func.next_block_id);
    const value_map = try temp.alloc(?*Value, old_value_count);
    defer temp.free(value_map);
    @memset(value_map, null);
    const clone_by_block = try temp.alloc(?*Block, old_block_count);
    defer temp.free(clone_by_block);
    @memset(clone_by_block, null);

    for (loop.blocks) |block_id| {
        const original = blocks_by_id[block_id] orelse return error.InvalidEdge;
        const clone = try unroll.createCloneBlock(func, original);
        clone_by_block[block_id] = clone;
        for (original.params.items, clone.params.items) |old_param, new_param| {
            if (old_param.id >= value_map.len) return error.InvalidOperand;
            value_map[old_param.id] = new_param;
        }
    }

    for (loop.blocks) |block_id| {
        const original = blocks_by_id[block_id] orelse return error.InvalidEdge;
        const clone = clone_by_block[block_id] orelse return error.InvalidEdge;
        var cur = original.first;
        while (cur) |value| : (cur = value.next) {
            if (value.isTerminator()) break;
            if (isRemovedCheck(value, checks)) continue;
            const cloned = try func.newValue(value.op, value.ty, &.{}, value.flags, value.extra);
            cloned.source_loc = value.source_loc;
            cloned.trap_code = value.trap_code;
            cloned.secret = value.secret;
            cloned.name = null;
            try func.appendInst(clone, cloned);
            if (value.id >= value_map.len) return error.InvalidOperand;
            value_map[value.id] = cloned;
        }
    }

    for (loop.blocks) |block_id| {
        const original = blocks_by_id[block_id] orelse return error.InvalidEdge;
        var cur = original.first;
        while (cur) |value| : (cur = value.next) {
            if (value.isTerminator()) break;
            if (isRemovedCheck(value, checks)) continue;
            const cloned = if (value.id < value_map.len) value_map[value.id] orelse return error.InvalidOperand else return error.InvalidOperand;
            if (value.operands.len > 0) {
                const operands = try ctx_alloc.alloc(*Value, value.operands.len);
                for (value.operands, 0..) |operand, index| {
                    operands[index] = unroll.mapValue(value_map, operand);
                }
                cloned.operands = operands;
            }
            if (value.frame_state.len > 0) {
                const frame_state = try ctx_alloc.alloc(*Value, value.frame_state.len);
                for (value.frame_state, 0..) |operand, index| {
                    frame_state[index] = unroll.mapValue(value_map, operand);
                }
                cloned.frame_state = frame_state;
            }
        }
    }

    for (loop.blocks) |block_id| {
        const original = blocks_by_id[block_id] orelse return error.InvalidEdge;
        const clone = clone_by_block[block_id] orelse return error.InvalidEdge;
        const term = original.last orelse return error.InvalidEdge;
        switch (term.extra) {
            .br => |edge| {
                const mapped = try mapFastEdge(ctx_alloc, edge, loop, clone_by_block, value_map);
                try unroll.appendBr(func, clone, term.ty, mapped, term.source_loc);
            },
            .brif => |info| {
                if (term.operands.len != 1) return error.InvalidEdge;
                const condition = unroll.mapValue(value_map, term.operands[0]);
                const then_edge = try mapFastEdge(ctx_alloc, info.then_edge, loop, clone_by_block, value_map);
                const else_edge = try mapFastEdge(ctx_alloc, info.else_edge, loop, clone_by_block, value_map);
                try unroll.appendBrIf(func, clone, term.ty, condition, then_edge, else_edge, term.source_loc);
            },
            else => return error.InvalidEdge,
        }
    }

    if (loop.header_id >= clone_by_block.len) return error.InvalidEdge;
    return clone_by_block[loop.header_id] orelse error.InvalidEdge;
}

fn mapFastEdge(
    alloc: std.mem.Allocator,
    edge: Edge,
    loop: *const Loop,
    clone_by_block: []const ?*Block,
    value_map: []const ?*Value,
) !Edge {
    const target: *Block = if (loops_mod.contains(loop, edge.block.id)) blk: {
        if (edge.block.id >= clone_by_block.len) return error.InvalidEdge;
        break :blk clone_by_block[edge.block.id] orelse return error.InvalidEdge;
    } else edge.block;
    if (edge.args.len != target.params.items.len) return error.InvalidEdge;
    const args = try alloc.alloc(?*Value, edge.args.len);
    for (edge.args, 0..) |maybe_arg, index| {
        const arg = maybe_arg orelse return error.InvalidEdge;
        args[index] = unroll.mapValue(value_map, arg);
    }
    return .{ .block = target, .args = args };
}

fn copyEdgeArgs(alloc: std.mem.Allocator, args: []const ?*Value) ![]?*Value {
    const copy = try alloc.alloc(?*Value, args.len);
    @memcpy(copy, args);
    return copy;
}

fn emitConstant(func: *Function, block: *Block, ty: *const ir.Type, number: u64, loc: ?ir.SourceLoc) !*Value {
    const bytes = try func.module.ctx.alloc.alloc(u8, ty.bits / 8);
    for (bytes, 0..) |*byte, index| byte.* = @truncate(number >> @intCast(index * 8));
    const result = try func.newValue(.const_int, ty, &.{}, .{}, .{ .int_const = bytes });
    result.source_loc = loc;
    try func.appendInst(block, result);
    return result;
}

// NOTE: true when `iv + offset` stays below the length on every iteration the loop can make.
fn emitCovered(
    func: *Function,
    guard: *Block,
    matched: Match,
    check: Check,
    loc: ?ir.SourceLoc,
) !*Value {
    const bound = matched.bound;
    const len = check.value.operands[1];
    const inclusive = matched.enter_pred == .sle or matched.enter_pred == .ule;
    const below: CmpPred = if (inclusive) .ult else .ule;

    var covered = if (check.offset == 0)
        try emitICmp(func, guard, below, bound, len, loc)
    else blk: {
        const offset = try emitConstant(func, guard, bound.ty, check.offset, loc);
        const room = try func.newValue(.sub, bound.ty, &.{ len, offset }, .{}, .none);
        room.source_loc = loc;
        try func.appendInst(guard, room);
        const fits = try emitICmp(func, guard, .ule, offset, len, loc);
        const within = try emitICmp(func, guard, below, bound, room, loc);
        break :blk try emitBoolBinary(func, guard, .and_, fits, within, loc);
    };

    // NOTE: `iv <= max` never ends, and the wrapped `iv` has to keep trapping.
    if (matched.enter_pred == .sle) {
        const largest = (@as(u64, 1) << @intCast(bound.ty.bits - 1)) - 1;
        const limit = try emitConstant(func, guard, bound.ty, largest, loc);
        const ends = try emitICmp(func, guard, .ne, bound, limit, loc);
        covered = try emitBoolBinary(func, guard, .and_, covered, ends, loc);
    }
    return covered;
}

fn performVersion(
    temp: std.mem.Allocator,
    func: *Function,
    loop: *const Loop,
    matched: Match,
    blocks_by_id: []?*Block,
) !void {
    const ctx_alloc = func.module.ctx.alloc;
    try closeLoop(temp, func, loop, matched);
    const fast_header = try copyWithChecksRemoved(temp, func, loop, blocks_by_id, matched.checks);
    fast_header.name = try std.fmt.allocPrint(ctx_alloc, "{s}_{d}", .{ fast_prefix, fast_header.id });

    const guard = try func.createBlock(null);
    guard.name = try std.fmt.allocPrint(ctx_alloc, "{s}_{d}", .{ guard_prefix, guard.id });
    const loc = matched.checks[0].value.source_loc orelse matched.header.last.?.source_loc;

    const skip = try emitICmp(
        func,
        guard,
        loop_legality.negatePred(matched.enter_pred),
        matched.initial_iv,
        matched.bound,
        loc,
    );
    var all_ok: ?*Value = null;
    for (matched.checks) |check| {
        const ok = try emitCovered(func, guard, matched, check, loc);
        all_ok = if (all_ok) |previous| try emitBoolBinary(func, guard, .and_, previous, ok, loc) else ok;
    }
    const fast_ok = try emitBoolBinary(func, guard, .or_, skip, all_ok.?, loc);

    const fast_args = try copyEdgeArgs(ctx_alloc, matched.outside_edge.args);
    const slow_args = try copyEdgeArgs(ctx_alloc, matched.outside_edge.args);
    const header_term = matched.header.last.?;
    try unroll.appendBrIf(
        func,
        guard,
        header_term.ty,
        fast_ok,
        .{ .block = fast_header, .args = fast_args },
        .{ .block = matched.header, .args = slow_args },
        loc,
    );

    const empty_args = try ctx_alloc.alloc(?*Value, 0);
    matched.outside_edge.* = .{ .block = guard, .args = empty_args };
}
