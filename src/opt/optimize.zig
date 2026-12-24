const std = @import("std");
const ir = @import("../ir/ir.zig");
const const_fold = @import("const_fold.zig");
const cse = @import("cse.zig");
const rewrite = @import("rewrite.zig");
const dce = @import("dce.zig");
const cfg = @import("cfg.zig");
const mem2reg = @import("mem/mem2reg.zig");
const memory = @import("mem/memory.zig");
const scalar_replace = @import("mem/scalar_replace.zig");
const sccp = @import("sccp.zig");
const licm = @import("loop/licm.zig");
const threading = @import("threading.zig");
const select_form = @import("select.zig");
const inliner = @import("inline.zig");
const specialize = @import("specialize.zig");
const reassociate = @import("reassociate.zig");
const checks = @import("checks.zig");
const strength = @import("strength.zig");
const gcm = @import("gcm.zig");
const unroll = @import("loop/unroll.zig");
const runtime_unroll = @import("loop/runtime_unroll.zig");
const slp = @import("../vec/slp.zig");
const loop_vec = @import("../vec/loop.zig");
const unswitch = @import("loop/unswitch.zig");
const canonicalize = @import("loop/canonicalize.zig");
const rotate = @import("loop/rotate.zig");
const check_version = @import("loop/check_version.zig");
const vec_unit = @import("vec_unit");
const loops_mod = @import("../analysis/loops.zig");
const remarks = @import("../diagnostics/remarks.zig");
const safepoint_polls = @import("safepoint_polls.zig");
const idiom = @import("idiom.zig");
const bit_idiom = @import("bit_idiom.zig");

const max_iterations: usize = 16;

pub const Options = struct {
    unit: ?*const vec_unit.VecUnit = null,
    remarks: ?*remarks.Recorder = null,
};

pub fn optimizeModule(gpa: std.mem.Allocator, module: *ir.Module, opt_level: u8) !void {
    return optimizeModuleWithOptions(gpa, module, opt_level, .{});
}

pub fn optimizeModuleWithVecUnit(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    opt_level: u8,
    unit: ?*const vec_unit.VecUnit,
) !void {
    return optimizeModuleWithOptions(gpa, module, opt_level, .{ .unit = unit });
}

pub fn optimizeModuleWithOptions(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    opt_level: u8,
    options: Options,
) !void {
    if (opt_level == 0) return;
    _ = try inliner.inlineModuleWithRemarks(gpa, module, opt_level, options.remarks);
    var specialize_arena = std.heap.ArenaAllocator.init(gpa);
    defer specialize_arena.deinit();
    _ = try specialize.specializeModule(specialize_arena.allocator(), module, opt_level);
    for (module.functions.items) |func| {
        try optimizeFunctionWithOptions(gpa, func, opt_level, options);
    }
}

// NOTE: module-level inlining needs the call graph and runs only through optimizeModule.
pub fn optimizeFunction(gpa: std.mem.Allocator, func: *ir.Function, opt_level: u8) !void {
    return optimizeFunctionWithOptions(gpa, func, opt_level, .{});
}

pub fn optimizeFunctionWithVecUnit(
    gpa: std.mem.Allocator,
    func: *ir.Function,
    opt_level: u8,
    unit: ?*const vec_unit.VecUnit,
) !void {
    return optimizeFunctionWithOptions(gpa, func, opt_level, .{ .unit = unit });
}

