const std = @import("std");
const ir = @import("../../ir/mod.zig");
const int_arith = @import("../../ir/int_arith.zig");
const loops_mod = @import("../../analysis/loops.zig");
const dominators = @import("../../analysis/dominators.zig");
const edit = @import("../../ir/edit.zig");
const loop_memory = @import("../../vec/loop/memory.zig");

const Value = ir.Value;
const Block = ir.Block;
const Edge = ir.Edge;
const Function = ir.Function;
const Loop = loops_mod.Loop;
const Loops = loops_mod.Loops;
const Dominators = dominators.Dominators;

const max_trip_count: usize = 16;
pub const max_loop_blocks: usize = 16;
pub const max_loop_instructions: usize = 128;

pub fn unrollLoops(temp: std.mem.Allocator, func: *Function) !bool {
    if (func.entry == null) return false;

    var changed = false;
    var attempts: usize = 0;
    while (attempts < 256) : (attempts += 1) {
        const did = try unrollOnce(temp, func);
        if (!did) break;
        changed = true;
    }
    return changed;
}

fn unrollOnce(temp: std.mem.Allocator, func: *Function) !bool {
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
        if (try tryUnrollLoop(temp, func, loop, &loops, &dom, blocks_by_id)) return true;
    }
    return false;
}

fn tryUnrollLoop(
    temp: std.mem.Allocator,
    func: *Function,
    loop: *const Loop,
    loops: *const Loops,
    dom: *const Dominators,
    blocks_by_id: []?*Block,
) !bool {
    if (loop.blocks.len == 0 or loop.blocks.len > max_loop_blocks) return false;
    if (loop.header_id >= blocks_by_id.len) return false;
    const header = blocks_by_id[loop.header_id] orelse return false;
    if (header == func.entry) return false;

    for (loops.loops) |other| {
        if (other.header_id == loop.header_id) continue;
        if (loops_mod.contains(loop, other.header_id)) return false;
    }

    for (loop.blocks) |block_id| {
        if (block_id >= blocks_by_id.len) return false;
        const block = blocks_by_id[block_id] orelse return false;
        if (!dom.dominatesId(header.id, block.id)) return false;
    }

    var outside_edge: ?*Edge = null;
    var backedge_edge: ?*Edge = null;

    for (header.preds.items) |pred| {
        const term = pred.block.last orelse return false;
        const edge = func.edgePtr(term, pred.edge) orelse return false;
        if (edge.block != header) return false;
        if (loops_mod.contains(loop, pred.block.id)) {
            if (backedge_edge != null) return false;
            backedge_edge = edge;
        } else {
            if (outside_edge != null) return false;
            outside_edge = edge;
        }
    }
    const outside = outside_edge orelse return false;
    const backedge = backedge_edge orelse return false;

    for (loop.blocks) |block_id| {
        if (block_id >= blocks_by_id.len) return false;
        const block = blocks_by_id[block_id] orelse return false;
        if (block.name) |name| {
            if (std.mem.startsWith(u8, name, loop_memory.marker_prefix)) return false;
        }
        if (block == header) continue;

        for (block.preds.items) |pred| {
            if (!loops_mod.contains(loop, pred.block.id)) return false;
        }

        const term = block.last orelse return false;
        switch (term.extra) {
            .br => |edge| {
                if (!loops_mod.contains(loop, edge.block.id)) return false;
            },
            .brif => |info| {
                if (!loops_mod.contains(loop, info.then_edge.block.id)) return false;
                if (!loops_mod.contains(loop, info.else_edge.block.id)) return false;
            },
            else => return false,
        }
    }

    const header_term = header.last orelse return false;
    if (header_term.op != .brif or header_term.operands.len != 1) return false;
    const header_info = switch (header_term.extra) {
        .brif => |info| info,
        else => return false,
    };
    const then_in = loops_mod.contains(loop, header_info.then_edge.block.id);
    const else_in = loops_mod.contains(loop, header_info.else_edge.block.id);
    if (then_in == else_in) return false;

    const continuation_is_then = then_in;
    const continuation_edge = if (then_in) header_info.then_edge else header_info.else_edge;
    const exit_edge = if (then_in) header_info.else_edge else header_info.then_edge;
    if (loops_mod.contains(loop, exit_edge.block.id)) return false;

    const condition = header_term.operands[0];
    if (condition.op != .icmp or condition.block != header) return false;
    if (condition.secret or condition.frame_state.len != 0 or condition.trap_code != 0) return false;
    if (ir.flagsToBits(condition.flags) != 0) return false;
    if (condition.operands.len != 2) return false;
    const pred = switch (condition.extra) {
        .cmp => |cmp| cmp,
        else => return false,
    };
    switch (pred) {
        .slt, .sle, .sgt, .sge, .ult, .ule, .ugt, .uge => {},
        else => return false,
    }

    const lhs = condition.operands[0];
    const rhs = condition.operands[1];
    var iv: *Value = undefined;
    var bound: *Value = undefined;
    var iv_on_left: bool = undefined;
    if (isHeaderParam(lhs, header) and isConstOp(rhs)) {
        iv = lhs;
        bound = rhs;
        iv_on_left = true;
    } else if (isHeaderParam(rhs, header) and isConstOp(lhs)) {
        iv = rhs;
        bound = lhs;
        iv_on_left = false;
    } else {
        return false;
    }
    if (!iv.ty.isInt() or !bound.ty.eql(iv.ty)) return false;
    const bound_bytes = constBytes(bound) orelse return false;
    const iv_index: usize = iv.param_index;
    if (iv_index >= header.params.items.len or header.params.items[iv_index] != iv) return false;

    if (iv_index >= outside.args.len) return false;
    const initial = outside.args[iv_index] orelse return false;
    if (!isConstOp(initial) or !initial.ty.eql(iv.ty)) return false;
    const initial_bytes = constBytes(initial) orelse return false;

    if (iv_index >= backedge.args.len) return false;
    const back_arg = backedge.args[iv_index] orelse return false;
    if (back_arg.op != .add and back_arg.op != .sub) return false;
    if (!back_arg.ty.isInt() or !back_arg.ty.eql(iv.ty)) return false;
    if (back_arg.secret or back_arg.frame_state.len != 0 or back_arg.trap_code != 0) return false;
    if (ir.flagsToBits(back_arg.flags) != 0) return false;
    if (back_arg.operands.len != 2) return false;
    if (back_arg.block == null or !loops_mod.contains(loop, back_arg.block.?.id)) return false;

    var step: *Value = undefined;
    if (back_arg.op == .sub) {
        if (back_arg.operands[0] != iv or !isConstOp(back_arg.operands[1])) return false;
        step = back_arg.operands[1];
    } else if (back_arg.operands[0] == iv and isConstOp(back_arg.operands[1])) {
        step = back_arg.operands[1];
    } else if (back_arg.operands[1] == iv and isConstOp(back_arg.operands[0])) {
        step = back_arg.operands[0];
    } else {
        return false;
    }
    if (!step.ty.eql(iv.ty)) return false;
    const step_bytes = constBytes(step) orelse return false;
    if (int_arith.allZero(step_bytes)) return false;

    const trips = try computeTripCount(
        temp,
        iv.ty,
        pred,
        iv_on_left,
        continuation_is_then,
        initial_bytes,
        bound_bytes,
        back_arg.op,
        step_bytes,
    ) orelse return false;

    var instruction_count: usize = 0;
    for (loop.blocks) |block_id| {
        const block = blocks_by_id[block_id] orelse return false;
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            instruction_count += 1;
            if (instruction_count > max_loop_instructions) return false;
            if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return false;
            if (isUnsupportedOp(value.op)) return false;
        }
    }

    if (hasOutsideUses(func, loop)) return false;

    const old_value_count: usize = @intCast(func.next_value_id);
    const old_block_count = blocks_by_id.len;
    const ctx_alloc = func.module.ctx.alloc;

    const header_clones = try temp.alloc(*Block, trips + 1);
    for (0..trips + 1) |index| {
        const clone = try func.createBlock(null);
        for (header.params.items) |param| {
            _ = try clone.addParam(param.ty, null);
        }
        header_clones[index] = clone;
    }

    const value_map = try temp.alloc(?*Value, old_value_count);
    const iter_clones = try temp.alloc(?*Block, old_block_count);

    var iteration: usize = 0;
    while (iteration < trips) : (iteration += 1) {
        @memset(value_map, null);
        @memset(iter_clones, null);

        for (loop.blocks) |block_id| {
            const original = blocks_by_id[block_id] orelse return error.InvalidEdge;
            if (original == header) {
                iter_clones[block_id] = header_clones[iteration];
            } else {
                iter_clones[block_id] = try createCloneBlock(func, original);
            }
        }

        for (loop.blocks) |block_id| {
            const original = blocks_by_id[block_id] orelse return error.InvalidEdge;
            const clone = iter_clones[block_id] orelse return error.InvalidEdge;
            for (original.params.items, clone.params.items) |orig_param, clone_param| {
                if (orig_param.id >= value_map.len) return error.InvalidOperand;
                value_map[orig_param.id] = clone_param;
            }
        }

        for (loop.blocks) |block_id| {
            const original = blocks_by_id[block_id] orelse return error.InvalidEdge;
            const clone = iter_clones[block_id] orelse return error.InvalidEdge;
            try createCloneInstructions(func, original, clone, value_map);
        }

        for (loop.blocks) |block_id| {
            const original = blocks_by_id[block_id] orelse return error.InvalidEdge;
            try linkCloneOperands(ctx_alloc, original, value_map);
        }

        for (loop.blocks) |block_id| {
            const original = blocks_by_id[block_id] orelse return error.InvalidEdge;
            const clone = iter_clones[block_id] orelse return error.InvalidEdge;
            const original_term = original.last orelse return error.InvalidEdge;
            if (original == header) {
                const target = continuation_edge.block;
                const mapped_target = try mappedTarget(
                    loop,
                    header,
                    header_clones[iteration + 1],
                    iter_clones,
                    target,
                );
                const edge = try buildMappedEdge(ctx_alloc, value_map, continuation_edge, mapped_target);
                try appendBr(func, clone, original_term.ty, edge, original_term.source_loc);
                continue;
            }

            switch (original_term.extra) {
                .br => |edge| {
                    const mapped_target = try mappedTarget(
                        loop,
                        header,
                        header_clones[iteration + 1],
                        iter_clones,
                        edge.block,
                    );
                    const mapped_edge = try buildMappedEdge(ctx_alloc, value_map, edge, mapped_target);
                    try appendBr(func, clone, original_term.ty, mapped_edge, original_term.source_loc);
                },
                .brif => |info| {
                    if (original_term.operands.len != 1) return error.InvalidEdge;
                    const cond_clone = mapValue(value_map, original_term.operands[0]);
                    const then_target = try mappedTarget(
                        loop,
                        header,
                        header_clones[iteration + 1],
                        iter_clones,
                        info.then_edge.block,
                    );
                    const else_target = try mappedTarget(
                        loop,
                        header,
                        header_clones[iteration + 1],
                        iter_clones,
                        info.else_edge.block,
                    );
                    const then_edge = try buildMappedEdge(ctx_alloc, value_map, info.then_edge, then_target);
                    const else_edge = try buildMappedEdge(ctx_alloc, value_map, info.else_edge, else_target);
                    try appendBrIf(func, clone, original_term.ty, cond_clone, then_edge, else_edge, original_term.source_loc);
                },
                else => return error.InvalidEdge,
            }
        }
    }

    @memset(value_map, null);
    const final_header = header_clones[trips];
    for (header.params.items, final_header.params.items) |orig_param, clone_param| {
        if (orig_param.id >= value_map.len) return error.InvalidOperand;
        value_map[orig_param.id] = clone_param;
    }
    try createCloneInstructions(func, header, final_header, value_map);
    try linkCloneOperands(ctx_alloc, header, value_map);
    const mapped_exit = try buildMappedEdge(ctx_alloc, value_map, exit_edge, exit_edge.block);
    try appendBr(func, final_header, header_term.ty, mapped_exit, header_term.source_loc);

    outside.block = header_clones[0];

    for (loop.blocks) |block_id| {
        const old = blocks_by_id[block_id] orelse continue;
        var cur = old.first;
        while (cur) |value| : (cur = value.next) {
            value.block = null;
        }
        for (old.params.items) |param| {
            param.block = null;
        }
        old.first = null;
        old.last = null;
        removeBlockFromFunction(func, old);
    }
    edit.compactValues(func);
    try edit.rebuildPreds(func);
    return true;
}

