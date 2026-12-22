const std = @import("std");
const ir = @import("../ir/ir.zig");
const edit = @import("../opt/edit.zig");
const loops_mod = @import("../analysis/loops.zig");
const dominators = @import("../analysis/dominators.zig");
const loop_plan = @import("loop_plan.zig");
const loop_emit = @import("loop_emit.zig");
const vec_unit = @import("vec_unit");

const Block = ir.Block;
const Function = ir.Function;

const max_vectorize_attempts: usize = 64;

pub fn vectorizeLoops(
    temp: std.mem.Allocator,
    func: *Function,
    opt_level: u8,
    unit: ?*const vec_unit.VecUnit,
) std.mem.Allocator.Error!bool {
    if (opt_level < 3) return false;
    const target_unit = unit orelse return false;
    if (func.entry == null) return false;

    var changed = false;
    var attempts: usize = 0;
    while (attempts < max_vectorize_attempts) : (attempts += 1) {
        if (!try vectorizeOnce(temp, func, target_unit)) break;
        changed = true;
    }
    return changed;
}

fn vectorizeOnce(
    temp: std.mem.Allocator,
    func: *Function,
    unit: *const vec_unit.VecUnit,
) std.mem.Allocator.Error!bool {
    try edit.rebuildPreds(func);

    var loops = loops_mod.Loops.compute(temp, func) catch |err| switch (err) {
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
        const maybe_plan = try loop_plan.analyze(temp, func, loop, &loops, &dom, blocks_by_id, unit);
        if (maybe_plan) |plan| {
            try loop_emit.emit(temp, func, &plan);
            edit.compactValues(func);
            return true;
        }
    }

    return false;
}
