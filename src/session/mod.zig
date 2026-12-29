const std = @import("std");
const ir = @import("../ir/mod.zig");
const object = @import("../emit/mod.zig");
const lazy = @import("../ir/lazy.zig");
const summary = @import("../summary/mod.zig");
const manifest_mod = @import("../manifest/mod.zig");
const import_mod = @import("../import/mod.zig");

pub const Error = error{
    OutOfMemory,
    ResourceLimit,
    Cancelled,
    CompileFailed,
    AlreadyExecuted,
    ManifestFailed,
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
    fragments: ?*object.FragmentCache = null,
    function_workers: usize = 1,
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
    compiled_modules: usize = 0,
    reused_modules: usize = 0,

    pub fn deinit(self: *Result) void {
        for (self.outputs) |output| {
            if (output.bytes.len > 0) self.gpa.free(output.bytes);
        }
        if (self.outputs.len > 0) self.gpa.free(self.outputs);
        self.* = undefined;
    }
};

// NOTE: only `cancel` is thread-safe; parallel execution also needs a thread-safe `gpa`.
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
        // NOTE: a body not yet provided would hash like any other, and a changed one would be reused.
        for (self.modules.items) |module| {
            lazy.materializeNeeded(self.gpa, module) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.CompileFailed,
            };
        }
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
        return self.buildPlan(&index);
    }

    fn buildPlan(self: *Session, index: *const summary.Index) Error!Plan {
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

    fn buildManifest(
        self: *Session,
        index: *const summary.Index,
        options: ExecuteOptions,
    ) Error!manifest_mod.Manifest {
        const environment = manifest_mod.environmentDigest(
            options.arch,
            options.format,
            options.compile_options,
        );
        return manifest_mod.buildWithIndex(
            self.gpa,
            self.modules.items,
            index,
            environment,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ManifestFailed,
        };
    }

    pub fn manifest(self: *Session, options: ExecuteOptions) Error!manifest_mod.Manifest {
        if (self.cancelled.load(.acquire)) return error.Cancelled;
        if (self.executed) return error.AlreadyExecuted;
        var index = try self.summarize();
        defer index.deinit();
        return self.buildManifest(&index, options);
    }

    pub fn invalidate(
        self: *Session,
        previous: *const manifest_mod.Manifest,
        options: ExecuteOptions,
    ) Error!manifest_mod.Changes {
        if (self.cancelled.load(.acquire)) return error.Cancelled;
        if (self.executed) return error.AlreadyExecuted;
        var index = try self.summarize();
        defer index.deinit();
        var current = try self.buildManifest(&index, options);
        defer current.deinit();
        return try previous.diff(self.gpa, &current);
    }

    pub fn importCrossModule(
        self: *Session,
        options: ExecuteOptions,
        limits: import_mod.Limits,
    ) Error!usize {
        if (self.cancelled.load(.acquire)) return error.Cancelled;
        if (self.executed) return error.AlreadyExecuted;
        var index = try self.summarize();
        defer index.deinit();
        var current = try self.buildManifest(&index, options);
        defer current.deinit();
        var total: usize = 0;
        for (self.modules.items) |destination| {
            var result = import_mod.importForModule(
                self.gpa,
                destination,
                &index,
                &current,
                .{ .limits = limits },
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ManifestMismatch => return error.ManifestFailed,
                error.Unsupported => return error.CompileFailed,
            };
            defer result.deinit();
            total += result.imported.len;
        }
        return total;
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

        const stats = try self.runPlan(&execution_plan, options, outputs, null, null);
        return .{
            .gpa = self.gpa,
            .outputs = outputs,
            .peak_workers = stats.peak_workers,
            .peak_instructions = stats.peak_instructions,
            .peak_bytes = stats.peak_bytes,
            .compiled_modules = execution_plan.tasks.len,
        };
    }

    pub fn executeIncremental(
        self: *Session,
        options: ExecuteOptions,
        previous_manifest: *const manifest_mod.Manifest,
        previous_outputs: []const Output,
    ) Error!Result {
        if (self.cancelled.load(.acquire)) return error.Cancelled;
        if (self.executed) return error.AlreadyExecuted;
        if (self.limits.max_workers == 0) return error.ResourceLimit;

        var index = try self.summarize();
        defer index.deinit();
        var execution_plan = try self.buildPlan(&index);
        defer execution_plan.deinit();
        var current_manifest = try self.buildManifest(&index, options);
        defer current_manifest.deinit();
        var changes = try previous_manifest.diff(self.gpa, &current_manifest);
        defer changes.deinit();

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

        const previous_by_module = try self.gpa.alloc(?[]const u8, self.modules.items.len);
        defer self.gpa.free(previous_by_module);
        for (previous_by_module) |*slot| slot.* = null;
        for (previous_outputs) |output| {
            if (output.module_index >= previous_by_module.len) continue;
            previous_by_module[output.module_index] = output.bytes;
        }

        var import_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer import_arena.deinit();
        var blocked_by_module: ?[][]bool = null;
        if (options.fragments != null) {
            const import_allocator = import_arena.allocator();
            const masks = try import_allocator.alloc([]bool, self.modules.items.len);
            for (self.modules.items, 0..) |module, module_index| {
                masks[module_index] = try changes.blockedFunctions(
                    import_allocator,
                    @intCast(module_index),
                    module.functions.items.len,
                );
            }
            blocked_by_module = masks;
        }

        const compile_mask = try self.gpa.alloc(bool, execution_plan.tasks.len);
        defer self.gpa.free(compile_mask);
        var reused: usize = 0;
        var compiled: usize = 0;
        for (execution_plan.tasks, outputs, compile_mask) |task, *output, *should_compile| {
            const reusable = !changes.moduleInvalid(task.module_index) and
                task.module_index < previous_by_module.len and
                previous_by_module[task.module_index] != null;
            if (reusable) {
                const previous = previous_by_module[task.module_index].?;
                output.bytes = if (previous.len == 0) &.{} else try self.gpa.dupe(u8, previous);
                should_compile.* = false;
                reused += 1;
            } else {
                should_compile.* = true;
                compiled += 1;
            }
        }

        self.executed = true;
        if (execution_plan.tasks.len == 0) {
            return .{
                .gpa = self.gpa,
                .outputs = outputs,
                .peak_workers = 0,
                .peak_instructions = 0,
                .peak_bytes = 0,
                .compiled_modules = 0,
                .reused_modules = 0,
            };
        }

        const stats = try self.runPlan(&execution_plan, options, outputs, compile_mask, blocked_by_module);
        return .{
            .gpa = self.gpa,
            .outputs = outputs,
            .peak_workers = stats.peak_workers,
            .peak_instructions = stats.peak_instructions,
            .peak_bytes = stats.peak_bytes,
            .compiled_modules = compiled,
            .reused_modules = reused,
        };
    }

    fn runPlan(
        self: *Session,
        execution_plan: *const Plan,
        options: ExecuteOptions,
        outputs: []Output,
        compile_mask: ?[]const bool,
        import_blocked: ?[][]bool,
    ) Error!ExecutionStats {
        var enabled: usize = 0;
        for (execution_plan.tasks, 0..) |_, task_index| {
            if (compile_mask) |mask| {
                if (!mask[task_index]) continue;
            }
            enabled += 1;
        }
        if (enabled == 0) return .{};

        const errors = try self.gpa.alloc(?Error, execution_plan.tasks.len);
        defer self.gpa.free(errors);
        for (errors) |*failure| failure.* = null;

        const worker_count = @max(1, @min(self.limits.max_workers, enabled));
        const slots = try self.gpa.alloc(?*ir.Context, worker_count);
        defer self.gpa.free(slots);
        for (slots) |*slot| slot.* = null;

        var threaded = std.Io.Threaded.init_single_threaded;
        const io = threaded.io();
        var state = ExecutorState{
            .session = self,
            .plan = execution_plan,
            .options = options,
            .outputs = outputs,
            .errors = errors,
            .slots = slots,
            .worker_count = worker_count,
            .task_mask = compile_mask,
            .import_blocked = import_blocked,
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

const ExecutionStats = struct {
    peak_workers: usize = 0,
    peak_instructions: u64 = 0,
    peak_bytes: u64 = 0,
};

const ExecutorState = struct {
    session: *Session,
    plan: *const Plan,
    options: ExecuteOptions,
    outputs: []Output,
    errors: []?Error,
    slots: []?*ir.Context,
    worker_count: usize,
    task_mask: ?[]const bool,
    import_blocked: ?[][]bool,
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
            while (self.next_task < self.plan.tasks.len and !self.taskEnabled(self.next_task)) {
                self.next_task += 1;
            }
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

    fn taskEnabled(self: *const ExecutorState, task_index: usize) bool {
        return if (self.task_mask) |mask| mask[task_index] else true;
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
        const blocked = if (state.import_blocked) |masks| masks[task.module_index] else &.{};
        const bytes = object.emitObjectBytesForArchFormatWithFunctionOptions(
            state.session.gpa,
            module,
            state.options.compile_options,
            state.options.arch,
            state.options.format,
            .{
                .fragments = state.options.fragments,
                .workers = state.options.function_workers,
                .blocked_functions = blocked,
            },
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