fn mappedTarget(
    loop: *const Loop,
    header: *Block,
    next_header: *Block,
    iter_clones: []const ?*Block,
    target: *Block,
) !*Block {
    if (target == header) return next_header;
    if (!loops_mod.contains(loop, target.id)) return error.InvalidEdge;
    if (target.id >= iter_clones.len) return error.InvalidEdge;
    return iter_clones[target.id] orelse return error.InvalidEdge;
}

pub fn createCloneBlock(func: *Function, original: *Block) !*Block {
    const clone = try func.createBlock(null);
    for (original.params.items) |param| {
        _ = try clone.addParam(param.ty, null);
    }
    return clone;
}

pub fn createCloneInstructions(
    func: *Function,
    original: *Block,
    clone: *Block,
    value_map: []?*Value,
) !void {
    var cur = original.first;
    while (cur) |value| : (cur = value.next) {
        if (value.isTerminator()) break;
        const cloned = try func.newValue(value.op, value.ty, &.{}, value.flags, value.extra);
        cloned.name = value.name;
        cloned.trap_code = value.trap_code;
        cloned.secret = value.secret;
        cloned.source_loc = value.source_loc;
        try func.appendInst(clone, cloned);
        if (value.id >= value_map.len) return error.InvalidOperand;
        value_map[value.id] = cloned;
    }
}

