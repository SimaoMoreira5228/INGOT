const std = @import("std");
const ir = @import("../../ir/mod.zig");
const loops_mod = @import("../../analysis/loops.zig");
const dominators = @import("../../analysis/dominators.zig");
const edit = @import("../../ir/edit.zig");
const unroll = @import("unroll.zig");
const loop_memory = @import("../../vec/loop/memory.zig");
const check_version = @import("check_version.zig");

const Value = ir.Value;
const Block = ir.Block;
const Edge = ir.Edge;
const Function = ir.Function;
const Loop = loops_mod.Loop;
const Loops = loops_mod.Loops;
const Dominators = dominators.Dominators;

pub const guard_prefix = "__ingot_rotate_guard";
const max_rotation_iterations: usize = 64;
const max_header_instructions: usize = 64;

const Match = struct {
    header: *Block,
    body: *Block,
    latch: *Block,
    condition: *Value,
    header_insts: []*Value,
    header_term: *Value,
    latch_term: *Value,
    outside_edge: *Edge,
    backedge_edge: *Edge,
    exit_edge: Edge,
    continue_is_then: bool,
};

pub fn rotateLoops(temp: std.mem.Allocator, func: *Function) !bool {
    if (func.entry == null) return false;
    if (func.gc_strategy != null) return false;

    var changed = false;
    var attempts: usize = 0;
    while (attempts < max_rotation_iterations) : (attempts += 1) {
        if (!try rotateOnce(temp, func)) break;
        changed = true;
    }
    return changed;
}

fn rotateOnce(temp: std.mem.Allocator, func: *Function) !bool {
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

    const escapes = try loops.escapes(temp, func);
    defer temp.free(escapes);

    for (loops.loops, escapes) |*loop, escape| {
        if (escape.any()) continue;
        const matched = try matchRotation(temp, func, loop, &dom, blocks_by_id) orelse continue;
        try performRotation(temp, func, matched);
        try edit.rebuildPreds(func);
        return true;
    }
    return false;
}

fn matchRotation(
    temp: std.mem.Allocator,
    func: *Function,
    loop: *const Loop,
    dom: *const Dominators,
    blocks_by_id: []?*Block,
) !?Match {
    if (loop.blocks.len < 2 or loop.blocks.len > unroll.max_loop_blocks) return null;
    if (loop.header_id >= blocks_by_id.len) return null;
    const header = blocks_by_id[loop.header_id] orelse return null;
    if (header == func.entry) return null;
    if (!dom.isReachable(header)) return null;
    if (header.params.items.len == 0) return null;

    for (loop.blocks) |block_id| {
        if (block_id >= blocks_by_id.len) return null;
        const block = blocks_by_id[block_id] orelse return null;
        if (block.name) |name| {
            if (std.mem.startsWith(u8, name, "__ingot_runtime_unroll")) return null;
            if (std.mem.startsWith(u8, name, loop_memory.marker_prefix)) return null;
            if (std.mem.startsWith(u8, name, "__ingot_bit_idiom")) return null;
            if (std.mem.startsWith(u8, name, check_version.fast_prefix)) return null;
        }
        if (!dom.dominatesId(header.id, block.id)) return null;
        if (block != header) {
            for (block.preds.items) |pred| {
                if (!loops_mod.contains(loop, pred.block.id)) return null;
            }
        }
    }

    const header_term = header.last orelse return null;
    if (header_term.op != .brif or header_term.operands.len != 1) return null;
    if (header_term.operands[0].block != header) return null;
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

    const body = continuation_edge.block;
    if (body == header or loops_mod.contains(loop, body.id) == false) return null;
    if (body.params.items.len != 0 or continuation_edge.args.len != 0) return null;
    if (body.preds.items.len != 1 or body.preds.items[0].block != header) return null;

    var outside_edge: ?*Edge = null;
    var outside_count: usize = 0;
    var backedge_edge: ?*Edge = null;
    var latch: ?*Block = null;
    var backedge_count: usize = 0;
    for (header.preds.items) |pred| {
        const term = pred.block.last orelse return null;
        const edge = func.edgePtr(term, pred.edge) orelse return null;
        if (edge.block != header) return null;
        if (loops_mod.contains(loop, pred.block.id)) {
            if (term.op != .br) return null;
            backedge_count += 1;
            backedge_edge = edge;
            latch = pred.block;
        } else {
            outside_count += 1;
            outside_edge = edge;
        }
    }
    if (outside_count != 1 or backedge_count != 1) return null;
    const outside = outside_edge orelse return null;
    const backedge = backedge_edge orelse return null;
    const latch_block = latch orelse return null;
    if (latch_block == header) return null;
    const latch_term = latch_block.last orelse return null;
    if (outside.args.len != header.params.items.len) return null;
    for (outside.args) |maybe| {
        if (maybe == null) return null;
    }
    if (backedge.args.len != header.params.items.len) return null;
    for (backedge.args) |maybe| {
        if (maybe == null) return null;
    }

    if (containsSecret(header_term.operands[0], 0)) return null;

    var header_insts: std.ArrayList(*Value) = .empty;
    defer header_insts.deinit(temp);
    var current = header.first;
    while (current) |value| : (current = value.next) {
        if (value == header_term) break;
        if (value.isTerminator()) return null;
        if (header_insts.items.len >= max_header_instructions) return null;
        if (!allowedHeaderInstruction(value)) return null;
        if (containsSecret(value, 0)) return null;
        try header_insts.append(temp, value);
    }
    if (current != header_term) return null;

    return .{
        .header = header,
        .body = body,
        .latch = latch_block,
        .condition = header_term.operands[0],
        .header_insts = try temp.dupe(*Value, header_insts.items),
        .header_term = header_term,
        .latch_term = latch_term,
        .outside_edge = outside,
        .backedge_edge = backedge,
        .exit_edge = exit_edge,
        .continue_is_then = continue_is_then,
    };
}

