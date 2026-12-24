const std = @import("std");
const ir = @import("../../ir/mod.zig");
const int_arith = @import("../../ir/int_arith.zig");
const loops_mod = @import("../../analysis/loops.zig");
const dominators = @import("../../analysis/dominators.zig");
const unroll = @import("unroll.zig");
const loop_memory = @import("../../vec/loop/memory.zig");
const unswitch = @import("unswitch.zig");
const check_version = @import("check_version.zig");

const Value = ir.Value;
const Block = ir.Block;
const Edge = ir.Edge;
const Function = ir.Function;
const Loop = loops_mod.Loop;
const Loops = loops_mod.Loops;
const Dominators = dominators.Dominators;
const CmpPred = ir.CmpPred;

pub const marker_prefix = "__ingot_runtime_unroll";

pub const Canonical = struct {
    header: *Block,
    iv: *Value,
    iv_index: usize,
    bound: *Value,
    iv_on_left: bool,
    pred: CmpPred,
    continue_on_true: bool,
    update_op: ir.Op,
    step_bytes: []const u8,
    outside_edge: *Edge,
    backedge: *Edge,
    continuation_edge: *Edge,
    exit_edge: *Edge,
    condition_ty: *const ir.Type,
    instruction_count: usize,
};

pub fn hasUnsupportedOutsideUses(func: *Function, loop: *const Loop, header: *Block) bool {
    for (func.blocks.items) |block| {
        if (loops_mod.contains(loop, block.id)) continue;
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            for (value.operands) |operand| {
                if (isLoopNonHeaderValue(operand, loop, header)) return true;
            }
            for (value.frame_state) |operand| {
                if (isLoopNonHeaderValue(operand, loop, header)) return true;
            }
            switch (value.extra) {
                .br => |edge| if (edgeUsesNonHeader(edge, loop, header)) return true,
                .brif => |info| {
                    if (edgeUsesNonHeader(info.then_edge, loop, header)) return true;
                    if (edgeUsesNonHeader(info.else_edge, loop, header)) return true;
                },
                else => {},
            }
        }
    }
    return false;
}

fn edgeUsesNonHeader(edge: Edge, loop: *const Loop, header: *Block) bool {
    for (edge.args) |maybe_arg| {
        const arg = maybe_arg orelse continue;
        if (isLoopNonHeaderValue(arg, loop, header)) return true;
    }
    return false;
}

fn isLoopNonHeaderValue(value: *const Value, loop: *const Loop, header: *Block) bool {
    const block = value.block orelse return false;
    if (!loops_mod.contains(loop, block.id)) return false;
    return block != header;
}

