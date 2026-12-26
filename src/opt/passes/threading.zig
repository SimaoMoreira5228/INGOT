const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");
const cfg = @import("cfg.zig");
const loops_mod = @import("../../analysis/loops.zig");

const Value = ir.Value;
const Block = ir.Block;
const Edge = ir.Edge;

const max_phi_instructions: usize = 8;
const max_phi_preds: usize = 8;
const max_phi_values: usize = max_phi_instructions + 1;

pub fn threadJumps(temp: std.mem.Allocator, func: *ir.Function) !bool {
    if (func.entry == null) return false;

    var changed = false;
    var rounds: usize = 0;
    const limit = func.blocks.items.len + 1;

    while (rounds < limit) : (rounds += 1) {
        try edit.rebuildPreds(func);
        var round_changed = false;
        if (try threadRound(temp, func)) round_changed = true;
        if (try splitPhiBranch(temp, func)) round_changed = true;
        if (!round_changed) break;
        changed = true;
        _ = try cfg.simplifyCfg(temp, func);
    }

    return changed;
}

fn mapValue(value: *Value, old_values: []const *Value, new_values: []const *Value) *Value {
    for (old_values, new_values) |candidate, replacement| {
        if (value == candidate) return replacement;
    }
    return value;
}

fn splitPhiBranch(temp: std.mem.Allocator, func: *ir.Function) !bool {
    try edit.rebuildPreds(func);
    const entry = func.entry orelse return false;
    const alloc = func.module.ctx.alloc;

    var loops = loops_mod.Loops.compute(temp, func) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingEntry => return false,
    };
    defer loops.deinit();

    for (func.blocks.items) |join| {
        if (join == entry) continue;
        if (join.params.items.len != 1) continue;
        var is_loop_header = false;
        for (loops.loops) |loop| {
            if (loop.header_id == join.id) {
                is_loop_header = true;
                break;
            }
        }
        if (is_loop_header) continue;
        if (join.preds.items.len < 2 or join.preds.items.len > max_phi_preds) continue;
        const term = join.last orelse continue;
        if (term.op != .brif or term.operands.len != 1) continue;
        const info = switch (term.extra) {
            .brif => |branch| branch,
            else => continue,
        };
        if (info.then_edge.args.len != 0 or info.else_edge.args.len != 0) continue;
        if (info.then_edge.block == join or info.else_edge.block == join) continue;

        var instruction_count: usize = 0;
        var cloneable = true;
        var cur = join.first;
        while (cur) |value| {
            if (value == term) break;
            instruction_count += 1;
            if (instruction_count >= max_phi_values) {
                cloneable = false;
                break;
            }
            if (value.op == .param or !value.op.isPure()) {
                cloneable = false;
                break;
            }
            if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) {
                cloneable = false;
                break;
            }
            if (value.flags.volatile_) {
                cloneable = false;
                break;
            }
            cur = value.next;
        }
        if (!cloneable or cur != term or definitionsEscape(func, join)) continue;

        var edges_ok = true;
        for (join.preds.items) |pred| {
            const pred_term = pred.block.last orelse {
                edges_ok = false;
                break;
            };
            const edge = func.edgePtr(pred_term, pred.edge) orelse {
                edges_ok = false;
                break;
            };
            if (edge.block != join or edge.args.len != 1 or edge.args[0] == null) {
                edges_ok = false;
                break;
            }
        }
        if (!edges_ok) continue;

        const param = join.params.items[0];
        for (join.preds.items) |pred| {
            const pred_term = pred.block.last orelse continue;
            const edge = func.edgePtr(pred_term, pred.edge) orelse continue;
            const incoming = edge.args[0] orelse continue;

            const clone = try func.createBlock(null);
            clone.name = try std.fmt.allocPrint(alloc, "{s}_thread_{d}", .{ join.name orelse "block", clone.id });

            var old_values: [max_phi_values]*Value = undefined;
            var new_values: [max_phi_values]*Value = undefined;
            var mapped: usize = 0;
            old_values[mapped] = param;
            new_values[mapped] = incoming;
            mapped += 1;

            var inst = join.first;
            while (inst) |old| : (inst = old.next) {
                if (old == term) break;
                const operands = try alloc.alloc(*Value, old.operands.len);
                for (old.operands, 0..) |operand, index| {
                    operands[index] = mapValue(operand, old_values[0..mapped], new_values[0..mapped]);
                }
                const cloned = try func.newValue(old.op, old.ty, operands, old.flags, old.extra);
                cloned.source_loc = old.source_loc;
                try func.appendInst(clone, cloned);
                old_values[mapped] = old;
                new_values[mapped] = cloned;
                mapped += 1;
            }

            const condition = mapValue(term.operands[0], old_values[0..mapped], new_values[0..mapped]);
            const then_edge = Edge{ .block = info.then_edge.block, .args = info.then_edge.args };
            const else_edge = Edge{ .block = info.else_edge.block, .args = info.else_edge.args };
            const branch = try func.newValue(
                .brif,
                term.ty,
                &.{condition},
                .{},
                .{ .brif = .{ .then_edge = then_edge, .else_edge = else_edge } },
            );
            branch.source_loc = term.source_loc;
            try func.appendInst(clone, branch);

            edge.block = clone;
            edge.args = &.{};
        }
        return true;
    }
    return false;
}

