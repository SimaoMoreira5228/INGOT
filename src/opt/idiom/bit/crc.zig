const std = @import("std");
const ir = @import("../../../ir/mod.zig");
const loops_mod = @import("../../../analysis/loops.zig");
const edit = @import("../../../ir/edit.zig");
const cfg = @import("../../passes/cfg.zig");
const pattern = @import("pattern.zig");
const linear = @import("linear.zig");
const Evaluator = @import("evaluate.zig").Evaluator;

const Value = ir.Value;
const Block = ir.Block;
const Edge = ir.Edge;
const Function = ir.Function;
const Loop = loops_mod.Loop;
const Loops = loops_mod.Loops;

const max_table_bytes = 16 * 1024;
// NOTE: smaller functions are CRC-like by chance and cheap as they are.
const min_index_bits = 4;

const Output = struct {
    value: *Value,
    plan: linear.Plan,
};

// NOTE: replaces a CRC loop, or any loop computing an affine function over GF(2) like one, with table lookups.
pub fn recognizeOnce(temp: std.mem.Allocator, func: *Function) std.mem.Allocator.Error!bool {
    try edit.rebuildPreds(func);
    var loops = Loops.compute(temp, func) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingEntry => return false,
    };
    defer loops.deinit();
    if (loops.loops.len == 0) return false;

    const blocks_by_id = try temp.alloc(?*Block, func.next_block_id);
    @memset(blocks_by_id, null);
    for (func.blocks.items) |block| {
        blocks_by_id[block.id] = block;
    }

    for (loops.loops) |*loop| {
        if (!isInnermost(loop, &loops)) continue;
        if (try rewriteLoop(temp, func, loop, blocks_by_id)) return true;
    }
    return false;
}

fn isInnermost(loop: *const Loop, loops: *const Loops) bool {
    for (loops.loops) |other| {
        if (other.header_id != loop.header_id and loops_mod.contains(loop, other.header_id)) return false;
    }
    return true;
}

fn preheaderEdge(func: *Function, loop: *const Loop, header: *Block) ?*Edge {
    var found: ?*Edge = null;
    for (header.preds.items) |pred| {
        if (loops_mod.contains(loop, pred.block.id)) continue;
        if (found != null) return null;
        const term = pred.block.last orelse return null;
        found = func.edgePtr(term, pred.edge) orelse return null;
    }
    return found;
}

fn isDefinedIn(value: *const Value, loop: *const Loop) bool {
    const block = value.block orelse return false;
    return loops_mod.contains(loop, block.id);
}

// NOTE: a loop without XOR is no CRC.
fn collectInputs(
    evaluator: *Evaluator,
    preheader: *const Edge,
    blocks_by_id: []?*Block,
) !bool {
    for (preheader.args) |arg| {
        try evaluator.addInput(arg orelse return false);
    }
    var has_xor = false;
    for (evaluator.loop.blocks) |block_id| {
        const block = blocks_by_id[block_id] orelse return false;
        var current = block.first;
        while (current) |value| : (current = value.next) {
            if (value.op == .xor) has_xor = true;
            for (value.operands) |operand| {
                if (!isDefinedIn(operand, evaluator.loop)) try evaluator.addInput(operand);
            }
            var value_edges = value.edges();
            while (value_edges.next()) |edge| {
                for (edge.args) |maybe| {
                    const arg = maybe orelse return false;
                    if (!isDefinedIn(arg, evaluator.loop)) try evaluator.addInput(arg);
                }
            }
        }
    }
    return has_xor;
}

fn addOutput(temp: std.mem.Allocator, outputs: *std.ArrayList(*Value), value: *Value, loop: *const Loop) !void {
    if (!isDefinedIn(value, loop)) return;
    if (std.mem.findScalar(*Value, outputs.items, value) != null) return;
    try outputs.append(temp, value);
}

