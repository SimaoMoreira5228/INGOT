const std = @import("std");
const ir = @import("../ir/mod.zig");
const ir_types = @import("../ir/types.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Contract = enum(u8) {
    baseline,
    balanced,
    speed,
    size,
    interactive,
};

pub const StopReason = enum(u8) {
    completed,
    work_credits,
    memory_limit,
    cancelled,
    baseline,
};

pub const Limits = struct {
    max_work_credits: u64 = 1_000_000,
    max_resident_bytes: u64 = 64 * 1024 * 1024,
    allow_inline: bool = true,
    allow_loops: bool = true,
    allow_vector: bool = true,
    allow_idioms: bool = true,
    allow_unroll: bool = true,
};

pub const Pass = enum(u5) {
    threading,
    select,
    mem2reg,
    sccp,
    const_fold,
    cse,
    rewrite,
    redundant_masks,
    strength,
    idioms,
    licm,
    unswitch,
    checks,
    check_version,
    overflow,
    scalar_loop,
    loop_vector,
    slp,
    unroll,
    runtime_unroll,
    rotate,
    tail_recursion,
    dce,
    cfg,
    memory,
    reassociate,
    gcm,
    inlining,
    specialize,
    recursive_inline,
};

pub const Features = struct {
    instructions: u32 = 0,
    blocks: u32 = 0,
    edges: u32 = 0,
    calls: u32 = 0,
    memory_ops: u32 = 0,
    loop_edges: u32 = 0,
    vector_ops: u32 = 0,
    allocas: u32 = 0,
    fingerprint: u64 = 0,

    pub fn workBase(self: Features) u64 {
        const instructions: u64 = @max(self.instructions, 1);
        const edges: u64 = @as(u64, self.edges) * 2;
        const blocks: u64 = self.blocks;
        return saturatingAdd(saturatingAdd(instructions, edges), blocks);
    }

    pub fn residentBytes(self: Features) u64 {
        const instructions = saturatingMul(@as(u64, self.instructions), 48);
        const blocks = saturatingMul(@as(u64, self.blocks), 64);
        const edges = saturatingMul(@as(u64, self.edges), 16);
        return saturatingAdd(4096, saturatingAdd(instructions, saturatingAdd(blocks, edges)));
    }
};

pub fn measureFunction(func: *const ir.Function) Features {
    var features = Features{};
    var hash: u64 = 0xcbf29ce484222325;
    hash = hashMix(hash, @as(u32, @intCast(func.name.len)));
    for (func.name) |byte| hash = hashMix(hash, @as(u32, byte));
    features.blocks = @intCast(func.blocks.items.len);
    for (func.blocks.items) |block| {
        hash = hashMix(hash, block.id);
        var current = block.first;
        while (current) |value| : (current = value.next) {
            features.instructions +|= 1;
            const op_tag: u32 = @backingInt(value.op);
            hash = hashMix(hash, op_tag);
            hash = hashMix(hash, @intCast(value.operands.len));
            switch (value.op) {
                .call => features.calls +|= 1,
                .alloca => features.allocas +|= 1,
                .load,
                .store,
                .atomic_load,
                .atomic_store,
                .atomic_rmw,
                .atomic_cmpxchg,
                .gc_load_ref,
                .gc_store_ref,
                .va_start,
                .va_arg,
                .safepoint_poll,
                => features.memory_ops +|= 1,
                .shuffle, .splat => features.vector_ops +|= 1,
                else => {},
            }
            if (value.ty.kind == .vector) features.vector_ops +|= 1;
            var edges = value.edges();
            while (edges.next()) |edge| {
                features.edges +|= 1;
                if (edge.block.id <= block.id) features.loop_edges +|= 1;
            }
        }
    }
    features.fingerprint = hash;
    return features;
}

pub fn measureModule(module: *const ir.Module) Features {
    var total = Features{};
    var hash: u64 = 0xcbf29ce484222325;
    for (module.functions.items) |func| {
        const features = measureFunction(func);
        total.instructions +|= features.instructions;
        total.blocks +|= features.blocks;
        total.edges +|= features.edges;
        total.calls +|= features.calls;
        total.memory_ops +|= features.memory_ops;
        total.loop_edges +|= features.loop_edges;
        total.vector_ops +|= features.vector_ops;
        total.allocas +|= features.allocas;
        hash = hashMix(hash, @as(u32, @truncate(features.fingerprint)));
        hash = hashMix(hash, @as(u32, @truncate(features.fingerprint >> 32)));
    }
    total.fingerprint = hash;
    return total;
}

