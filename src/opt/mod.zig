const std = @import("std");
const ir = @import("../ir/mod.zig");
const passes = @import("passes/mod.zig");
const mem = @import("mem/mod.zig");
const loop = @import("loop/mod.zig");
const slp = @import("../vec/slp/mod.zig");
const loop_vec = @import("../vec/loop/mod.zig");
const vec_unit = @import("vec_unit");
const loops_mod = @import("../analysis/loops.zig");
const remarks = @import("../diagnostics/mod.zig");
const idiom = @import("idiom/mod.zig");
const redundant_masks = @import("passes/redundant_masks.zig");
const switch_lowering = @import("legalize/switch.zig");
const switch_table = @import("legalize/switch_table.zig");

const checks = passes.checks;
const cfg = passes.cfg;
const const_fold = passes.const_fold;
const cse = passes.cse;
const dce = passes.dce;
const gcm = passes.gcm;
const inliner = passes.inliner;
const overflow = passes.overflow;
const reassociate = passes.reassociate;
const recursive_inline = passes.recursive_inline;
const rewrite = passes.rewrite;
const safepoint_polls = passes.safepoint_polls;
const sccp = passes.sccp;
const select_form = passes.select;
const specialize = passes.specialize;
const strength = passes.strength;
const tail_recursion = passes.tail_recursion;
const threading = passes.threading;

const mem2reg = mem.mem2reg;
const memory = mem.memory;
const scalar_replace = mem.scalar_replace;

const canonicalize = loop.canonicalize;
const check_version = loop.check_version;
const licm = loop.licm;
const rotate = loop.rotate;
const runtime_unroll = loop.runtime_unroll;
const unroll = loop.unroll;
const unswitch = loop.unswitch;

const max_iterations: usize = 16;

pub const Options = struct {
    unit: ?*const vec_unit.VecUnit = null,
    remarks: ?*remarks.Recorder = null,
};