pub fn linkCloneOperands(
    alloc: std.mem.Allocator,
    original: *Block,
    value_map: []const ?*Value,
) !void {
    var cur = original.first;
    while (cur) |value| : (cur = value.next) {
        if (value.isTerminator()) break;
        if (value.id >= value_map.len) return error.InvalidOperand;
        const cloned = value_map[value.id] orelse return error.InvalidOperand;
        const operands = try alloc.alloc(*Value, value.operands.len);
        for (value.operands, 0..) |operand, index| {
            operands[index] = mapValue(value_map, operand);
        }
        cloned.operands = operands;
        if (value.frame_state.len > 0) {
            const frame_state = try alloc.alloc(*Value, value.frame_state.len);
            for (value.frame_state, 0..) |operand, index| {
                frame_state[index] = mapValue(value_map, operand);
            }
            cloned.frame_state = frame_state;
        }
    }
}

pub fn buildMappedEdge(
    alloc: std.mem.Allocator,
    value_map: []const ?*Value,
    edge: Edge,
    target: *Block,
) !Edge {
    if (edge.args.len != target.params.items.len) return error.InvalidEdge;
    const args = try alloc.alloc(?*Value, edge.args.len);
    for (edge.args, 0..) |maybe_arg, index| {
        const arg = maybe_arg orelse return error.InvalidEdge;
        args[index] = mapValue(value_map, arg);
    }
    return .{ .block = target, .args = args };
}

