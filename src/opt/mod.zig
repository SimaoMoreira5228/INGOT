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
const bit_slices = @import("passes/bit_slices.zig");
const conditions = @import("passes/conditions.zig");
const switch_lowering = @import("legalize/switch.zig");
const switch_table = @import("legalize/switch_table.zig");
const budget_mod = @import("budget.zig");

pub const budget = budget_mod;

const checks = passes.checks;
const cfg = passes.cfg;
const const_fold = passes.const_fold;
const cse = passes.cse;
const dce = passes.dce;
const gcm = passes.gcm;
const lazy = @import("../ir/lazy.zig");
const inliner = passes.inliner;
const overflow = passes.overflow;
const reassociate = passes.reassociate;
const recursive_inline = passes.recursive_inline;
const rewrite = passes.rewrite;
const safepoint_polls = passes.safepoint_polls;
const sccp = passes.sccp;
const select_form = passes.select;
const specialize = passes.specialize;
const state_threading = passes.state_threading;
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
    // NOTE: the unit of a function that asks for AVX2 itself.
    avx2_unit: ?*const vec_unit.VecUnit = null,
    remarks: ?*remarks.Recorder = null,
    // NOTE: what the whole module is compiled for.
    features: ir.TargetFeatures = .{},
    budget: ?*budget_mod.Budget = null,
    ledger: ?*budget_mod.Ledger = null,
    // NOTE: set only if the target reads and writes integers at any address.
    unaligned_memory: bool = false,
    optimize_size: bool = false,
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
    if (options.budget) |active_budget| {
        try optimizeModuleAdaptive(gpa, module, active_budget, options);
        return;
    }
    for (module.functions.items) |func| {
        if (opt_level > 0) try tabulateSwitches(gpa, func);
        _ = try switch_lowering.lowerSwitches(func);
    }
    if (opt_level == 0) {
        // NOTE: code behind a constant condition may name symbols that exist nowhere.
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        for (module.functions.items) |func| {
            _ = try cfg.removeDeadArms(scratch(&arena_state), func);
        }
        return;
    }
    _ = try inliner.inlineModuleWithRemarks(gpa, module, inlineLevel(opt_level, options), options.remarks, options.features);
    var specialize_arena = std.heap.ArenaAllocator.init(gpa);
    defer specialize_arena.deinit();
    if (!options.optimize_size) {
        _ = try specialize.specializeModule(specialize_arena.allocator(), module, opt_level);
    }
    try lazy.removeUnreferenced(gpa, module);
    for (module.functions.items) |func| {
        try optimizeFunctionWithOptions(gpa, func, opt_level, options);
        if (opt_level < 2 or options.optimize_size) continue;

        var expansion_arena = std.heap.ArenaAllocator.init(gpa);
        defer expansion_arena.deinit();
        if (try recursive_inline.expandSelfRecursion(expansion_arena.allocator(), func)) {
            try optimizeFunctionWithOptions(gpa, func, opt_level, options);
        }
    }
}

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

fn unitFor(func: *const ir.Function, options: Options) ?*const vec_unit.VecUnit {
    return if (func.features.avx2) options.avx2_unit orelse options.unit else options.unit;
}

// NOTE: each pass starts with an empty arena; sharing one ran out of memory on huge functions.
fn scratch(arena: *std.heap.ArenaAllocator) std.mem.Allocator {
    _ = arena.reset(.retain_capacity);
    return arena.allocator();
}

// NOTE: the passes left out here grow code to save time.
fn shrinkPlan(plan: budget_mod.Plan, options: Options) budget_mod.Plan {
    var shrunk = plan;
    if (!options.optimize_size) return shrunk;
    shrunk.loop_vector = false;
    shrunk.runtime_unroll = false;
    shrunk.slp = false;
    shrunk.specialize = false;
    shrunk.recursive_inline = false;
    return shrunk;
}

// NOTE: inlining for size takes the limits of the lowest level that inlines.
fn inlineLevel(opt_level: u8, options: Options) u8 {
    return if (options.optimize_size) @min(opt_level, 1) else opt_level;
}

