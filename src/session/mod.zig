const std = @import("std");
const ir = @import("../ir/mod.zig");
const object = @import("../emit/mod.zig");
const summary = @import("../summary/mod.zig");

pub const Error = error{
    OutOfMemory,
    ResourceLimit,
    Cancelled,
    CompileFailed,
    AlreadyExecuted,
};

pub const Limits = struct {
    max_modules: usize = 256,
    max_functions: usize = 4096,
    max_instructions: u64 = 1_000_000,
    max_batch_instructions: u64 = 100_000,
    max_memory_bytes: u64 = 64 * 1024 * 1024,
    max_workers: usize = 1,
};

pub const Step = struct {
    module_index: u32,
    function_index: u32,
    function: *ir.Function,
    scc: u32,
    cost: u64,
    estimated_bytes: u64,
    effects: summary.Effects,
};

pub const Batch = struct {
    start: usize,
    len: usize,
    instructions: u64,
};

pub const Task = struct {
    module_index: u32,
    first_step: usize,
    step_count: usize,
    instructions: u64,
    estimated_bytes: u64,
    effects: summary.Effects,
};

pub const Plan = struct {
    gpa: std.mem.Allocator,
    steps: []Step,
    batches: []Batch,
    tasks: []Task,
    total_instructions: u64,
    workers: usize,
    effects: summary.Effects,

    pub fn deinit(self: *Plan) void {
        if (self.steps.len > 0) self.gpa.free(self.steps);
        if (self.batches.len > 0) self.gpa.free(self.batches);
        if (self.tasks.len > 0) self.gpa.free(self.tasks);
        self.* = undefined;
    }
};

pub const ExecuteOptions = struct {
    arch: object.Arch = .x86_64,
    format: object.ObjectFormat = .elf,
    compile_options: object.CompileOptions = .{},
};

pub const Output = struct {
    module_index: u32,
    bytes: []u8,
};

pub const Result = struct {
    gpa: std.mem.Allocator,
    outputs: []Output,
    peak_workers: usize,
    peak_instructions: u64,
    peak_bytes: u64,

    pub fn deinit(self: *Result) void {
        for (self.outputs) |output| {
            if (output.bytes.len > 0) self.gpa.free(output.bytes);
        }
        if (self.outputs.len > 0) self.gpa.free(self.outputs);
        self.* = undefined;
    }
};