pub fn appendBr(func: *Function, block: *Block, void_ty: *const ir.Type, edge: Edge, loc: ?ir.SourceLoc) !void {
    const term = try func.newValue(.br, void_ty, &.{}, .{}, .{ .br = edge });
    term.source_loc = loc;
    try func.appendInst(block, term);
}

pub fn appendBrIf(
    func: *Function,
    block: *Block,
    void_ty: *const ir.Type,
    condition: *Value,
    then_edge: Edge,
    else_edge: Edge,
    loc: ?ir.SourceLoc,
) !void {
    const term = try func.newValue(
        .brif,
        void_ty,
        &.{condition},
        .{},
        .{ .brif = .{ .then_edge = then_edge, .else_edge = else_edge } },
    );
    term.source_loc = loc;
    try func.appendInst(block, term);
}

pub fn mapValue(value_map: []const ?*Value, value: *Value) *Value {
    const id: usize = @intCast(value.id);
    if (id < value_map.len) {
        if (value_map[id]) |mapped| return mapped;
    }
    return value;
}

pub fn removeBlockFromFunction(func: *Function, block: *Block) void {
    for (func.blocks.items, 0..) |candidate, index| {
        if (candidate == block) {
            _ = func.blocks.orderedRemove(index);
            return;
        }
    }
}

