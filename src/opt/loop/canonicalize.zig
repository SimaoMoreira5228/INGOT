const std = @import("std");
const ir = @import("../../ir/mod.zig");
const loops_mod = @import("../../analysis/loops.zig");
const dominators = @import("../../analysis/dominators.zig");
const edit = @import("../../ir/edit.zig");
const unroll = @import("unroll.zig");

const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;
const Loop = loops_mod.Loop;
const Loops = loops_mod.Loops;

pub const preheader_prefix = "__ingot_preheader";
pub const latch_prefix = "__ingot_latch";
const max_iterations: usize = 256;

pub fn canonicalizeLoops(temp: std.mem.Allocator, func: *Function) !bool {
    if (func.entry == null) return false;
    var changed = false;
    var attempts: usize = 0;
    while (attempts < max_iterations) : (attempts += 1) {
        if (!try canonicalizeOnce(temp, func)) break;
        changed = true;
    }
    return changed;
}

fn canonicalizeOnce(temp: std.mem.Allocator, func: *Function) !bool {
    try edit.rebuildPreds(func);

    var loops = Loops.compute(temp, func) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingEntry => return false,
    };
    defer loops.deinit();
    if (loops.loops.len == 0) return false;

    var dom = dominators.Dominators.compute(temp, func) catch |err| switch (err) {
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
        if (loop.header_id >= blocks_by_id.len) continue;
        const header = blocks_by_id[loop.header_id] orelse continue;
        if (header == func.entry) continue;
        if (!dom.isReachable(header)) continue;

        if (try splitPreheader(func, loop, header)) return true;
        if (try splitLatch(func, loop, header)) return true;
    }
    return false;
}

fn splitPreheader(func: *Function, loop: *const Loop, header: *Block) !bool {
    var outside_count: usize = 0;
    for (header.preds.items) |pred| {
        if (!loops_mod.contains(loop, pred.block.id)) outside_count += 1;
    }
    if (outside_count <= 1) return false;

    const preheader = try func.createBlock(null);
    preheader.name = try std.fmt.allocPrint(func.module.ctx.alloc, "{s}_{d}", .{ preheader_prefix, preheader.id });
    for (header.params.items) |param| {
        _ = try preheader.addParam(param.ty, null);
    }

    for (header.preds.items) |pred| {
        if (loops_mod.contains(loop, pred.block.id)) continue;
        const term = pred.block.last orelse continue;
        const edge = func.edgePtr(term, pred.edge) orelse continue;
        if (edge.block != header) continue;
        edge.block = preheader;
    }

    const args = try func.module.ctx.alloc.alloc(?*Value, preheader.params.items.len);
    for (preheader.params.items, 0..) |param, index| {
        args[index] = param;
    }
    const header_term = header.last orelse unreachable;
    try unroll.appendBr(func, preheader, header_term.ty, .{ .block = header, .args = args }, header_term.source_loc);
    return true;
}

fn splitLatch(func: *Function, loop: *const Loop, header: *Block) !bool {
    var inside_count: usize = 0;
    var inside_pred: ?ir.Pred = null;
    for (header.preds.items) |pred| {
        if (!loops_mod.contains(loop, pred.block.id)) continue;
        inside_count += 1;
        inside_pred = pred;
    }
    if (inside_count == 0) return false;
    if (inside_count == 1) {
        const pred = inside_pred orelse return false;
        const source = pred.block;
        const term = source.last orelse return false;
        const edge = func.edgePtr(term, pred.edge) orelse return false;
        if (edge.block != header) return false;
        if (term.op == .br) return false;
        if (term.op == .brif) {
            const info = switch (term.extra) {
                .brif => |brif| brif,
                else => return false,
            };
            const other = switch (pred.edge) {
                .then_ => info.else_edge.block,
                .else_ => info.then_edge.block,
                .br, .default, .case => return false,
            };
            if (!loops_mod.contains(loop, other.id)) return false;
        }
    }

    const latch = try func.createBlock(null);
    latch.name = try std.fmt.allocPrint(func.module.ctx.alloc, "{s}_{d}", .{ latch_prefix, latch.id });
    for (header.params.items) |param| {
        _ = try latch.addParam(param.ty, null);
    }

    for (header.preds.items) |pred| {
        if (!loops_mod.contains(loop, pred.block.id)) continue;
        const term = pred.block.last orelse continue;
        const edge = func.edgePtr(term, pred.edge) orelse continue;
        if (edge.block != header) continue;
        edge.block = latch;
    }

    const args = try func.module.ctx.alloc.alloc(?*Value, latch.params.items.len);
    for (latch.params.items, 0..) |param, index| {
        args[index] = param;
    }
    const header_term = header.last orelse unreachable;
    try unroll.appendBr(func, latch, header_term.ty, .{ .block = header, .args = args }, header_term.source_loc);
    return true;
}