// NOTE: a clone per predecessor cannot stand in for definitions that other blocks still name.
fn definitionsEscape(func: *ir.Function, block: *Block) bool {
    for (func.values.items) |user| {
        if (user.block == null or user.block == block) continue;
        for (user.operands) |operand| {
            if (operand.block == block) return true;
        }
        for (user.frame_state) |operand| {
            if (operand.block == block) return true;
        }
        var edges = user.edges();
        while (edges.next()) |edge| {
            for (edge.args) |maybe_arg| {
                const arg = maybe_arg orelse continue;
                if (arg.block == block) return true;
            }
        }
    }
    return false;
}

// NOTE: parameters that are replaced wait in a map, so that a round walks the function once however
// many edges it redirects.
const Forwards = std.AutoHashMapUnmanaged(*Value, *Value);

fn flush(func: *ir.Function, forwards: *Forwards) void {
    if (forwards.count() == 0) return;
    func.replaceAllUsesMapped(forwards);
    forwards.clearRetainingCapacity();
}

fn resolveArgs(forwards: *const Forwards, args: []?*Value) void {
    for (args) |*arg| {
        while (forwards.get(arg.* orelse break)) |replacement| arg.* = replacement;
    }
}

fn threadRound(temp: std.mem.Allocator, func: *ir.Function) !bool {
    var forwards: Forwards = .empty;
    defer forwards.deinit(temp);
    var changed = false;
    for (func.blocks.items) |block| {
        const term = block.last orelse continue;
        switch (term.extra) {
            .br => {
                if (try redirectEdge(temp, func, &forwards, block, term, .br)) changed = true;
            },
            .brif => {
                if (try redirectEdge(temp, func, &forwards, block, term, .then_)) changed = true;
                if (try redirectEdge(temp, func, &forwards, block, term, .else_)) changed = true;
            },
            else => {},
        }
    }
    flush(func, &forwards);
    return changed;
}

fn redirectEdge(
    temp: std.mem.Allocator,
    func: *ir.Function,
    forwards: *Forwards,
    block: *Block,
    term: *Value,
    kind: ir.EdgeKind,
) !bool {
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

    resolveArgs(forwards, edge.args);
    resolveArgs(forwards, out_edge.args);
    if (edge.args.len != intermediate.params.items.len) return false;
    if (out_edge.args.len != target.params.items.len) return false;
    if (!argsMappable(intermediate, edge, out_edge)) return false;

    if (intermediate.params.items.len > 0) {
        if (intermediate.preds.items.len == 1) {
            for (intermediate.params.items, 0..) |param, index| {
                const replacement = edge.args[index] orelse return false;
                if (param != replacement) try forwards.put(temp, param, replacement);
            }
        } else {
            flush(func, forwards);
            if (!paramsUsedOnlyInTerminator(func, intermediate, intermediate_term)) return false;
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
            while (forwards.get(mapped)) |replacement| mapped = replacement;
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