fn containsSecret(value: *const Value, depth: usize) bool {
    if (depth > 32) return true;
    if (value.secret) return true;
    for (value.operands) |operand| {
        if (containsSecret(operand, depth + 1)) return true;
    }
    return false;
}

fn allowedHeaderInstruction(value: *const Value) bool {
    if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return false;
    if (ir.flagsToBits(value.flags) != 0) return false;
    return switch (value.op) {
        .const_int, .const_float, .const_null, .icmp, .and_, .or_, .xor, .add, .sub, .mul, .select, .sext, .zext, .trunc, .bitcast, .freeze => true,
        .shl, .lshr, .ashr => blk: {
            if (value.operands.len != 2) break :blk false;
            if (!value.ty.isInt() or !value.operands[1].ty.eql(value.ty)) break :blk false;
            const amount = constAmount(value.operands[1]) orelse break :blk false;
            break :blk amount < value.ty.bits;
        },
        else => false,
    };
}

fn constAmount(value: *const Value) ?u64 {
    if (!unroll.isConstOp(value)) return null;
    const bytes = unroll.constBytes(value) orelse return null;
    const raw = ir.intConstToU64(bytes) orelse return null;
    return raw;
}

fn cloneHeaderInstructions(
    temp: std.mem.Allocator,
    func: *Function,
    destination: *Block,
    before: ?*Value,
    instructions: []const *Value,
    map: []?*Value,
) !void {
    for (instructions) |instruction| {
        const operands = try temp.alloc(*Value, instruction.operands.len);
        for (instruction.operands, 0..) |operand, index| {
            operands[index] = unroll.mapValue(map, operand);
        }
        const cloned = try func.newValue(instruction.op, instruction.ty, operands, instruction.flags, instruction.extra);
        cloned.source_loc = instruction.source_loc;
        cloned.secret = instruction.secret;
        if (before) |anchor| {
            edit.insertBefore(destination, anchor, cloned);
        } else {
            try func.appendInst(destination, cloned);
        }
        if (instruction.id >= map.len) return error.InvalidOperand;
        map[instruction.id] = cloned;
    }
}

fn copyEdgeArgs(alloc: std.mem.Allocator, args: []const ?*Value) ![]?*Value {
    const copy = try alloc.alloc(?*Value, args.len);
    @memcpy(copy, args);
    return copy;
}

fn mapEdgeArgs(alloc: std.mem.Allocator, args: []const ?*Value, map: []const ?*Value) ![]?*Value {
    const mapped = try alloc.alloc(?*Value, args.len);
    for (args, 0..) |maybe, index| {
        const arg = maybe orelse return error.InvalidEdge;
        mapped[index] = unroll.mapValue(map, arg);
    }
    return mapped;
}