pub fn analyzeCanonical(
    func: *Function,
    loop: *const Loop,
    loops: *const Loops,
    dom: *const Dominators,
    blocks_by_id: []?*Block,
) ?Canonical {
    if (loop.blocks.len == 0 or loop.blocks.len > unroll.max_loop_blocks) return null;
    if (loop.parent != null) return null;
    if (loop.header_id >= blocks_by_id.len) return null;
    const header = blocks_by_id[loop.header_id] orelse return null;
    if (header == func.entry) return null;

    for (loop.blocks) |block_id| {
        if (block_id >= blocks_by_id.len) return null;
        const block = blocks_by_id[block_id] orelse return null;
        if (block.name) |name| {
            if (std.mem.startsWith(u8, name, marker_prefix)) return null;
            if (std.mem.startsWith(u8, name, loop_memory.marker_prefix)) return null;
            if (std.mem.startsWith(u8, name, unswitch.clone_prefix)) return null;
            if (std.mem.startsWith(u8, name, check_version.fast_prefix)) return null;
        }
        if (!dom.dominatesId(header.id, block.id)) return null;
    }
    for (loops.loops) |other| {
        if (other.header_id == loop.header_id) continue;
        if (loops_mod.contains(loop, other.header_id)) return null;
    }

    var outside_edge: ?*Edge = null;
    var backedge: ?*Edge = null;
    for (header.preds.items) |pred| {
        const term = pred.block.last orelse return null;
        const edge = func.edgePtr(term, pred.edge) orelse return null;
        if (edge.block != header) return null;
        if (loops_mod.contains(loop, pred.block.id)) {
            if (backedge != null) return null;
            backedge = edge;
        } else {
            if (outside_edge != null) return null;
            outside_edge = edge;
        }
    }
    const outside = outside_edge orelse return null;
    const back = backedge orelse return null;

    for (loop.blocks) |block_id| {
        if (block_id >= blocks_by_id.len) return null;
        const block = blocks_by_id[block_id] orelse return null;
        if (block == header) continue;

        for (block.preds.items) |pred| {
            if (!loops_mod.contains(loop, pred.block.id)) return null;
        }
        const term = block.last orelse return null;
        switch (term.extra) {
            .br => |edge| {
                if (!loops_mod.contains(loop, edge.block.id)) return null;
            },
            .brif => |info| {
                if (!loops_mod.contains(loop, info.then_edge.block.id)) return null;
                if (!loops_mod.contains(loop, info.else_edge.block.id)) return null;
            },
            else => return null,
        }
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

    const continue_on_true = then_in;
    const continuation_kind: ir.EdgeKind = if (then_in) .then_ else .else_;
    const exit_kind: ir.EdgeKind = if (then_in) .else_ else .then_;
    const continuation_edge = func.edgePtr(header_term, continuation_kind) orelse return null;
    const exit_edge = func.edgePtr(header_term, exit_kind) orelse return null;
    if (loops_mod.contains(loop, exit_edge.block.id)) return null;

    const unwrapped = unwrapCondition(header_term.operands[0], header) orelse return null;
    const condition = unwrapped.condition;
    const inner_pred = switch (condition.extra) {
        .cmp => |cmp| cmp,
        else => return null,
    };
    const raw_pred = if (unwrapped.invert) negatePred(inner_pred) else inner_pred;
    switch (raw_pred) {
        .slt, .sle, .sgt, .sge, .ult, .ule, .ugt, .uge => {},
        else => return null,
    }

    const lhs = condition.operands[0];
    const rhs = condition.operands[1];
    var iv: *Value = undefined;
    var bound: *Value = undefined;
    var iv_on_left = false;
    if (unroll.isHeaderParam(lhs, header) and !unroll.definedInLoop(rhs, loop)) {
        iv = lhs;
        bound = rhs;
        iv_on_left = true;
    } else if (unroll.isHeaderParam(rhs, header) and !unroll.definedInLoop(lhs, loop)) {
        iv = rhs;
        bound = lhs;
        iv_on_left = false;
    } else {
        return null;
    }
    if (!iv.ty.isInt() or !bound.ty.eql(iv.ty)) return null;
    if (bound.secret or bound.frame_state.len != 0 or bound.trap_code != 0) return null;
    if (bound.block) |bound_block| {
        if (!dom.dominatesId(bound_block.id, header.id)) return null;
    }

    const iv_index: usize = iv.param_index;
    if (iv_index >= header.params.items.len or header.params.items[iv_index] != iv) return null;
    if (outside.args.len != header.params.items.len) return null;
    for (outside.args) |maybe_arg| {
        if (maybe_arg == null) return null;
    }
    if (back.args.len != header.params.items.len) return null;
    for (back.args) |maybe_arg| {
        if (maybe_arg == null) return null;
    }

    const back_arg = back.args[iv_index] orelse return null;
    if (back_arg.op != .add and back_arg.op != .sub) return null;
    if (!back_arg.ty.isInt() or !back_arg.ty.eql(iv.ty)) return null;
    if (back_arg.secret or back_arg.frame_state.len != 0 or back_arg.trap_code != 0) return null;
    if (ir.flagsToBits(back_arg.flags) != 0) return null;
    if (back_arg.operands.len != 2) return null;
    if (back_arg.block == null or !loops_mod.contains(loop, back_arg.block.?.id)) return null;

    var step: *Value = undefined;
    if (back_arg.op == .sub) {
        if (back_arg.operands[0] != iv or !unroll.isConstOp(back_arg.operands[1])) return null;
        step = back_arg.operands[1];
    } else if (back_arg.operands[0] == iv and unroll.isConstOp(back_arg.operands[1])) {
        step = back_arg.operands[1];
    } else if (back_arg.operands[1] == iv and unroll.isConstOp(back_arg.operands[0])) {
        step = back_arg.operands[0];
    } else {
        return null;
    }
    if (!step.ty.eql(iv.ty)) return null;
    const step_bytes = unroll.constBytes(step) orelse return null;
    if (int_arith.allZero(step_bytes)) return null;

    var instruction_count: usize = 0;
    for (loop.blocks) |block_id| {
        const block = blocks_by_id[block_id] orelse return null;
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            instruction_count += 1;
            if (instruction_count > unroll.max_loop_instructions) return null;
            if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return null;
            if (unroll.isUnsupportedOp(value.op)) return null;
        }
    }
    if (hasUnsupportedOutsideUses(func, loop, header)) return null;

    return .{
        .header = header,
        .iv = iv,
        .iv_index = iv_index,
        .bound = bound,
        .iv_on_left = iv_on_left,
        .pred = raw_pred,
        .continue_on_true = continue_on_true,
        .update_op = back_arg.op,
        .step_bytes = step_bytes,
        .outside_edge = outside,
        .backedge = back,
        .continuation_edge = continuation_edge,
        .exit_edge = exit_edge,
        .condition_ty = condition.ty,
        .instruction_count = instruction_count,
    };
}