// NOTE: after every loop pass, since none of them sees the irreducible loops this leaves.
fn threadStateMachines(arena: *std.heap.ArenaAllocator, func: *ir.Function) !void {
    if (!try state_threading.threadStateMachines(scratch(arena), func)) return;
    _ = try cfg.simplifyCfg(scratch(arena), func);
    _ = try sccp.propagate(scratch(arena), func);
    _ = try cfg.simplifyCfg(scratch(arena), func);
    _ = try dce.deadCodeElimination(scratch(arena), func);
}

fn fixedPlan(opt_level: u8) budget_mod.Plan {
    return .{
        .contract = .balanced,
        .opt_level = opt_level,
        .max_iterations = @intCast(max_iterations),
        .tabulate = opt_level > 0,
        .select = opt_level >= 2,
        .idioms = opt_level >= 2,
        .loop_opts = opt_level >= 2,
        .loop_vector = opt_level >= 3,
        .scalar_loop = opt_level >= 2,
        .unroll = opt_level > 0,
        .runtime_unroll = opt_level >= 3,
        .rotate = opt_level >= 2,
        .slp = opt_level >= 3,
        .tail_recursion = opt_level >= 2,
        .inlining = opt_level > 0,
        .specialize = opt_level > 0,
        .recursive_inline = opt_level >= 2,
    };
}

fn chargeStage(
    active_budget: ?*budget_mod.Budget,
    features: budget_mod.Features,
    pass: budget_mod.Pass,
    skipped: *u32,
) bool {
    const active = active_budget orelse return true;
    if (active.charge(features, pass)) return true;
    skipped.* |= @as(u32, 1) << @backingInt(pass);
    return false;
}

fn decisionReason(active_budget: *const budget_mod.Budget, plan: *const budget_mod.Plan) budget_mod.StopReason {
    return switch (active_budget.stop_reason) {
        .cancelled => .cancelled,
        .work_credits => .work_credits,
        .memory_limit => .memory_limit,
        .completed, .baseline => if (plan.opt_level == 0) .baseline else .completed,
    };
}

fn optimizeFunctionAdaptive(
    gpa: std.mem.Allocator,
    func: *ir.Function,
    active_budget: *budget_mod.Budget,
    options: Options,
) !void {
    const features = budget_mod.measureFunction(func);
    const plan = shrinkPlan(active_budget.planFor(features), options);
    if (plan.tabulate) try tabulateSwitches(gpa, func);
    _ = try switch_lowering.lowerSwitches(func);
    const before_used = active_budget.used_credits;
    var skipped: u32 = 0;
    if (plan.opt_level > 0) {
        skipped = try optimizeFunctionWithPlan(gpa, func, &plan, features, active_budget, options);
    }
    if (options.ledger) |ledger| {
        const after_features = budget_mod.measureFunction(func);
        try ledger.record(
            func.name,
            &plan,
            features,
            after_features.instructions,
            active_budget.used_credits - before_used,
            skipped,
            decisionReason(active_budget, &plan),
        );
    }
}

fn optimizeModuleAdaptive(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    active_budget: *budget_mod.Budget,
    options: Options,
) !void {
    const module_features = budget_mod.measureModule(module);
    const module_plan = shrinkPlan(active_budget.planFor(module_features), options);
    for (module.functions.items) |func| {
        if (module_plan.tabulate) try tabulateSwitches(gpa, func);
        _ = try switch_lowering.lowerSwitches(func);
    }
    if (module_plan.opt_level == 0) {
        if (options.ledger) |ledger| {
            for (module.functions.items) |func| {
                const features = budget_mod.measureFunction(func);
                try ledger.record(
                    func.name,
                    &module_plan,
                    features,
                    features.instructions,
                    0,
                    0,
                    decisionReason(active_budget, &module_plan),
                );
            }
        }
        return;
    }

    if (module_plan.inlining) {
        if (active_budget.charge(module_features, .inlining)) {
            _ = try inliner.inlineModuleWithRemarks(gpa, module, inlineLevel(module_plan.opt_level, options), options.remarks, options.features);
        }
    }
    if (module_plan.specialize) {
        if (active_budget.charge(module_features, .specialize)) {
            var specialize_arena = std.heap.ArenaAllocator.init(gpa);
            defer specialize_arena.deinit();
            _ = try specialize.specializeModule(specialize_arena.allocator(), module, module_plan.opt_level);
        }
    }
    try lazy.removeUnreferenced(gpa, module);

    for (module.functions.items) |func| {
        const features = budget_mod.measureFunction(func);
        const plan = shrinkPlan(active_budget.planFor(features), options);
        const before_used = active_budget.used_credits;
        var skipped: u32 = 0;
        if (plan.opt_level > 0) {
            skipped = try optimizeFunctionWithPlan(gpa, func, &plan, features, active_budget, options);
            if (plan.recursive_inline) {
                if (active_budget.charge(features, .recursive_inline)) {
                    var expansion_arena = std.heap.ArenaAllocator.init(gpa);
                    defer expansion_arena.deinit();
                    if (try recursive_inline.expandSelfRecursion(expansion_arena.allocator(), func)) {
                        skipped |= try optimizeFunctionWithPlan(gpa, func, &plan, features, active_budget, options);
                    }
                } else {
                    skipped |= @as(u32, 1) << @backingInt(budget_mod.Pass.recursive_inline);
                }
            }
        }
        if (options.ledger) |ledger| {
            const after_features = budget_mod.measureFunction(func);
            try ledger.record(
                func.name,
                &plan,
                features,
                after_features.instructions,
                active_budget.used_credits - before_used,
                skipped,
                decisionReason(active_budget, &plan),
            );
        }
    }
}

