const std = @import("std");
const ir = @import("../ir/ir.zig");
const edit = @import("../opt/edit.zig");
const loops_mod = @import("../analysis/loops.zig");
const dominators = @import("../analysis/dominators.zig");
const remarks = @import("../diagnostics/remarks.zig");
const loop_plan = @import("loop_plan.zig");
const loop_emit = @import("loop_emit.zig");
const loop_diagnose = @import("loop_diagnose.zig");
const loop_memory = @import("loop_memory.zig");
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
    return vectorizeLoopsWithRemarks(temp, func, opt_level, unit, null);
}

pub fn vectorizeLoopsWithRemarks(
    temp: std.mem.Allocator,
    func: *Function,
    opt_level: u8,
    unit: ?*const vec_unit.VecUnit,
    recorder: ?*remarks.Recorder,
) std.mem.Allocator.Error!bool {
    if (opt_level < 3) return false;
    if (func.entry == null) return false;
    const target_unit = unit orelse {
        if (recorder) |rec| try recordNoUnit(temp, func, rec);
        return false;
    };

    var changed = false;
    var attempts: usize = 0;
    while (attempts < max_vectorize_attempts) : (attempts += 1) {
        if (!try vectorizeOnce(temp, func, target_unit, recorder)) break;
        changed = true;
    }
    return changed;
}

fn recordNoUnit(
    temp: std.mem.Allocator,
    func: *Function,
    recorder: *remarks.Recorder,
) std.mem.Allocator.Error!void {
    var loops = loops_mod.Loops.compute(temp, func) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingEntry => return,
    };
    defer loops.deinit();

    const function = try std.fmt.allocPrint(temp, "@{s}", .{func.name});
    for (loops.loops) |loop| {
        const subject = try std.fmt.allocPrint(temp, "loop.{d}", .{loop.header_id});
        try recorder.addMissed(
            remarks.pass_vectorize_loop,
            function,
            subject,
            "legality: no target vector unit is available",
            "select a target with SIMD support or provide a vector unit",
        );
    }
}

fn vectorizeOnce(
    temp: std.mem.Allocator,
    func: *Function,
    unit: *const vec_unit.VecUnit,
    recorder: ?*remarks.Recorder,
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
            if (recorder) |rec| {
                const header_id = loop.header_id;
                const loc = plan.header_term.source_loc;
                var type_buf: [128]u8 = undefined;
                const vec_name = plan.vec_ty.name(&type_buf);
                const message = if (plan.needs_guard)
                    try std.fmt.allocPrint(
                        temp,
                        "vectorized with {s} ({d} lanes), runtime alias guard, scalar epilogue",
                        .{ vec_name, plan.lanes },
                    )
                else
                    try std.fmt.allocPrint(
                        temp,
                        "vectorized with {s} ({d} lanes), scalar epilogue",
                        .{ vec_name, plan.lanes },
                    );
                const function = try std.fmt.allocPrint(temp, "@{s}", .{func.name});
                const subject = try std.fmt.allocPrint(temp, "loop.{d}", .{header_id});
                try rec.addAppliedAt(
                    remarks.pass_vectorize_loop,
                    function,
                    subject,
                    message,
                    null,
                    loc,
                );
            }
            try loop_emit.emit(temp, func, &plan);
            edit.compactValues(func);
            return true;
        }
        if (recorder) |rec| {
            if (isGeneratedLoop(loop, blocks_by_id)) continue;
            const diagnosis = try loop_diagnose.diagnose(
                temp,
                func,
                loop,
                &loops,
                blocks_by_id,
                unit,
            );
            const function = try std.fmt.allocPrint(temp, "@{s}", .{func.name});
            const subject = try std.fmt.allocPrint(temp, "loop.{d}", .{loop.header_id});
            try rec.addMissedAt(
                remarks.pass_vectorize_loop,
                function,
                subject,
                diagnosis.message,
                diagnosis.hint,
                null,
            );
        }
    }

    return false;
}

fn isGeneratedLoop(loop: *const loops_mod.Loop, blocks_by_id: []?*Block) bool {
    for (loop.blocks) |block_id| {
        if (block_id >= blocks_by_id.len) continue;
        const block = blocks_by_id[block_id] orelse continue;
        const name = block.name orelse continue;
        if (std.mem.startsWith(u8, name, loop_memory.marker_prefix)) return true;
        if (std.mem.startsWith(u8, name, "__ingot_runtime_unroll")) return true;
    }
    return false;
}