pub fn optimizeFunctionWithOptions(
    gpa: std.mem.Allocator,
    func: *ir.Function,
    opt_level: u8,
    options: Options,
) !void {
    if (opt_level == 0) return;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    var iteration: usize = 0;
    while (iteration < max_iterations) : (iteration += 1) {
        var changed = false;

        const threaded = try threading.threadJumps(temp, func);
        changed = changed or threaded;

        if (opt_level >= 2) {
            const selected = try select_form.formSelects(temp, func);
            changed = changed or selected;
        }

        const promoted = try mem2reg.promoteScalarAllocas(temp, func);
        changed = changed or promoted;

        const propagated = try sccp.propagate(temp, func);
        changed = changed or propagated;

        const folded = try const_fold.foldConstants(temp, func);
        changed = changed or folded;

        const deduped = try cse.globalCse(temp, func);
        changed = changed or deduped;

        const rewritten = try rewrite.rewriteFunction(func);
        changed = changed or rewritten;

        const reduced = try strength.reduceStrength(temp, func);
        changed = changed or reduced;

        if (opt_level >= 2) {
            const idiom_changed = try idiom.recognizeIdioms(temp, func);
            changed = changed or idiom_changed;
            const bit_idiom_changed = try bit_idiom.recognizeIdioms(temp, func);
            changed = changed or bit_idiom_changed;

            const hoisted_early = try licm.hoistLoopInvariants(temp, func);
            changed = changed or hoisted_early;
            const unswitched_early = try unswitch.unswitchLoops(temp, func);
            changed = changed or unswitched_early;

            const pre_checked = try checks.eliminateChecks(temp, func);
            changed = changed or pre_checked;
            const versioned = try check_version.versionLoops(temp, func);
            changed = changed or versioned;
        }

        if (opt_level >= 3) {
            var has_loops = false;
            if (func.entry != null) {
                if (loops_mod.Loops.compute(temp, func)) |computed_value| {
                    var computed = computed_value;
                    has_loops = computed.loops.len > 0;
                    computed.deinit();
                } else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.MissingEntry => {},
                }
            }
            if (has_loops) {
                const pre_dce = try dce.deadCodeElimination(temp, func);
                changed = changed or pre_dce;
                const pre_cfg = try cfg.simplifyCfg(temp, func);
                changed = changed or pre_cfg;
                const pre_mem2reg = try mem2reg.promoteScalarAllocas(temp, func);
                changed = changed or pre_mem2reg;
                const pre_memory = try memory.optimizeMemory(temp, func);
                changed = changed or pre_memory;
                const pre_mem2reg_again = try mem2reg.promoteScalarAllocas(temp, func);
                changed = changed or pre_mem2reg_again;
                const pre_cfg_again = try cfg.simplifyCfg(temp, func);
                changed = changed or pre_cfg_again;
                const loop_vectorized = try loop_vec.vectorizeLoopsWithRemarks(
                    temp,
                    func,
                    opt_level,
                    options.unit,
                    options.remarks,
                );
                changed = changed or loop_vectorized;
            }
        }

        if (opt_level >= 2) {
            const canonicalized = try canonicalize.canonicalizeLoops(temp, func);
            changed = changed or canonicalized;

            const scalar_replaced = try scalar_replace.replaceLoopScalars(temp, func);
            changed = changed or scalar_replaced;
        }

        const unrolled = try unroll.unrollLoops(temp, func);
        changed = changed or unrolled;

        if (opt_level >= 2) {
            const runtime_unrolled = try runtime_unroll.runtimeUnrollLoops(temp, func);
            changed = changed or runtime_unrolled;
            const rotated = try rotate.rotateLoops(temp, func);
            changed = changed or rotated;
        }

        if (opt_level >= 3) {
            const vectorized = try slp.vectorizeSlpWithRemarks(
                temp,
                func,
                opt_level,
                options.unit,
                options.remarks,
            );
            changed = changed or vectorized;
        }

        const removed = try dce.deadCodeElimination(temp, func);
        changed = changed or removed;

        const simplified = try cfg.simplifyCfg(temp, func);
        changed = changed or simplified;

        const promoted_after = try mem2reg.promoteScalarAllocas(temp, func);
        changed = changed or promoted_after;

        const memory_optimized = try memory.optimizeMemory(temp, func);
        changed = changed or memory_optimized;

        const hoisted = try licm.hoistLoopInvariants(temp, func);
        changed = changed or hoisted;

        if (opt_level >= 2) {
            const unswitched = try unswitch.unswitchLoops(temp, func);
            changed = changed or unswitched;
        }

        const reassociated = try reassociate.reassociate(temp, func);
        changed = changed or reassociated;

        const checked = try checks.eliminateChecks(temp, func);
        changed = changed or checked;

        const pre_placement_dce = try dce.deadCodeElimination(temp, func);
        changed = changed or pre_placement_dce;

        const placed = try gcm.placeFloatingValues(temp, func);
        changed = changed or placed;

        if (!changed) break;
    }

    if (func.gc_strategy != null) {
        _ = try safepoint_polls.insertPolls(temp, func);
    }
}