pub const Plan = struct {
    contract: Contract,
    opt_level: u8 = 0,
    max_iterations: u8 = 0,
    tabulate: bool = false,
    select: bool = false,
    idioms: bool = false,
    loop_opts: bool = false,
    loop_vector: bool = false,
    scalar_loop: bool = false,
    unroll: bool = false,
    runtime_unroll: bool = false,
    rotate: bool = false,
    slp: bool = false,
    tail_recursion: bool = false,
    inlining: bool = false,
    specialize: bool = false,
    recursive_inline: bool = false,
    estimated_credits: u64 = 0,
    estimated_bytes: u64 = 0,
    degraded: bool = false,
    identity: [32]u8 = std.mem.zeroes([32]u8),
};

pub const Budget = struct {
    contract: Contract,
    limits: Limits,
    remaining_credits: u64,
    used_credits: u64 = 0,
    peak_resident_bytes: u64 = 0,
    stop_reason: StopReason = .completed,
    cancel: ?*const std.atomic.Value(bool) = null,

    pub fn init(contract: Contract, limits: Limits) Budget {
        return .{
            .contract = contract,
            .limits = limits,
            .remaining_credits = limits.max_work_credits,
        };
    }

    pub fn incomplete(self: *const Budget) bool {
        return self.stop_reason != .completed and self.stop_reason != .baseline;
    }

    pub fn isCancelled(self: *const Budget) bool {
        const flag = self.cancel orelse return false;
        return flag.load(.acquire);
    }

    pub fn planFor(self: *Budget, features: Features) Plan {
        var plan = basePlan(self.contract, self.limits, features);
        plan.estimated_bytes = features.residentBytes();
        if (plan.estimated_bytes > self.limits.max_resident_bytes) {
            plan = baselinePlan(self.contract);
            plan.estimated_bytes = features.residentBytes();
            plan.degraded = true;
            if (self.stop_reason == .completed) self.stop_reason = .memory_limit;
        }
        if (plan.estimated_bytes > self.peak_resident_bytes) self.peak_resident_bytes = plan.estimated_bytes;

        while (plan.opt_level > 0) {
            plan.estimated_credits = estimatePlan(features, plan);
            if (plan.estimated_credits <= self.remaining_credits) break;
            if (!degradePlan(&plan)) break;
            plan.degraded = true;
        }
        if (plan.opt_level > 0 and plan.estimated_credits > self.remaining_credits) {
            plan = baselinePlan(self.contract);
            plan.estimated_bytes = features.residentBytes();
            plan.degraded = true;
            if (self.stop_reason == .completed) self.stop_reason = .work_credits;
        } else if (plan.opt_level == 0) {
            if (plan.degraded and self.stop_reason == .completed) self.stop_reason = .work_credits;
            if (self.stop_reason == .completed) self.stop_reason = .baseline;
        }
        plan.estimated_credits = estimatePlan(features, plan);
        plan.identity = planIdentity(plan, self.limits, features);
        return plan;
    }

    pub fn policyIdentity(self: *const Budget) [32]u8 {
        var hasher = Sha256.init(.{});
        hasher.update("ingot.opt.policy.v1");
        hashU8(&hasher, @backingInt(self.contract));
        hashU64(&hasher, self.limits.max_work_credits);
        hashU64(&hasher, self.limits.max_resident_bytes);
        var allow: u8 = 0;
        if (self.limits.allow_inline) allow |= 1;
        if (self.limits.allow_loops) allow |= 2;
        if (self.limits.allow_vector) allow |= 4;
        if (self.limits.allow_idioms) allow |= 8;
        if (self.limits.allow_unroll) allow |= 16;
        hashU8(&hasher, allow);
        var digest: [32]u8 = undefined;
        hasher.final(&digest);
        return digest;
    }

    pub fn charge(self: *Budget, features: Features, pass: Pass) bool {
        if (self.isCancelled()) {
            self.stop_reason = .cancelled;
            return false;
        }
        if (self.remaining_credits == 0) {
            if (self.stop_reason == .completed or self.stop_reason == .baseline) self.stop_reason = .work_credits;
            return false;
        }
        const cost = stageCost(features, pass);
        if (cost > self.remaining_credits) {
            self.remaining_credits = 0;
            self.stop_reason = .work_credits;
            return false;
        }
        self.remaining_credits -= cost;
        self.used_credits = saturatingAdd(self.used_credits, cost);
        return true;
    }
};