// NOTE: a session is single-threaded except for `cancel`, which may be called from another thread.
// Output allocation uses `gpa`, so parallel execution requires an allocator safe for concurrent use.
pub const Session = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    modules: std.ArrayList(*ir.Module) = .empty,
    limits: Limits,
    cancelled: std.atomic.Value(bool) = .init(false),
    executed: bool = false,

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
        if (self.executed) return error.AlreadyExecuted;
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
        if (self.executed) return error.AlreadyExecuted;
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
        var tasks: std.ArrayList(Task) = .empty;
        errdefer tasks.deinit(self.gpa);
        var total_effects = summary.Effects{};
        for (self.modules.items, 0..) |module, module_index| {
            const first_step = steps.items.len;
            var task_instructions: u64 = 0;
            var task_bytes: u64 = 64 * 1024;
            var task_effects = summary.Effects{};
            for (module.functions.items, 0..) |func, function_index| {
                const entry = index.find(func) orelse continue;
                const cost: u64 = @max(@as(u64, entry.instructions), 1);
                if (cost > self.limits.max_batch_instructions) return error.ResourceLimit;
                const estimated_bytes = estimateEntryBytes(entry);
                task_instructions = std.math.add(u64, task_instructions, cost) catch return error.ResourceLimit;
                task_bytes = saturatingAdd(task_bytes, estimated_bytes);
                task_effects = task_effects.merge(entry.effects);
                total_effects = total_effects.merge(entry.effects);
                try steps.append(self.gpa, .{
                    .module_index = std.math.cast(u32, module_index) orelse return error.ResourceLimit,
                    .function_index = std.math.cast(u32, function_index) orelse return error.ResourceLimit,
                    .function = func,
                    .scc = entry.scc,
                    .cost = cost,
                    .estimated_bytes = estimated_bytes,
                    .effects = entry.effects,
                });
            }
            if (task_bytes > self.limits.max_memory_bytes) return error.ResourceLimit;
            try tasks.append(self.gpa, .{
                .module_index = std.math.cast(u32, module_index) orelse return error.ResourceLimit,
                .first_step = first_step,
                .step_count = steps.items.len - first_step,
                .instructions = task_instructions,
                .estimated_bytes = task_bytes,
                .effects = task_effects,
            });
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
        errdefer self.gpa.free(batch_slice);
        const task_slice = try tasks.toOwnedSlice(self.gpa);
        const workers: usize = if (task_slice.len == 0)
            0
        else
            @max(1, @min(self.limits.max_workers, task_slice.len));
        return .{
            .gpa = self.gpa,
            .steps = step_slice,
            .batches = batch_slice,
            .tasks = task_slice,
            .total_instructions = total_instructions,
            .workers = workers,
            .effects = total_effects,
        };
    }

    pub fn execute(self: *Session, options: ExecuteOptions) Error!Result {
        if (self.cancelled.load(.acquire)) return error.Cancelled;
        if (self.executed) return error.AlreadyExecuted;

        var execution_plan = try self.plan();
        defer execution_plan.deinit();
        self.executed = true;

        const outputs = try self.gpa.alloc(Output, execution_plan.tasks.len);
        for (execution_plan.tasks, outputs) |task, *output| {
            output.* = .{ .module_index = task.module_index, .bytes = &.{} };
        }
        errdefer {
            for (outputs) |output| {
                if (output.bytes.len > 0) self.gpa.free(output.bytes);
            }
            if (outputs.len > 0) self.gpa.free(outputs);
        }
        if (execution_plan.tasks.len == 0) {
            return .{
                .gpa = self.gpa,
                .outputs = outputs,
                .peak_workers = 0,
                .peak_instructions = 0,
                .peak_bytes = 0,
            };
        }

        const errors = try self.gpa.alloc(?Error, execution_plan.tasks.len);
        defer self.gpa.free(errors);
        for (errors) |*failure| failure.* = null;

        const worker_count = execution_plan.workers;
        const slots = try self.gpa.alloc(?*ir.Context, worker_count);
        defer self.gpa.free(slots);
        for (slots) |*slot| slot.* = null;

        var threaded = std.Io.Threaded.init_single_threaded;
        const io = threaded.io();
        var state = ExecutorState{
            .session = self,
            .plan = &execution_plan,
            .options = options,
            .outputs = outputs,
            .errors = errors,
            .slots = slots,
            .worker_count = worker_count,
            .io = io,
        };

        const threads = try self.gpa.alloc(std.Thread, worker_count - 1);
        defer self.gpa.free(threads);
        var spawned: usize = 0;
        while (spawned < threads.len) : (spawned += 1) {
            threads[spawned] = std.Thread.spawn(.{}, workerMain, .{ &state, spawned }) catch break;
        }
        workerMain(&state, spawned);
        for (threads[0..spawned]) |thread| thread.join();

        if (self.cancelled.load(.acquire)) return error.Cancelled;
        for (errors) |failure| {
            const found = failure orelse continue;
            return found;
        }
        return .{
            .gpa = self.gpa,
            .outputs = outputs,
            .peak_workers = state.peak_workers,
            .peak_instructions = state.peak_instructions,
            .peak_bytes = state.peak_bytes,
        };
    }
};

fn saturatingAdd(a: u64, b: u64) u64 {
    return std.math.add(u64, a, b) catch std.math.maxInt(u64);
}

fn saturatingMul(a: u64, b: u64) u64 {
    return std.math.mul(u64, a, b) catch std.math.maxInt(u64);
}

