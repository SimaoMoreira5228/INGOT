const std = @import("std");
const ir = @import("../ir/mod.zig");
const summary = @import("../summary/mod.zig");

pub const Error = error{
    OutOfMemory,
    ResourceLimit,
    Cancelled,
};

pub const Limits = struct {
    max_modules: usize = 256,
    max_functions: usize = 4096,
    max_instructions: u64 = 1_000_000,
    max_batch_instructions: u64 = 100_000,
    max_workers: usize = 1,
};

pub const Step = struct {
    module_index: u32,
    function_index: u32,
    function: *ir.Function,
    scc: u32,
    cost: u64,
    effects: summary.Effects,
};

pub const Batch = struct {
    start: usize,
    len: usize,
    instructions: u64,
};

pub const Plan = struct {
    gpa: std.mem.Allocator,
    steps: []Step,
    batches: []Batch,
    total_instructions: u64,
    workers: usize,
    effects: summary.Effects,

    pub fn deinit(self: *Plan) void {
        self.gpa.free(self.steps);
        self.gpa.free(self.batches);
        self.* = undefined;
    }
};

// NOTE: a session is single-threaded except for `cancel`, which may be called from another thread.
pub const Session = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    modules: std.ArrayList(*ir.Module) = .empty,
    limits: Limits,
    cancelled: std.atomic.Value(bool) = .init(false),

    pub fn init(gpa: std.mem.Allocator, limits: Limits) Session {
        return .{
            .gpa = gpa,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .limits = limits,
        };
    }

    pub fn deinit(self: *Session) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn addModule(self: *Session, module: *ir.Module) Error!void {
        if (self.cancelled.load(.acquire)) return error.Cancelled;
        if (self.modules.items.len >= self.limits.max_modules) return error.ResourceLimit;
        try self.modules.append(self.arena.allocator(), module);
    }

    pub fn cancel(self: *Session) void {
        self.cancelled.store(true, .release);
    }

    pub fn reset(self: *Session) void {
        self.cancelled.store(false, .release);
    }

    pub fn summarize(self: *Session) Error!summary.Index {
        if (self.cancelled.load(.acquire)) return error.Cancelled;
        return summary.Index.build(self.gpa, self.modules.items) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
        };
    }

    pub fn plan(self: *Session) Error!Plan {
        if (self.cancelled.load(.acquire)) return error.Cancelled;
        if (self.limits.max_workers == 0) return error.ResourceLimit;

        var index = try self.summarize();
        defer index.deinit();

        var total_functions: usize = 0;
        var total_instructions: u64 = 0;
        for (index.entries) |entry| {
            total_functions = std.math.add(usize, total_functions, 1) catch return error.ResourceLimit;
            total_instructions = std.math.add(u64, total_instructions, entry.instructions) catch return error.ResourceLimit;
        }
        if (total_functions > self.limits.max_functions) return error.ResourceLimit;
        if (total_instructions > self.limits.max_instructions) return error.ResourceLimit;

        var steps: std.ArrayList(Step) = .empty;
        errdefer steps.deinit(self.gpa);
        var total_effects = summary.Effects{};
        for (self.modules.items, 0..) |module, module_index| {
            for (module.functions.items, 0..) |func, function_index| {
                const entry = index.find(func) orelse continue;
                const cost: u64 = @max(@as(u64, entry.instructions), 1);
                if (cost > self.limits.max_batch_instructions) return error.ResourceLimit;
                total_effects = total_effects.merge(entry.effects);
                try steps.append(self.gpa, .{
                    .module_index = std.math.cast(u32, module_index) orelse return error.ResourceLimit,
                    .function_index = std.math.cast(u32, function_index) orelse return error.ResourceLimit,
                    .function = func,
                    .scc = entry.scc,
                    .cost = cost,
                    .effects = entry.effects,
                });
            }
        }

        var batches: std.ArrayList(Batch) = .empty;
        errdefer batches.deinit(self.gpa);
        var start: usize = 0;
        var batch_cost: u64 = 0;
        for (steps.items, 0..) |step, index_of_step| {
            const next_cost = std.math.add(u64, batch_cost, step.cost) catch return error.ResourceLimit;
            if (index_of_step > start and next_cost > self.limits.max_batch_instructions) {
                try batches.append(self.gpa, .{
                    .start = start,
                    .len = index_of_step - start,
                    .instructions = batch_cost,
                });
                start = index_of_step;
                batch_cost = 0;
            }
            batch_cost = std.math.add(u64, batch_cost, step.cost) catch return error.ResourceLimit;
        }
        if (steps.items.len > start) {
            try batches.append(self.gpa, .{
                .start = start,
                .len = steps.items.len - start,
                .instructions = batch_cost,
            });
        }

        const step_slice = try steps.toOwnedSlice(self.gpa);
        errdefer self.gpa.free(step_slice);
        const batch_slice = try batches.toOwnedSlice(self.gpa);
        const workers: usize = if (step_slice.len == 0)
            0
        else
            @max(1, @min(self.limits.max_workers, step_slice.len));
        return .{
            .gpa = self.gpa,
            .steps = step_slice,
            .batches = batch_slice,
            .total_instructions = total_instructions,
            .workers = workers,
            .effects = total_effects,
        };
    }
};