const UnwrappedCondition = struct {
    condition: *Value,
    invert: bool,
};

fn unwrapCondition(start: *Value, header: *Block) ?UnwrappedCondition {
    var current = start;
    var invert = false;
    var depth: usize = 0;
    while (depth < 4) : (depth += 1) {
        if (current.op != .icmp or current.block != header) return null;
        if (current.secret or current.frame_state.len != 0 or current.trap_code != 0) return null;
        if (ir.flagsToBits(current.flags) != 0) return null;
        if (current.operands.len != 2) return null;
        const pred = switch (current.extra) {
            .cmp => |cmp| cmp,
            else => return null,
        };
        if (pred != .eq and pred != .ne) return .{ .condition = current, .invert = invert };

        const lhs = current.operands[0];
        const rhs = current.operands[1];
        var side: ?*Value = null;
        if (isZeroConstOf(rhs, lhs.ty)) {
            side = lhs;
        } else if (isZeroConstOf(lhs, rhs.ty)) {
            side = rhs;
        }
        const maybe_side = side orelse return .{ .condition = current, .invert = invert };
        if (maybe_side.block != header) return .{ .condition = current, .invert = invert };
        if (maybe_side.secret or maybe_side.frame_state.len != 0 or maybe_side.trap_code != 0) return null;
        if (ir.flagsToBits(maybe_side.flags) != 0) return null;
        const is_conversion = switch (maybe_side.op) {
            .zext, .trunc, .bitcast => true,
            else => false,
        };
        if (!is_conversion or maybe_side.operands.len != 1) {
            return .{ .condition = current, .invert = invert };
        }
        const inner = maybe_side.operands[0];
        if (inner.op != .icmp or !inner.ty.isInt() or inner.ty.bits != 1) {
            return .{ .condition = current, .invert = invert };
        }
        if (pred == .eq) invert = !invert;
        current = inner;
    }
    return null;
}

fn isZeroConstOf(value: *const Value, ty: *const ir.Type) bool {
    if (!unroll.isConstOp(value)) return false;
    if (!value.ty.eql(ty)) return false;
    const bytes = unroll.constBytes(value) orelse return false;
    return int_arith.allZero(bytes);
}

pub fn negatePred(pred: CmpPred) CmpPred {
    return switch (pred) {
        .slt => .sge,
        .sle => .sgt,
        .sgt => .sle,
        .sge => .slt,
        .ult => .uge,
        .ule => .ugt,
        .ugt => .ule,
        .uge => .ult,
        else => pred,
    };
}