fn appendRotatedBranch(
    func: *Function,
    block: *Block,
    void_ty: *const ir.Type,
    condition: *Value,
    continue_edge: Edge,
    exit_edge: Edge,
    continue_is_then: bool,
    loc: ?ir.SourceLoc,
) !void {
    if (continue_is_then) {
        try unroll.appendBrIf(func, block, void_ty, condition, continue_edge, exit_edge, loc);
    } else {
        try unroll.appendBrIf(func, block, void_ty, condition, exit_edge, continue_edge, loc);
    }
}

fn performRotation(temp: std.mem.Allocator, func: *Function, matched: Match) !void {
    const ctx_alloc = func.module.ctx.alloc;
    const void_ty = func.module.ctx.typeVoid() catch return error.OutOfMemory;
    const header = matched.header;
    const body = matched.body;
    const latch = matched.latch;
    const header_param_count = header.params.items.len;
    const q_params = try temp.alloc(*Value, header_param_count);
    for (header.params.items, 0..) |param, index| {
        q_params[index] = try body.addParam(param.ty, null);
    }

    const body_first = body.first orelse return error.InvalidEdge;
    for (matched.header_insts) |instruction| {
        edit.unlinkInstruction(header, instruction);
        edit.insertBefore(body, body_first, instruction);
    }
    var forwards: ir.Forwarding = .{};
    defer forwards.deinit(temp);
    for (header.params.items, q_params) |param, replacement| {
        try forwards.put(temp, param, replacement);
    }
    forwards.apply(func);

    const guard = try func.createBlock(null);
    guard.name = try std.fmt.allocPrint(ctx_alloc, "{s}_{d}", .{ guard_prefix, guard.id });

    const guard_map = try temp.alloc(?*Value, @intCast(func.next_value_id));
    defer temp.free(guard_map);
    @memset(guard_map, null);
    for (header.params.items, q_params, matched.outside_edge.args) |param, q_param, maybe_arg| {
        const arg = maybe_arg orelse return error.InvalidEdge;
        guard_map[param.id] = arg;
        guard_map[q_param.id] = arg;
    }
    try cloneHeaderInstructions(temp, func, guard, null, matched.header_insts, guard_map);
    const guard_condition = unroll.mapValue(guard_map, matched.condition);
    const guard_exit_args = try mapEdgeArgs(ctx_alloc, matched.exit_edge.args, guard_map);
    const initial_args = try copyEdgeArgs(ctx_alloc, matched.outside_edge.args);
    try appendRotatedBranch(
        func,
        guard,
        void_ty,
        guard_condition,
        .{ .block = body, .args = initial_args },
        .{ .block = matched.exit_edge.block, .args = guard_exit_args },
        matched.continue_is_then,
        matched.header_term.source_loc,
    );

    const latch_map = try temp.alloc(?*Value, @intCast(func.next_value_id));
    defer temp.free(latch_map);
    @memset(latch_map, null);
    const next_args = try copyEdgeArgs(ctx_alloc, matched.backedge_edge.args);
    for (q_params, next_args) |q_param, maybe_next| {
        const next = maybe_next orelse return error.InvalidEdge;
        latch_map[q_param.id] = next;
    }
    for (header.params.items, next_args) |param, maybe_next| {
        const next = maybe_next orelse return error.InvalidEdge;
        latch_map[param.id] = next;
    }
    try cloneHeaderInstructions(temp, func, latch, matched.latch_term, matched.header_insts, latch_map);
    const latch_condition = unroll.mapValue(latch_map, matched.condition);
    const latch_exit_args = try mapEdgeArgs(ctx_alloc, matched.exit_edge.args, latch_map);
    const latch_loc = matched.latch_term.source_loc;
    edit.unlinkInstruction(latch, matched.latch_term);
    matched.latch_term.block = null;
    try appendRotatedBranch(
        func,
        latch,
        void_ty,
        latch_condition,
        .{ .block = body, .args = next_args },
        .{ .block = matched.exit_edge.block, .args = latch_exit_args },
        matched.continue_is_then,
        latch_loc,
    );

    const empty_args = try ctx_alloc.alloc(?*Value, 0);
    matched.outside_edge.* = .{ .block = guard, .args = empty_args };

    edit.unlinkInstruction(header, matched.header_term);
    matched.header_term.block = null;
    for (header.params.items) |param| {
        param.block = null;
        param.param_index = 0;
    }
    header.first = null;
    header.last = null;
    unroll.removeBlockFromFunction(func, header);

    edit.compactValues(func);
    try edit.rebuildPreds(func);
}
