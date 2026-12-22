const std = @import("std");
const ir = @import("../ir/ir.zig");
const edit = @import("edit.zig");
const cfg = @import("cfg.zig");

const Value = ir.Value;
const Block = ir.Block;

pub fn threadJumps(temp: std.mem.Allocator, func: *ir.Function) !bool {
    if (func.entry == null) return false;

    var changed = false;
    var rounds: usize = 0;
    const limit = func.blocks.items.len + 1;

    while (rounds < limit) : (rounds += 1) {
        try edit.rebuildPreds(func);
        const threaded = try threadRound(func);
        if (!threaded) break;
        changed = true;
        _ = try cfg.simplifyCfg(temp, func);
    }

    return changed;
}

fn threadRound(func: *ir.Function) !bool {
    var changed = false;
    for (func.blocks.items) |block| {
        const term = block.last orelse continue;
        switch (term.extra) {
            .br => {
                if (try redirectEdge(func, block, term, .br)) changed = true;
            },
            .brif => {
                if (try redirectEdge(func, block, term, .then_)) changed = true;
                if (try redirectEdge(func, block, term, .else_)) changed = true;
            },
            else => {},
        }
    }
    return changed;
}

fn redirectEdge(func: *ir.Function, block: *Block, term: *Value, kind: ir.EdgeKind) !bool {
    const edge = func.edgePtr(term, kind) orelse return false;
    const intermediate = edge.block;

    if (!isThreadable(func, intermediate)) return false;
    if (!onlyPredecessor(intermediate, block)) return false;

    const intermediate_term = intermediate.last orelse return false;
    const out_edge = switch (intermediate_term.extra) {
        .br => |br_edge| br_edge,
        else => return false,
    };
    const target = out_edge.block;
    if (target == intermediate) return false;
    if (target == block) return false;

    if (edge.args.len != intermediate.params.items.len) return false;
    if (out_edge.args.len != target.params.items.len) return false;
    if (!argsMappable(intermediate, edge, out_edge)) return false;

    if (intermediate.params.items.len > 0) {
        if (intermediate.preds.items.len == 1) {
            for (intermediate.params.items, 0..) |param, index| {
                const replacement = edge.args[index] orelse return false;
                func.replaceAllUses(param, replacement);
            }
        } else if (!paramsUsedOnlyInTerminator(func, intermediate, intermediate_term)) {
            return false;
        }
    }

    const alloc = func.module.ctx.alloc;
    var new_args: []?*Value = &.{};
    if (out_edge.args.len > 0) {
        const args = try alloc.alloc(?*Value, out_edge.args.len);
        for (out_edge.args, 0..) |maybe_arg, index| {
            const arg = maybe_arg orelse return false;
            var mapped = arg;
            for (intermediate.params.items, 0..) |param, param_index| {
                if (arg != param) continue;
                mapped = edge.args[param_index] orelse return false;
                break;
            }
            args[index] = mapped;
        }
        new_args = args;
    }

    edge.block = target;
    edge.args = new_args;
    return true;
}

fn argsMappable(intermediate: *Block, in_edge: *const ir.Edge, out_edge: ir.Edge) bool {
    for (in_edge.args) |maybe_arg| {
        if (maybe_arg == null) return false;
    }
    for (out_edge.args) |maybe_arg| {
        const arg = maybe_arg orelse return false;
        var matched = false;
        for (intermediate.params.items, 0..) |param, index| {
            if (arg != param) continue;
            if (index >= in_edge.args.len) return false;
            if (in_edge.args[index] == null) return false;
            matched = true;
            break;
        }
        if (!matched and arg.block == intermediate) return false;
    }
    return true;
}

fn paramsUsedOnlyInTerminator(func: *ir.Function, block: *Block, terminator: *Value) bool {
    for (func.values.items) |v| {
        for (v.operands) |operand| {
            if (isBlockParam(operand, block)) return false;
        }
        for (v.frame_state) |operand| {
            if (isBlockParam(operand, block)) return false;
        }
        switch (v.extra) {
            .br => |edge| {
                if (v == terminator) continue;
                for (edge.args) |maybe_arg| {
                    const arg = maybe_arg orelse continue;
                    if (isBlockParam(arg, block)) return false;
                }
            },
            .brif => |info| {
                for (info.then_edge.args) |maybe_arg| {
                    const arg = maybe_arg orelse continue;
                    if (isBlockParam(arg, block)) return false;
                }
                for (info.else_edge.args) |maybe_arg| {
                    const arg = maybe_arg orelse continue;
                    if (isBlockParam(arg, block)) return false;
                }
            },
            else => {},
        }
    }
    return true;
}

fn isBlockParam(v: *const Value, block: *Block) bool {
    if (v.op != .param) return false;
    return v.block == block;
}

fn isThreadable(func: *ir.Function, block: *Block) bool {
    if (block == func.entry) return false;
    const first = block.first orelse return false;
    if (first != block.last) return false;
    if (first.op != .br) return false;
    if (first.operands.len != 0) return false;
    if (first.secret or first.frame_state.len != 0) return false;
    return first.extra == .br;
}

fn onlyPredecessor(block: *Block, pred: *Block) bool {
    if (block.preds.items.len == 0) return false;
    for (block.preds.items) |entry| {
        if (entry.block != pred) return false;
    }
    return true;
}