fn estimateEntryBytes(entry: *const summary.Entry) u64 {
    const instructions = saturatingMul(@as(u64, entry.instructions), 256);
    const blocks = saturatingMul(@as(u64, entry.blocks), 256);
    return saturatingAdd(4096, saturatingAdd(instructions, blocks));
}

const ExecutorState = struct {
    session: *Session,
    plan: *const Plan,
    options: ExecuteOptions,
    outputs: []Output,
    errors: []?Error,
    slots: []?*ir.Context,
    worker_count: usize,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    next_task: usize = 0,
    active_tasks: usize = 0,
    active_instructions: u64 = 0,
    active_bytes: u64 = 0,
    peak_workers: usize = 0,
    peak_instructions: u64 = 0,
    peak_bytes: u64 = 0,

    fn waitForTask(self: *ExecutorState, slot: usize) ?usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            if (self.session.cancelled.load(.acquire)) return null;
            if (self.next_task >= self.plan.tasks.len) return null;
            const task = self.plan.tasks[self.next_task];
            const module = self.session.modules.items[task.module_index];
            if (!self.canAdmit(task, module.ctx)) {
                self.condition.waitUncancelable(self.io, &self.mutex);
                continue;
            }
            const index = self.next_task;
            self.next_task += 1;
            self.slots[slot] = module.ctx;
            self.active_tasks += 1;
            self.active_instructions = saturatingAdd(self.active_instructions, task.instructions);
            self.active_bytes = saturatingAdd(self.active_bytes, task.estimated_bytes);
            self.peak_workers = @max(self.peak_workers, self.active_tasks);
            self.peak_instructions = @max(self.peak_instructions, self.active_instructions);
            self.peak_bytes = @max(self.peak_bytes, self.active_bytes);
            return index;
        }
    }

    fn canAdmit(self: *const ExecutorState, task: Task, context: *ir.Context) bool {
        if (self.active_tasks >= self.worker_count) return false;
        for (self.slots) |maybe| {
            if (maybe) |active| {
                if (active == context) return false;
            }
        }
        if (self.active_tasks > 0) {
            if (saturatingAdd(self.active_instructions, task.instructions) > self.session.limits.max_batch_instructions) {
                return false;
            }
            if (saturatingAdd(self.active_bytes, task.estimated_bytes) > self.session.limits.max_memory_bytes) {
                return false;
            }
        }
        return true;
    }

    fn finishTask(
        self: *ExecutorState,
        slot: usize,
        task_index: usize,
        bytes: ?[]u8,
        failure: ?Error,
    ) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const task = self.plan.tasks[task_index];
        if (bytes) |data| {
            self.outputs[task_index].bytes = data;
        } else {
            self.errors[task_index] = failure orelse error.CompileFailed;
        }
        self.slots[slot] = null;
        self.active_tasks -= 1;
        self.active_instructions = saturatingSub(self.active_instructions, task.instructions);
        self.active_bytes = saturatingSub(self.active_bytes, task.estimated_bytes);
        self.condition.broadcast(self.io);
    }
};

fn saturatingSub(a: u64, b: u64) u64 {
    return if (a > b) a - b else 0;
}

fn workerMain(state: *ExecutorState, slot: usize) void {
    while (state.waitForTask(slot)) |task_index| {
        const task = state.plan.tasks[task_index];
        const module = state.session.modules.items[task.module_index];
        const bytes = object.emitObjectBytesForArchFormat(
            state.session.gpa,
            module,
            state.options.compile_options,
            state.options.arch,
            state.options.format,
        ) catch |err| switch (err) {
            error.OutOfMemory => {
                state.finishTask(slot, task_index, null, error.OutOfMemory);
                continue;
            },
            else => {
                state.finishTask(slot, task_index, null, error.CompileFailed);
                continue;
            },
        };
        state.finishTask(slot, task_index, bytes, null);
    }
}