pub const Decision = struct {
    function_name: []u8,
    input_fingerprint: u64,
    plan_identity: [32]u8,
    contract: Contract,
    estimated_credits: u64,
    actual_credits: u64,
    estimated_bytes: u64,
    instructions_before: u32,
    instructions_after: u32,
    skipped_passes: u32,
    reason: StopReason,
    generated_bytes: u64 = 0,
};

pub const Ledger = struct {
    alloc: std.mem.Allocator,
    decisions: std.ArrayList(Decision) = .empty,
    max_entries: usize = 1024,
    dropped: usize = 0,

    pub fn init(alloc: std.mem.Allocator) Ledger {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Ledger) void {
        for (self.decisions.items) |decision| self.alloc.free(decision.function_name);
        self.decisions.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn record(
        self: *Ledger,
        function_name: []const u8,
        plan: *const Plan,
        features: Features,
        instructions_after: u32,
        actual_credits: u64,
        skipped_passes: u32,
        reason: StopReason,
    ) !void {
        if (self.decisions.items.len >= self.max_entries) {
            self.dropped += 1;
            return;
        }
        const name = try self.alloc.dupe(u8, function_name);
        errdefer self.alloc.free(name);
        try self.decisions.append(self.alloc, .{
            .function_name = name,
            .input_fingerprint = features.fingerprint,
            .plan_identity = plan.identity,
            .contract = plan.contract,
            .estimated_credits = plan.estimated_credits,
            .actual_credits = actual_credits,
            .estimated_bytes = plan.estimated_bytes,
            .instructions_before = features.instructions,
            .instructions_after = instructions_after,
            .skipped_passes = skipped_passes,
            .reason = reason,
        });
    }
};

fn baselinePlan(contract: Contract) Plan {
    return .{ .contract = contract };
}

fn basePlan(contract: Contract, limits: Limits, features: Features) Plan {
    if (contract == .baseline) return baselinePlan(contract);
    const has_loops = features.loop_edges > 0;
    const has_calls = features.calls > 0;
    var plan = switch (contract) {
        .baseline => unreachable,
        .balanced => Plan{
            .contract = contract,
            .opt_level = 1,
            .max_iterations = 2,
            .tabulate = true,
            .idioms = has_loops,
            .loop_opts = has_loops,
            .inlining = has_calls,
            .specialize = true,
        },
        .speed => Plan{
            .contract = contract,
            .opt_level = 3,
            .max_iterations = 4,
            .tabulate = true,
            .select = true,
            .idioms = true,
            .loop_opts = true,
            .loop_vector = has_loops,
            .scalar_loop = true,
            .unroll = limits.allow_unroll,
            .runtime_unroll = has_loops,
            .rotate = has_loops,
            .slp = true,
            .tail_recursion = has_calls,
            .inlining = has_calls,
            .specialize = true,
            .recursive_inline = has_calls,
        },
        .size => Plan{
            .contract = contract,
            .opt_level = 2,
            .max_iterations = 2,
            .tabulate = true,
            .select = true,
            .loop_opts = has_loops,
            .tail_recursion = has_calls,
            .specialize = true,
        },
        .interactive => Plan{
            .contract = contract,
            .opt_level = 2,
            .max_iterations = 1,
            .tabulate = true,
            .select = true,
            .idioms = has_loops,
            .loop_opts = has_loops,
            .inlining = has_calls and features.instructions <= 512,
            .specialize = true,
        },
    };
    if (!limits.allow_inline) plan.inlining = false;
    if (!limits.allow_loops) {
        plan.idioms = false;
        plan.loop_opts = false;
        plan.loop_vector = false;
        plan.scalar_loop = false;
        plan.runtime_unroll = false;
        plan.rotate = false;
    }
    if (!limits.allow_vector) {
        plan.loop_vector = false;
        plan.slp = false;
    }
    if (!limits.allow_idioms) plan.idioms = false;
    if (!limits.allow_unroll) {
        plan.unroll = false;
        plan.runtime_unroll = false;
    }
    return plan;
}

fn degradePlan(plan: *Plan) bool {
    if (plan.recursive_inline) {
        plan.recursive_inline = false;
        return true;
    }
    if (plan.slp) {
        plan.slp = false;
        return true;
    }
    if (plan.loop_vector) {
        plan.loop_vector = false;
        return true;
    }
    if (plan.inlining) {
        plan.inlining = false;
        return true;
    }
    if (plan.runtime_unroll) {
        plan.runtime_unroll = false;
        return true;
    }
    if (plan.rotate) {
        plan.rotate = false;
        return true;
    }
    if (plan.unroll) {
        plan.unroll = false;
        return true;
    }
    if (plan.idioms) {
        plan.idioms = false;
        return true;
    }
    if (plan.loop_opts) {
        plan.loop_opts = false;
        return true;
    }
    if (plan.scalar_loop) {
        plan.scalar_loop = false;
        return true;
    }
    if (plan.tail_recursion) {
        plan.tail_recursion = false;
        return true;
    }
    if (plan.select) {
        plan.select = false;
        return true;
    }
    if (plan.max_iterations > 1) {
        plan.max_iterations = 1;
        return true;
    }
    if (plan.opt_level > 1) {
        plan.opt_level = 1;
        return true;
    }
    plan.opt_level = 0;
    plan.max_iterations = 0;
    return false;
}

fn estimatePlan(features: Features, plan: Plan) u64 {
    if (plan.opt_level == 0) return 0;
    const base = features.workBase();
    var per_iteration: u64 = 0;
    per_iteration = saturatingAdd(per_iteration, passWeight(.threading) * 1);
    per_iteration = saturatingAdd(per_iteration, passWeight(.mem2reg) * 2);
    per_iteration = saturatingAdd(per_iteration, passWeight(.sccp) * 2);
    per_iteration = saturatingAdd(per_iteration, passWeight(.const_fold));
    per_iteration = saturatingAdd(per_iteration, passWeight(.cse) * 2);
    per_iteration = saturatingAdd(per_iteration, passWeight(.rewrite));
    per_iteration = saturatingAdd(per_iteration, passWeight(.redundant_masks));
    per_iteration = saturatingAdd(per_iteration, passWeight(.strength));
    per_iteration = saturatingAdd(per_iteration, passWeight(.dce));
    per_iteration = saturatingAdd(per_iteration, passWeight(.cfg));
    per_iteration = saturatingAdd(per_iteration, passWeight(.memory) * 2);
    per_iteration = saturatingAdd(per_iteration, passWeight(.reassociate));
    per_iteration = saturatingAdd(per_iteration, passWeight(.gcm) * 2);
    per_iteration = saturatingAdd(per_iteration, passWeight(.checks) * 2);
    per_iteration = saturatingAdd(per_iteration, passWeight(.licm));
    if (plan.idioms) per_iteration = saturatingAdd(per_iteration, passWeight(.idioms) * 2);
    if (plan.loop_opts) {
        per_iteration = saturatingAdd(per_iteration, passWeight(.licm) * 2);
        per_iteration = saturatingAdd(per_iteration, passWeight(.unswitch) * 2);
        per_iteration = saturatingAdd(per_iteration, passWeight(.check_version) * 2);
        per_iteration = saturatingAdd(per_iteration, passWeight(.overflow));
    }
    if (plan.select) per_iteration = saturatingAdd(per_iteration, passWeight(.select));
    if (plan.loop_vector) per_iteration = saturatingAdd(per_iteration, passWeight(.loop_vector) * 3);
    if (plan.scalar_loop) per_iteration = saturatingAdd(per_iteration, passWeight(.scalar_loop) * 2);
    if (plan.unroll) per_iteration = saturatingAdd(per_iteration, passWeight(.unroll) * 2);
    if (plan.runtime_unroll) per_iteration = saturatingAdd(per_iteration, passWeight(.runtime_unroll) * 2);
    if (plan.rotate) per_iteration = saturatingAdd(per_iteration, passWeight(.rotate));
    if (plan.slp) per_iteration = saturatingAdd(per_iteration, passWeight(.slp) * 3);
    if (plan.tail_recursion) per_iteration = saturatingAdd(per_iteration, passWeight(.tail_recursion));
    var total = saturatingMul(base, saturatingMul(per_iteration, @max(plan.max_iterations, 1)));
    if (plan.inlining) total = saturatingAdd(total, saturatingMul(base, passWeight(.inlining) * 2));
    if (plan.specialize) total = saturatingAdd(total, saturatingMul(base, passWeight(.specialize)));
    if (plan.recursive_inline) total = saturatingAdd(total, saturatingMul(base, passWeight(.recursive_inline) * 2));
    return total;
}

fn passWeight(pass: Pass) u64 {
    return switch (pass) {
        .threading, .const_fold, .rewrite, .redundant_masks, .strength, .select, .rotate, .tail_recursion => 1,
        .mem2reg, .sccp, .cse, .idioms, .licm, .unswitch, .checks, .check_version, .overflow, .scalar_loop, .unroll, .runtime_unroll, .dce, .cfg, .reassociate, .specialize, .recursive_inline => 2,
        .memory, .gcm, .loop_vector, .slp, .inlining => 3,
    };
}

fn stageCost(features: Features, pass: Pass) u64 {
    return saturatingMul(features.workBase(), passWeight(pass));
}

fn planIdentity(plan: Plan, limits: Limits, features: Features) [32]u8 {
    var hasher = Sha256.init(.{});
    hasher.update("ingot.opt.plan.v1");
    hashU8(&hasher, @backingInt(plan.contract));
    hashU8(&hasher, plan.opt_level);
    hashU8(&hasher, plan.max_iterations);
    var bits: u32 = 0;
    if (plan.tabulate) bits |= 1;
    if (plan.select) bits |= 2;
    if (plan.idioms) bits |= 4;
    if (plan.loop_opts) bits |= 8;
    if (plan.loop_vector) bits |= 16;
    if (plan.scalar_loop) bits |= 32;
    if (plan.unroll) bits |= 64;
    if (plan.runtime_unroll) bits |= 128;
    if (plan.rotate) bits |= 256;
    if (plan.slp) bits |= 512;
    if (plan.tail_recursion) bits |= 1024;
    if (plan.inlining) bits |= 2048;
    if (plan.specialize) bits |= 4096;
    if (plan.recursive_inline) bits |= 8192;
    hashU32(&hasher, bits);
    hashU64(&hasher, limits.max_work_credits);
    hashU64(&hasher, limits.max_resident_bytes);
    var allow: u8 = 0;
    if (limits.allow_inline) allow |= 1;
    if (limits.allow_loops) allow |= 2;
    if (limits.allow_vector) allow |= 4;
    if (limits.allow_idioms) allow |= 8;
    if (limits.allow_unroll) allow |= 16;
    hashU8(&hasher, allow);
    hashU32(&hasher, features.instructions);
    hashU32(&hasher, features.blocks);
    hashU32(&hasher, features.edges);
    hashU64(&hasher, features.fingerprint);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

fn hashMix(seed: u64, value: u32) u64 {
    return (seed ^ @as(u64, value)) *% 0x100000001b3;
}

fn saturatingAdd(a: u64, b: u64) u64 {
    return std.math.add(u64, a, b) catch std.math.maxInt(u64);
}

fn saturatingMul(a: u64, b: u64) u64 {
    return std.math.mul(u64, a, b) catch std.math.maxInt(u64);
}

fn hashU8(hasher: *Sha256, value: u8) void {
    hasher.update(&.{value});
}

fn hashU32(hasher: *Sha256, value: u32) void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    hasher.update(&bytes);
}

fn hashU64(hasher: *Sha256, value: u64) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .little);
    hasher.update(&bytes);
}