pub fn hasOutsideUses(func: *Function, loop: *const Loop) bool {
    for (func.blocks.items) |block| {
        if (loops_mod.contains(loop, block.id)) continue;
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            for (value.operands) |operand| {
                if (definedInLoop(operand, loop)) return true;
            }
            for (value.frame_state) |operand| {
                if (definedInLoop(operand, loop)) return true;
            }
            switch (value.extra) {
                .br => |edge| if (edgeUsesLoop(edge, loop)) return true,
                .brif => |info| {
                    if (edgeUsesLoop(info.then_edge, loop)) return true;
                    if (edgeUsesLoop(info.else_edge, loop)) return true;
                },
                else => {},
            }
        }
    }
    return false;
}

fn edgeUsesLoop(edge: Edge, loop: *const Loop) bool {
    for (edge.args) |maybe_arg| {
        const arg = maybe_arg orelse continue;
        if (definedInLoop(arg, loop)) return true;
    }
    return false;
}

pub fn definedInLoop(value: *const Value, loop: *const Loop) bool {
    const block = value.block orelse return false;
    return loops_mod.contains(loop, block.id);
}

fn computeTripCount(
    temp: std.mem.Allocator,
    ty: *const ir.Type,
    pred: ir.CmpPred,
    iv_on_left: bool,
    continue_on_true: bool,
    initial_bytes: []const u8,
    bound_bytes: []const u8,
    update_op: ir.Op,
    step_bytes: []const u8,
) !?usize {
    var current = try temp.dupe(u8, initial_bytes);
    var trips: usize = 0;

    while (true) {
        const holds = conditionHolds(ty, pred, iv_on_left, current, bound_bytes);
        if (holds != continue_on_true) return trips;
        if (trips == max_trip_count) return null;
        trips += 1;
        current = if (update_op == .add)
            try int_arith.addMod(temp, ty, current, step_bytes)
        else
            try int_arith.subMod(temp, ty, current, step_bytes);
    }
}

fn conditionHolds(
    ty: *const ir.Type,
    pred: ir.CmpPred,
    iv_on_left: bool,
    iv_bytes: []const u8,
    bound_bytes: []const u8,
) bool {
    const lhs = if (iv_on_left) iv_bytes else bound_bytes;
    const rhs = if (iv_on_left) bound_bytes else iv_bytes;
    const order = switch (pred) {
        .slt, .sle, .sgt, .sge => int_arith.compareSigned(ty, lhs, rhs),
        .ult, .ule, .ugt, .uge => int_arith.compareUnsigned(lhs, rhs),
        else => return false,
    };
    return switch (pred) {
        .slt, .ult => order == .lt,
        .sle, .ule => order != .gt,
        .sgt, .ugt => order == .gt,
        .sge, .uge => order != .lt,
        else => false,
    };
}

pub fn isUnsupportedOp(op: ir.Op) bool {
    return switch (op) {
        .call,
        .safepoint_poll,
        .alloca,
        .global_addr,
        .trap,
        .unreachable_,
        .ret,
        .check_bounds,
        .check_null,
        .add_ovf_s,
        .add_ovf_u,
        .sub_ovf_s,
        .sub_ovf_u,
        .mul_ovf_s,
        .mul_ovf_u,
        .add_trap_s,
        .add_trap_u,
        .sub_trap_s,
        .sub_trap_u,
        .mul_trap_s,
        .mul_trap_u,
        .udiv_safe,
        .sdiv_safe,
        .urem_safe,
        .srem_safe,
        => true,
        else => false,
    };
}

pub fn isHeaderParam(value: *const Value, header: *Block) bool {
    if (value.op != .param or value.block != header) return false;
    return !value.secret and value.frame_state.len == 0 and value.trap_code == 0;
}

pub fn isConstOp(value: *const Value) bool {
    if (value.op != .const_int) return false;
    if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return false;
    return constBytes(value) != null;
}

pub fn constBytes(value: *const Value) ?[]const u8 {
    return switch (value.extra) {
        .int_const => |bytes| bytes,
        else => null,
    };
}