// NOTE: the values of the loop that are used after it.
fn collectOutputs(
    temp: std.mem.Allocator,
    func: *Function,
    loop: *const Loop,
    exit_edge: *const Edge,
) !?std.ArrayList(*Value) {
    var outputs: std.ArrayList(*Value) = .empty;
    for (exit_edge.args) |maybe| {
        try addOutput(temp, &outputs, maybe orelse return null, loop);
    }
    for (func.blocks.items) |block| {
        if (loops_mod.contains(loop, block.id)) continue;
        var current = block.first;
        while (current) |value| : (current = value.next) {
            for (value.operands) |operand| {
                try addOutput(temp, &outputs, operand, loop);
            }
            for (value.frame_state) |operand| {
                try addOutput(temp, &outputs, operand, loop);
            }
            var value_edges = value.edges();
            while (value_edges.next()) |edge| {
                for (edge.args) |maybe| {
                    const arg = maybe orelse continue;
                    try addOutput(temp, &outputs, arg, loop);
                }
            }
        }
    }
    return outputs;
}

fn rewriteLoop(
    temp: std.mem.Allocator,
    func: *Function,
    loop: *const Loop,
    blocks_by_id: []?*Block,
) std.mem.Allocator.Error!bool {
    const header = blocks_by_id[loop.header_id] orelse return false;
    if (header == func.entry) return false;
    const preheader = preheaderEdge(func, loop, header) orelse return false;

    var evaluator = Evaluator{ .temp = temp, .func = func, .loop = loop };
    const relevant = collectInputs(&evaluator, preheader, blocks_by_id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unsupported => return false,
    };
    if (!relevant) return false;
    const exit_edge = evaluator.run(preheader) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unsupported => return false,
    };

    const values = (try collectOutputs(temp, func, loop, exit_edge)) orelse return false;
    const outputs = try temp.alloc(Output, values.items.len);
    var table_bytes: usize = 0;
    var cost: usize = 0;
    var uses_table = false;
    for (values.items, outputs) |value, *output| {
        const word = evaluator.words.get(value) orelse return false;
        const planned = (try linear.plan(temp, word, value.ty.bits, evaluator.inputs.items)) orelse return false;
        output.* = .{ .value = value, .plan = planned };
        cost += planned.cost();
        if (planned.index_bits == 0) continue;
        table_bytes += planned.tableBytes();
        if (planned.index_bits >= min_index_bits) uses_table = true;
    }
    if (!uses_table or table_bytes > max_table_bytes) return false;
    if (2 * cost >= evaluator.executed) return false;

    return replaceLoop(temp, func, loop, preheader, exit_edge, &evaluator, outputs);
}

fn replaceLoop(
    temp: std.mem.Allocator,
    func: *Function,
    loop: *const Loop,
    preheader: *Edge,
    exit_edge: *const Edge,
    evaluator: *const Evaluator,
    outputs: []const Output,
) std.mem.Allocator.Error!bool {
    const alloc = func.module.ctx.alloc;
    const term = preheader.block.last orelse return false;
    const loc = term.source_loc;
    const entry = try func.createBlock(null);
    var emitter = linear.Emitter{
        .builder = .{ .func = func, .block = entry, .before = null },
        .inputs = evaluator.inputs.items,
        .loc = loc,
    };

    const replacements = try temp.alloc(*Value, outputs.len);
    for (outputs, replacements) |*output, *replacement| {
        replacement.* = (try emitter.emit(temp, &output.plan, output.value.ty)) orelse {
            _ = try cfg.removeUnreachable(temp, func);
            return false;
        };
    }

    const exit_args = try alloc.dupe(?*Value, exit_edge.args);
    for (exit_args) |*arg| {
        for (outputs, replacements) |output, replacement| {
            if (arg.* == output.value) {
                arg.* = replacement;
                break;
            }
        }
    }
    for (outputs, replacements) |output, replacement| {
        pattern.replaceOutsideUses(func, loop, output.value, replacement);
    }

    const exit_block = exit_edge.block;
    preheader.* = .{ .block = entry, .args = try pattern.zeroArgs(func) };
    try emitter.builder.branch(.{ .block = exit_block, .args = exit_args }, loc);
    _ = try cfg.removeUnreachable(temp, func);
    try edit.rebuildPreds(func);
    return true;
}