fn tabulateSwitches(gpa: std.mem.Allocator, func: *ir.Function) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    if (try switch_table.buildSwitchTables(arena_state.allocator(), func)) {
        _ = try cfg.removeUnreachable(arena_state.allocator(), func);
    }
}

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
    for (module.functions.items) |func| {
        if (opt_level > 0) try tabulateSwitches(gpa, func);
        _ = try switch_lowering.lowerSwitches(func);
    }
    if (opt_level == 0) return;
    _ = try inliner.inlineModuleWithRemarks(gpa, module, opt_level, options.remarks);
    var specialize_arena = std.heap.ArenaAllocator.init(gpa);
    defer specialize_arena.deinit();
    _ = try specialize.specializeModule(specialize_arena.allocator(), module, opt_level);
    for (module.functions.items) |func| {
        try optimizeFunctionWithOptions(gpa, func, opt_level, options);
        if (opt_level < 2) continue;

        var expansion_arena = std.heap.ArenaAllocator.init(gpa);
        defer expansion_arena.deinit();
        if (try recursive_inline.expandSelfRecursion(expansion_arena.allocator(), func)) {
            try optimizeFunctionWithOptions(gpa, func, opt_level, options);
        }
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

// NOTE: no pass keeps anything for a later one, so each starts with an empty arena. Sharing one let a function
// with thousands of blocks run out of memory.
fn scratch(arena: *std.heap.ArenaAllocator) std.mem.Allocator {
    _ = arena.reset(.retain_capacity);
    return arena.allocator();
}

pub fn optimizeFunctionWithOptions(
    gpa: std.mem.Allocator,
    func: *ir.Function,
    opt_level: u8,
    options: Options,
) !void {
    if (opt_level > 0) try tabulateSwitches(gpa, func);
    _ = try switch_lowering.lowerSwitches(func);
    if (opt_level == 0) return;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    var iteration: usize = 0;
    while (iteration < max_iterations) : (iteration += 1) {
        var changed = false;

        const threaded = try threading.threadJumps(scratch(&arena_state), func);
        changed = changed or threaded;

        if (opt_level >= 2) {
            const selected = try select_form.formSelects(scratch(&arena_state), func);
            changed = changed or selected;
        }

        const promoted = try mem2reg.promoteScalarAllocas(scratch(&arena_state), func);
        changed = changed or promoted;

        const propagated = try sccp.propagate(scratch(&arena_state), func);
        changed = changed or propagated;

        const folded = try const_fold.foldConstants(scratch(&arena_state), func);
        changed = changed or folded;

        const deduped = try cse.globalCse(scratch(&arena_state), func);
        changed = changed or deduped;

        const rewritten = try rewrite.rewriteFunction(func);
        changed = changed or rewritten;

        const unmasked = try redundant_masks.removeRedundantMasks(scratch(&arena_state), func);
        changed = changed or unmasked;

        const reduced = try strength.reduceStrength(scratch(&arena_state), func);
        changed = changed or reduced;

        if (opt_level >= 2) {
            const idiom_changed = try idiom.recognizeIdioms(scratch(&arena_state), func);
            changed = changed or idiom_changed;
            const bit_idiom_changed = try idiom.bit.recognizeIdioms(scratch(&arena_state), func);
            changed = changed or bit_idiom_changed;

            const hoisted_early = try licm.hoistLoopInvariants(scratch(&arena_state), func);
            changed = changed or hoisted_early;
            const unswitched_early = try unswitch.unswitchLoops(scratch(&arena_state), func);
            changed = changed or unswitched_early;

            const pre_checked = try checks.eliminateChecks(scratch(&arena_state), func);
            changed = changed or pre_checked;
            const versioned = try check_version.versionLoops(scratch(&arena_state), func);
            changed = changed or versioned;
            const merged_overflow = try overflow.mergeOverflowChecks(scratch(&arena_state), func);
            changed = changed or merged_overflow;
        }

        if (opt_level >= 3) {
            var has_loops = false;
            if (func.entry != null) {
                if (loops_mod.Loops.compute(scratch(&arena_state), func)) |computed_value| {
                    var computed = computed_value;
                    has_loops = computed.loops.len > 0;
                    computed.deinit();
                } else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.MissingEntry => {},
                }
            }
            if (has_loops) {
                const pre_dce = try dce.deadCodeElimination(scratch(&arena_state), func);
                changed = changed or pre_dce;
                const pre_cfg = try cfg.simplifyCfg(scratch(&arena_state), func);
                changed = changed or pre_cfg;
                const pre_mem2reg = try mem2reg.promoteScalarAllocas(scratch(&arena_state), func);
                changed = changed or pre_mem2reg;
                const pre_memory = try memory.optimizeMemory(scratch(&arena_state), func);
                changed = changed or pre_memory;
                const pre_mem2reg_again = try mem2reg.promoteScalarAllocas(scratch(&arena_state), func);
                changed = changed or pre_mem2reg_again;
                const pre_cfg_again = try cfg.simplifyCfg(scratch(&arena_state), func);
                changed = changed or pre_cfg_again;
                const loop_vectorized = try loop_vec.vectorizeLoopsWithRemarks(
                    scratch(&arena_state),
                    func,
                    opt_level,
                    options.unit,
                    options.remarks,
                );
                changed = changed or loop_vectorized;
            }
        }

        if (opt_level >= 2) {
            const canonicalized = try canonicalize.canonicalizeLoops(scratch(&arena_state), func);
            changed = changed or canonicalized;

            const scalar_replaced = try scalar_replace.replaceLoopScalars(scratch(&arena_state), func);
            changed = changed or scalar_replaced;
        }

        const unrolled = try unroll.unrollLoops(scratch(&arena_state), func);
        changed = changed or unrolled;

        if (opt_level >= 2) {
            const runtime_unrolled = try runtime_unroll.runtimeUnrollLoops(scratch(&arena_state), func);
            changed = changed or runtime_unrolled;
            const rotated = try rotate.rotateLoops(scratch(&arena_state), func);
            changed = changed or rotated;
        }

        if (opt_level >= 3) {
            const vectorized = try slp.vectorizeSlpWithRemarks(
                scratch(&arena_state),
                func,
                opt_level,
                options.unit,
                options.remarks,
            );
            changed = changed or vectorized;
        }

        const removed = try dce.deadCodeElimination(scratch(&arena_state), func);
        changed = changed or removed;

        const simplified = try cfg.simplifyCfg(scratch(&arena_state), func);
        changed = changed or simplified;

        const promoted_after = try mem2reg.promoteScalarAllocas(scratch(&arena_state), func);
        changed = changed or promoted_after;

        const memory_optimized = try memory.optimizeMemory(scratch(&arena_state), func);
        changed = changed or memory_optimized;

        const hoisted = try licm.hoistLoopInvariants(scratch(&arena_state), func);
        changed = changed or hoisted;

        if (opt_level >= 2) {
            const unswitched = try unswitch.unswitchLoops(scratch(&arena_state), func);
            changed = changed or unswitched;
        }

        const reassociated = try reassociate.reassociate(scratch(&arena_state), func);
        changed = changed or reassociated;

        const checked = try checks.eliminateChecks(scratch(&arena_state), func);
        changed = changed or checked;

        if (opt_level >= 2) {
            const looped = try tail_recursion.eliminateTailRecursion(scratch(&arena_state), func);
            changed = changed or looped;
        }

        const pre_placement_dce = try dce.deadCodeElimination(scratch(&arena_state), func);
        changed = changed or pre_placement_dce;

        const placed = try gcm.placeFloatingValues(scratch(&arena_state), func);
        changed = changed or placed;

        if (!changed) break;
    }

    if (func.gc_strategy != null) {
        _ = try safepoint_polls.insertPolls(scratch(&arena_state), func);
    }
}