pub fn optimizeFunctionWithOptions(
    gpa: std.mem.Allocator,
    func: *ir.Function,
    opt_level: u8,
    options: Options,
) !void {
    if (options.budget) |active_budget| {
        try optimizeFunctionAdaptive(gpa, func, active_budget, options);
        return;
    }
    if (opt_level > 0) try tabulateSwitches(gpa, func);
    _ = try switch_lowering.lowerSwitches(func);
    if (opt_level == 0) return;
    const plan = shrinkPlan(fixedPlan(opt_level), options);
    _ = try optimizeFunctionWithPlan(gpa, func, &plan, .{}, null, options);
}

fn optimizeFunctionWithPlan(
    gpa: std.mem.Allocator,
    func: *ir.Function,
    plan: *const budget_mod.Plan,
    features: budget_mod.Features,
    active_budget: ?*budget_mod.Budget,
    options: Options,
) !u32 {
    if (plan.opt_level == 0) return 0;
    if (func.debug) |described| described.dropAddresses();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    var skipped: u32 = 0;
    var iteration: usize = 0;
    while (iteration < plan.max_iterations) : (iteration += 1) {
        var changed = false;

        if (!chargeStage(active_budget, features, .threading, &skipped)) break;
        const threaded = try threading.threadJumps(scratch(&arena_state), func);
        changed = changed or threaded;

        if (plan.select) {
            if (!chargeStage(active_budget, features, .select, &skipped)) break;
            const selected = try select_form.formSelects(scratch(&arena_state), func);
            changed = changed or selected;
        }

        if (!chargeStage(active_budget, features, .mem2reg, &skipped)) break;
        if (options.unaligned_memory) {
            const expanded = try mem.expand.expandMemoryCalls(scratch(&arena_state), func, options.unit != null);
            changed = changed or expanded;
            const merged = try mem.merge.mergeAccesses(scratch(&arena_state), func);
            changed = changed or merged;
        }
        const split = try mem.sroa.splitAggregates(scratch(&arena_state), func);
        changed = changed or split;
        const promoted = try mem2reg.promoteScalarAllocas(scratch(&arena_state), func);
        changed = changed or promoted;

        if (!chargeStage(active_budget, features, .sccp, &skipped)) break;
        const propagated = try sccp.propagate(scratch(&arena_state), func);
        changed = changed or propagated;

        if (!chargeStage(active_budget, features, .const_fold, &skipped)) break;
        const folded = try const_fold.foldConstants(scratch(&arena_state), func);
        changed = changed or folded;

        if (!chargeStage(active_budget, features, .cse, &skipped)) break;
        const deduped = try cse.globalCse(scratch(&arena_state), func);
        changed = changed or deduped;

        if (!chargeStage(active_budget, features, .rewrite, &skipped)) break;
        const rewritten = try rewrite.rewriteFunction(scratch(&arena_state), func);
        changed = changed or rewritten;

        if (!chargeStage(active_budget, features, .rewrite, &skipped)) break;
        const tested = try conditions.simplifyConditions(scratch(&arena_state), func);
        changed = changed or tested;

        if (!chargeStage(active_budget, features, .redundant_masks, &skipped)) break;
        const forwarded = try bit_slices.forwardBitSlices(scratch(&arena_state), func);
        changed = changed or forwarded;
        const unmasked = try redundant_masks.removeRedundantMasks(scratch(&arena_state), func);
        changed = changed or unmasked;

        if (!chargeStage(active_budget, features, .strength, &skipped)) break;
        const reduced = try strength.reduceStrength(scratch(&arena_state), func);
        changed = changed or reduced;

        if (plan.idioms) {
            if (!chargeStage(active_budget, features, .idioms, &skipped)) break;
            const idiom_changed = try idiom.recognizeIdioms(scratch(&arena_state), func);
            changed = changed or idiom_changed;
            if (!chargeStage(active_budget, features, .idioms, &skipped)) break;
            const bit_idiom_changed = try idiom.bit.recognizeIdioms(scratch(&arena_state), func, .{
                .tables = !options.optimize_size,
            });
            changed = changed or bit_idiom_changed;
        }

        if (plan.loop_opts) {
            // NOTE: before any loop pass, so that none copies a loop around a branch that is never taken.
            if (!chargeStage(active_budget, features, .cfg, &skipped)) break;
            const assumed = try cfg.removeImpossibleArms(scratch(&arena_state), func);
            changed = changed or assumed;

            if (!chargeStage(active_budget, features, .licm, &skipped)) break;
            const hoisted_early = try licm.hoistLoopInvariants(scratch(&arena_state), func);
            changed = changed or hoisted_early;

            if (!chargeStage(active_budget, features, .unswitch, &skipped)) break;
            const unswitched_early = try unswitch.unswitchLoops(scratch(&arena_state), func);
            changed = changed or unswitched_early;

            if (!chargeStage(active_budget, features, .checks, &skipped)) break;
            const pre_checked = try checks.eliminateChecks(scratch(&arena_state), func);
            changed = changed or pre_checked;

            if (!chargeStage(active_budget, features, .check_version, &skipped)) break;
            const versioned = try check_version.versionLoops(scratch(&arena_state), func);
            changed = changed or versioned;

            if (!chargeStage(active_budget, features, .overflow, &skipped)) break;
            const merged_overflow = try overflow.mergeOverflowChecks(scratch(&arena_state), func);
            changed = changed or merged_overflow;
        }

        if (plan.loop_vector) {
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
                if (!chargeStage(active_budget, features, .dce, &skipped)) break;
                const pre_dce = try dce.deadCodeElimination(scratch(&arena_state), func);
                changed = changed or pre_dce;

                if (!chargeStage(active_budget, features, .cfg, &skipped)) break;
                const pre_cfg = try cfg.simplifyCfg(scratch(&arena_state), func);
                changed = changed or pre_cfg;

                if (!chargeStage(active_budget, features, .mem2reg, &skipped)) break;
                const pre_mem2reg = try mem2reg.promoteScalarAllocas(scratch(&arena_state), func);
                changed = changed or pre_mem2reg;

                if (!chargeStage(active_budget, features, .memory, &skipped)) break;
                const pre_memory = try memory.optimizeMemory(scratch(&arena_state), func);
                changed = changed or pre_memory;

                if (!chargeStage(active_budget, features, .mem2reg, &skipped)) break;
                const pre_mem2reg_again = try mem2reg.promoteScalarAllocas(scratch(&arena_state), func);
                changed = changed or pre_mem2reg_again;

                if (!chargeStage(active_budget, features, .cfg, &skipped)) break;
                const pre_cfg_again = try cfg.simplifyCfg(scratch(&arena_state), func);
                changed = changed or pre_cfg_again;

                if (!chargeStage(active_budget, features, .loop_vector, &skipped)) break;
                const loop_vectorized = try loop_vec.vectorizeLoopsWithRemarks(
                    scratch(&arena_state),
                    func,
                    plan.opt_level,
                    unitFor(func, options),
                    options.remarks,
                );
                changed = changed or loop_vectorized;
            }
        }

        if (plan.scalar_loop) {
            if (!chargeStage(active_budget, features, .scalar_loop, &skipped)) break;
            const canonicalized = try canonicalize.canonicalizeLoops(scratch(&arena_state), func);
            changed = changed or canonicalized;

            if (!chargeStage(active_budget, features, .scalar_loop, &skipped)) break;
            const scalar_replaced = try scalar_replace.replaceLoopScalars(scratch(&arena_state), func);
            changed = changed or scalar_replaced;
        }

        if (plan.unroll) {
            if (!chargeStage(active_budget, features, .unroll, &skipped)) break;
            const unrolled = try unroll.unrollLoops(scratch(&arena_state), func);
            changed = changed or unrolled;
        }

        if (plan.runtime_unroll) {
            if (!chargeStage(active_budget, features, .runtime_unroll, &skipped)) break;
            const runtime_unrolled = try runtime_unroll.runtimeUnrollLoops(scratch(&arena_state), func);
            changed = changed or runtime_unrolled;
        }
        if (plan.rotate) {
            if (!chargeStage(active_budget, features, .rotate, &skipped)) break;
            const rotated = try rotate.rotateLoops(scratch(&arena_state), func);
            changed = changed or rotated;
        }

        if (plan.slp) {
            if (!chargeStage(active_budget, features, .slp, &skipped)) break;
            const vectorized = try slp.vectorizeSlpWithRemarks(
                scratch(&arena_state),
                func,
                plan.opt_level,
                unitFor(func, options),
                options.remarks,
            );
            changed = changed or vectorized;
        }

        if (!chargeStage(active_budget, features, .dce, &skipped)) break;
        const removed = try dce.deadCodeElimination(scratch(&arena_state), func);
        changed = changed or removed;

        if (!chargeStage(active_budget, features, .cfg, &skipped)) break;
        const simplified = try cfg.simplifyCfg(scratch(&arena_state), func);
        changed = changed or simplified;

        if (!chargeStage(active_budget, features, .mem2reg, &skipped)) break;
        const promoted_after = try mem2reg.promoteScalarAllocas(scratch(&arena_state), func);
        changed = changed or promoted_after;

        if (!chargeStage(active_budget, features, .memory, &skipped)) break;
        const memory_optimized = try memory.optimizeMemory(scratch(&arena_state), func);
        changed = changed or memory_optimized;

        if (!chargeStage(active_budget, features, .licm, &skipped)) break;
        const hoisted = try licm.hoistLoopInvariants(scratch(&arena_state), func);
        changed = changed or hoisted;

        if (plan.loop_opts) {
            if (!chargeStage(active_budget, features, .unswitch, &skipped)) break;
            const unswitched = try unswitch.unswitchLoops(scratch(&arena_state), func);
            changed = changed or unswitched;
        }

        if (!chargeStage(active_budget, features, .reassociate, &skipped)) break;
        const reassociated = try reassociate.reassociate(scratch(&arena_state), func);
        changed = changed or reassociated;

        if (!chargeStage(active_budget, features, .checks, &skipped)) break;
        const checked = try checks.eliminateChecks(scratch(&arena_state), func);
        changed = changed or checked;

        if (plan.tail_recursion) {
            if (!chargeStage(active_budget, features, .tail_recursion, &skipped)) break;
            const looped = try tail_recursion.eliminateTailRecursion(scratch(&arena_state), func);
            changed = changed or looped;
        }

        if (!chargeStage(active_budget, features, .dce, &skipped)) break;
        const pre_placement_dce = try dce.deadCodeElimination(scratch(&arena_state), func);
        changed = changed or pre_placement_dce;

        if (!chargeStage(active_budget, features, .gcm, &skipped)) break;
        const placed = try gcm.placeFloatingValues(scratch(&arena_state), func);
        changed = changed or placed;

        if (!changed) break;
    }

    if (plan.opt_level >= 2 and !options.optimize_size) {
        if (chargeStage(active_budget, features, .threading, &skipped)) {
            try threadStateMachines(&arena_state, func);
        }
    }

    if (func.gc_strategy != null) {
        _ = try safepoint_polls.insertPolls(scratch(&arena_state), func);
    }
    return skipped;
}
