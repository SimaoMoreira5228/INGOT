const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const session_mod = @import("../../../src/session/mod.zig");
const object = @import("../../../src/emit/mod.zig");

const alloc = std.testing.allocator;

const first_source =
    \\func @first(%x: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 1
    \\  ret %a
    \\}
    \\func @second(%p: ptr) -> i64 {
    \\entry:
    \\  %v = load.i64 %p, align 8
    \\  ret %v
    \\}
    \\
;

const second_source =
    \\func @third(%x: i64) -> i64 {
    \\entry:
    \\  %a = mul.i64 %x, 3
    \\  %b = add.i64 %a, 1
    \\  ret %b
    \\}
    \\
;

test "session plan is deterministic, ordered and bounded into batches" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const first = try text.parseModule(alloc, &ctx, first_source);
    const second = try text.parseModule(alloc, &ctx, second_source);
    try verifier.verifyModule(alloc, first);
    try verifier.verifyModule(alloc, second);

    var session = session_mod.Session.init(alloc, .{
        .max_workers = 2,
        .max_batch_instructions = 6,
    });
    defer session.deinit();
    try session.addModule(first);
    try session.addModule(second);

    var first_plan = try session.plan();
    defer first_plan.deinit();
    var second_plan = try session.plan();
    defer second_plan.deinit();

    try std.testing.expectEqual(@as(usize, 3), first_plan.steps.len);
    try std.testing.expectEqual(@as(usize, 3), second_plan.steps.len);
    try std.testing.expectEqual(@as(usize, 2), first_plan.workers);
    try std.testing.expectEqual(first_plan.total_instructions, second_plan.total_instructions);

    const expected_names = [_][]const u8{ "first", "second", "third" };
    for (first_plan.steps, second_plan.steps, expected_names) |one, two, name| {
        try std.testing.expectEqual(one.function, two.function);
        try std.testing.expectEqual(one.scc, two.scc);
        try std.testing.expectEqual(one.cost, two.cost);
        try std.testing.expectEqual(one.effects, two.effects);
        try std.testing.expectEqualStrings(name, one.function.name);
    }
    try std.testing.expect(first_plan.effects.reads_memory);
    try std.testing.expect(!first_plan.effects.unknown_call);

    try std.testing.expect(first_plan.batches.len >= 2);
    var covered: usize = 0;
    for (first_plan.batches) |batch| {
        try std.testing.expect(batch.len > 0);
        try std.testing.expect(batch.start == covered);
        try std.testing.expect(batch.instructions <= 6);
        covered += batch.len;
    }
    try std.testing.expectEqual(first_plan.steps.len, covered);
}

test "session rejects work over its admission limits and honors cancellation" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, first_source);
    try verifier.verifyModule(alloc, module);

    {
        var session = session_mod.Session.init(alloc, .{ .max_modules = 0 });
        defer session.deinit();
        try std.testing.expectError(error.ResourceLimit, session.addModule(module));
    }
    {
        var session = session_mod.Session.init(alloc, .{ .max_functions = 1 });
        defer session.deinit();
        try session.addModule(module);
        try std.testing.expectError(error.ResourceLimit, session.plan());
    }
    {
        var session = session_mod.Session.init(alloc, .{ .max_instructions = 1 });
        defer session.deinit();
        try session.addModule(module);
        try std.testing.expectError(error.ResourceLimit, session.plan());
    }
    {
        var session = session_mod.Session.init(alloc, .{ .max_batch_instructions = 1 });
        defer session.deinit();
        try session.addModule(module);
        try std.testing.expectError(error.ResourceLimit, session.plan());
    }
    {
        var session = session_mod.Session.init(alloc, .{ .max_workers = 0 });
        defer session.deinit();
        try session.addModule(module);
        try std.testing.expectError(error.ResourceLimit, session.plan());
    }
    {
        var session = session_mod.Session.init(alloc, .{});
        defer session.deinit();
        try session.addModule(module);
        session.cancel();
        try std.testing.expectError(error.Cancelled, session.addModule(module));
        try std.testing.expectError(error.Cancelled, session.summarize());
        try std.testing.expectError(error.Cancelled, session.plan());
        session.reset();
        var plan = try session.plan();
        defer plan.deinit();
        try std.testing.expectEqual(@as(usize, 2), plan.steps.len);
    }
}

const left_source =
    \\func @left(%x: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 1
    \\  ret %a
    \\}
    \\
;

const right_source =
    \\func @right(%x: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 2
    \\  ret %a
    \\}
    \\
;

const ModuleSet = struct {
    contexts: [2]ir.Context = undefined,
    modules: [2]*ir.Module = undefined,

    fn init(self: *ModuleSet) !void {
        self.contexts[0] = try ir.Context.init(std.heap.c_allocator);
        errdefer self.contexts[0].deinit();
        self.contexts[1] = try ir.Context.init(std.heap.c_allocator);
        errdefer self.contexts[1].deinit();
        self.modules[0] = try text.parseModule(std.heap.c_allocator, &self.contexts[0], left_source);
        self.modules[1] = try text.parseModule(std.heap.c_allocator, &self.contexts[1], right_source);
        try verifier.verifyModule(std.heap.c_allocator, self.modules[0]);
        try verifier.verifyModule(std.heap.c_allocator, self.modules[1]);
    }

    fn deinit(self: *ModuleSet) void {
        self.contexts[1].deinit();
        self.contexts[0].deinit();
    }
};

test "session executes serial and parallel plans with identical ordered outputs" {
    var serial_set = ModuleSet{};
    try serial_set.init();
    defer serial_set.deinit();
    var serial = session_mod.Session.init(std.heap.c_allocator, .{
        .max_workers = 1,
        .max_batch_instructions = 100_000,
        .max_memory_bytes = 16 * 1024 * 1024,
    });
    defer serial.deinit();
    for (serial_set.modules) |module| try serial.addModule(module);
    var serial_result = try serial.execute(.{ .compile_options = .{ .opt_level = 1 } });
    defer serial_result.deinit();

    var parallel_set = ModuleSet{};
    try parallel_set.init();
    defer parallel_set.deinit();
    var parallel = session_mod.Session.init(std.heap.c_allocator, .{
        .max_workers = 2,
        .max_batch_instructions = 100_000,
        .max_memory_bytes = 16 * 1024 * 1024,
    });
    defer parallel.deinit();
    for (parallel_set.modules) |module| try parallel.addModule(module);
    var parallel_result = try parallel.execute(.{ .compile_options = .{ .opt_level = 1 } });
    defer parallel_result.deinit();

    try std.testing.expectEqual(@as(usize, 2), serial_result.outputs.len);
    try std.testing.expectEqual(@as(usize, 2), parallel_result.outputs.len);
    try std.testing.expect(serial_result.peak_workers <= 1);
    try std.testing.expect(parallel_result.peak_workers <= 2);
    for (serial_result.outputs, parallel_result.outputs, 0..) |single, multi, index| {
        try std.testing.expectEqual(@as(u32, @intCast(index)), single.module_index);
        try std.testing.expectEqual(single.module_index, multi.module_index);
        try std.testing.expectEqualSlices(u8, single.bytes, multi.bytes);
        try std.testing.expect(std.mem.startsWith(u8, single.bytes, "\x7fELF"));
    }
}

test "session executor enforces instruction and memory admission" {
    var instruction_set = ModuleSet{};
    try instruction_set.init();
    defer instruction_set.deinit();
    var instruction_session = session_mod.Session.init(std.heap.c_allocator, .{ .max_workers = 2 });
    defer instruction_session.deinit();
    for (instruction_set.modules) |module| try instruction_session.addModule(module);
    var probe = try instruction_session.plan();
    defer probe.deinit();
    try std.testing.expectEqual(@as(usize, 2), probe.tasks.len);
    const task_instructions = probe.tasks[0].instructions;
    const task_bytes = probe.tasks[0].estimated_bytes;
    try std.testing.expectEqual(task_instructions, probe.tasks[1].instructions);
    try std.testing.expectEqual(task_bytes, probe.tasks[1].estimated_bytes);
    instruction_session.limits.max_batch_instructions = task_instructions;
    instruction_session.limits.max_memory_bytes = task_bytes * 2;
    var instruction_result = try instruction_session.execute(.{});
    defer instruction_result.deinit();
    try std.testing.expectEqual(@as(usize, 1), instruction_result.peak_workers);
    try std.testing.expect(instruction_result.peak_instructions <= task_instructions);

    var memory_set = ModuleSet{};
    try memory_set.init();
    defer memory_set.deinit();
    var memory_session = session_mod.Session.init(std.heap.c_allocator, .{ .max_workers = 2 });
    defer memory_session.deinit();
    for (memory_set.modules) |module| try memory_session.addModule(module);
    var memory_probe = try memory_session.plan();
    defer memory_probe.deinit();
    const memory_task_bytes = memory_probe.tasks[0].estimated_bytes;
    memory_session.limits.max_memory_bytes = memory_task_bytes;
    var memory_result = try memory_session.execute(.{});
    defer memory_result.deinit();
    try std.testing.expectEqual(@as(usize, 1), memory_result.peak_workers);
    try std.testing.expect(memory_result.peak_bytes <= memory_task_bytes);
}

test "session executor honors cancellation and memory rejection" {
    var set = ModuleSet{};
    try set.init();
    defer set.deinit();
    var session = session_mod.Session.init(std.heap.c_allocator, .{ .max_workers = 2 });
    defer session.deinit();
    for (set.modules) |module| try session.addModule(module);
    session.cancel();
    try std.testing.expectError(error.Cancelled, session.execute(.{}));
    session.reset();
    var result = try session.execute(.{});
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 2), result.outputs.len);
    try std.testing.expectError(error.AlreadyExecuted, session.execute(.{}));
    try std.testing.expectError(error.AlreadyExecuted, session.plan());
    try std.testing.expectError(error.AlreadyExecuted, session.addModule(set.modules[0]));

    var rejected_set = ModuleSet{};
    try rejected_set.init();
    defer rejected_set.deinit();
    var rejected = session_mod.Session.init(std.heap.c_allocator, .{
        .max_memory_bytes = 1,
    });
    defer rejected.deinit();
    for (rejected_set.modules) |module| try rejected.addModule(module);
    try std.testing.expectError(error.ResourceLimit, rejected.execute(.{}));
}

const caller_source =
    \\func @caller(%x: i64) -> i64 {
    \\entry:
    \\  %v = call.i64 @leaf(%x)
    \\  ret %v
    \\}
    \\
;

const leaf_add_one_source =
    \\func @leaf(%x: i64) -> i64 {
    \\entry:
    \\  %one = const.i64 1
    \\  %value = add.i64 %x, %one
    \\  ret %value
    \\}
    \\
;

const leaf_add_two_source =
    \\func @leaf(%x: i64) -> i64 {
    \\entry:
    \\  %two = const.i64 2
    \\  %value = add.i64 %x, %two
    \\  ret %value
    \\}
    \\
;

const leaf_trap_source =
    \\func @leaf(%x: i64) -> i64 {
    \\entry:
    \\  %value = sdiv.i64 %x, %x
    \\  ret %value
    \\}
    \\
;

const IncrementalSet = struct {
    contexts: [2]ir.Context = undefined,
    modules: [2]*ir.Module = undefined,

    fn init(self: *IncrementalSet, sources: []const []const u8) !void {
        std.debug.assert(sources.len == 2);
        self.contexts[0] = try ir.Context.init(std.heap.c_allocator);
        errdefer self.contexts[0].deinit();
        self.contexts[1] = try ir.Context.init(std.heap.c_allocator);
        errdefer self.contexts[1].deinit();
        for (sources, 0..) |source, index| {
            self.modules[index] = try text.parseModule(std.heap.c_allocator, &self.contexts[index], source);
            try verifier.verifyModule(std.heap.c_allocator, self.modules[index]);
        }
    }

    fn deinit(self: *IncrementalSet) void {
        self.contexts[1].deinit();
        self.contexts[0].deinit();
    }
};

test "session incremental execution reuses modules whose consumed summaries stay green" {
    const options = session_mod.ExecuteOptions{ .compile_options = .{ .opt_level = 1 } };

    var old_set = IncrementalSet{};
    try old_set.init(&.{ caller_source, leaf_add_one_source });
    defer old_set.deinit();
    var old_session = session_mod.Session.init(std.heap.c_allocator, .{
        .max_workers = 2,
        .max_batch_instructions = 100_000,
        .max_memory_bytes = 16 * 1024 * 1024,
    });
    defer old_session.deinit();
    for (old_set.modules) |module| try old_session.addModule(module);
    var old_manifest = try old_session.manifest(options);
    defer old_manifest.deinit();
    var old_result = try old_session.execute(options);
    defer old_result.deinit();
    try std.testing.expectEqual(@as(usize, 2), old_result.compiled_modules);

    var changed_set = IncrementalSet{};
    try changed_set.init(&.{ caller_source, leaf_add_two_source });
    defer changed_set.deinit();
    var changed_session = session_mod.Session.init(std.heap.c_allocator, .{
        .max_workers = 2,
        .max_batch_instructions = 100_000,
        .max_memory_bytes = 16 * 1024 * 1024,
    });
    defer changed_session.deinit();
    for (changed_set.modules) |module| try changed_session.addModule(module);

    var changes = try changed_session.invalidate(&old_manifest, options);
    defer changes.deinit();
    try std.testing.expect(!changes.moduleInvalid(0));
    try std.testing.expect(changes.moduleInvalid(1));
    try std.testing.expectEqual(@as(usize, 1), changes.invalid_modules);

    var incremental = try changed_session.executeIncremental(options, &old_manifest, old_result.outputs);
    defer incremental.deinit();
    try std.testing.expectEqual(@as(usize, 1), incremental.compiled_modules);
    try std.testing.expectEqual(@as(usize, 1), incremental.reused_modules);
    try std.testing.expectEqualSlices(u8, old_result.outputs[0].bytes, incremental.outputs[0].bytes);

    var clean_set = IncrementalSet{};
    try clean_set.init(&.{ caller_source, leaf_add_two_source });
    defer clean_set.deinit();
    var clean_session = session_mod.Session.init(std.heap.c_allocator, .{
        .max_workers = 2,
        .max_batch_instructions = 100_000,
        .max_memory_bytes = 16 * 1024 * 1024,
    });
    defer clean_session.deinit();
    for (clean_set.modules) |module| try clean_session.addModule(module);
    var clean = try clean_session.execute(options);
    defer clean.deinit();
    for (incremental.outputs, clean.outputs) |incremental_output, clean_output| {
        try std.testing.expectEqual(incremental_output.module_index, clean_output.module_index);
        try std.testing.expectEqualSlices(u8, incremental_output.bytes, clean_output.bytes);
    }

    var semantic_set = IncrementalSet{};
    try semantic_set.init(&.{ caller_source, leaf_trap_source });
    defer semantic_set.deinit();
    var semantic_session = session_mod.Session.init(std.heap.c_allocator, .{
        .max_workers = 2,
        .max_batch_instructions = 100_000,
        .max_memory_bytes = 16 * 1024 * 1024,
    });
    defer semantic_session.deinit();
    for (semantic_set.modules) |module| try semantic_session.addModule(module);
    var semantic_changes = try semantic_session.invalidate(&old_manifest, options);
    defer semantic_changes.deinit();
    try std.testing.expect(semantic_changes.moduleInvalid(0));
    try std.testing.expect(semantic_changes.moduleInvalid(1));
    var semantic = try semantic_session.executeIncremental(options, &old_manifest, old_result.outputs);
    defer semantic.deinit();
    try std.testing.expectEqual(@as(usize, 2), semantic.compiled_modules);
    try std.testing.expectEqual(@as(usize, 0), semantic.reused_modules);
}

test "session incremental execution invalidates every module when target options change" {
    const first_options = session_mod.ExecuteOptions{ .compile_options = .{ .opt_level = 0 } };
    const second_options = session_mod.ExecuteOptions{ .compile_options = .{ .opt_level = 2 } };

    var set = IncrementalSet{};
    try set.init(&.{ caller_source, leaf_add_one_source });
    defer set.deinit();
    var first_session = session_mod.Session.init(std.heap.c_allocator, .{
        .max_workers = 2,
        .max_batch_instructions = 100_000,
        .max_memory_bytes = 16 * 1024 * 1024,
    });
    defer first_session.deinit();
    for (set.modules) |module| try first_session.addModule(module);
    var first_manifest = try first_session.manifest(first_options);
    defer first_manifest.deinit();
    var first_result = try first_session.execute(first_options);
    defer first_result.deinit();

    var second_set = IncrementalSet{};
    try second_set.init(&.{ caller_source, leaf_add_one_source });
    defer second_set.deinit();
    var second_session = session_mod.Session.init(std.heap.c_allocator, .{
        .max_workers = 2,
        .max_batch_instructions = 100_000,
        .max_memory_bytes = 16 * 1024 * 1024,
    });
    defer second_session.deinit();
    for (second_set.modules) |module| try second_session.addModule(module);
    var changes = try second_session.invalidate(&first_manifest, second_options);
    defer changes.deinit();
    try std.testing.expect(changes.environment_changed);
    try std.testing.expectEqual(@as(usize, 2), changes.invalid_modules);
    var result = try second_session.executeIncremental(second_options, &first_manifest, first_result.outputs);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 2), result.compiled_modules);
    try std.testing.expectEqual(@as(usize, 0), result.reused_modules);
}

const combined_source_one = caller_source ++ leaf_add_one_source;
const combined_source_trap = caller_source ++ leaf_trap_source;

const SingleSet = struct {
    ctx: ir.Context = undefined,
    module: *ir.Module = undefined,
    initialized: bool = false,

    fn init(self: *SingleSet, source: []const u8) !void {
        self.ctx = try ir.Context.init(std.heap.c_allocator);
        self.initialized = true;
        errdefer self.deinit();
        self.module = try text.parseModule(std.heap.c_allocator, &self.ctx, source);
        try verifier.verifyModule(std.heap.c_allocator, self.module);
    }

    fn deinit(self: *SingleSet) void {
        if (!self.initialized) return;
        self.ctx.deinit();
        self.initialized = false;
    }
};

test "session compiles functions in parallel with manifest-guided fragment import" {
    var cache = object.FragmentCache.init(std.heap.c_allocator);
    defer cache.deinit();
    const options = session_mod.ExecuteOptions{
        .compile_options = .{ .opt_level = 1 },
        .fragments = &cache,
        .function_workers = 2,
    };

    var serial_one_set = SingleSet{};
    try serial_one_set.init(combined_source_one);
    defer serial_one_set.deinit();
    const serial_one = try object.emitObjectBytesForArchFormat(
        std.heap.c_allocator,
        serial_one_set.module,
        options.compile_options,
        .x86_64,
        .elf,
    );
    defer std.heap.c_allocator.free(serial_one);

    var old_set = SingleSet{};
    try old_set.init(combined_source_one);
    defer old_set.deinit();
    var old_session = session_mod.Session.init(std.heap.c_allocator, .{
        .max_workers = 1,
        .max_batch_instructions = 100_000,
        .max_memory_bytes = 16 * 1024 * 1024,
    });
    defer old_session.deinit();
    try old_session.addModule(old_set.module);
    var old_manifest = try old_session.manifest(options);
    defer old_manifest.deinit();
    var old_result = try old_session.execute(options);
    defer old_result.deinit();
    try std.testing.expectEqualSlices(u8, serial_one, old_result.outputs[0].bytes);
    try std.testing.expectEqual(@as(usize, 2), cache.stats.misses);

    var serial_trap_set = SingleSet{};
    try serial_trap_set.init(combined_source_trap);
    defer serial_trap_set.deinit();
    const serial_trap = try object.emitObjectBytesForArchFormat(
        std.heap.c_allocator,
        serial_trap_set.module,
        options.compile_options,
        .x86_64,
        .elf,
    );
    defer std.heap.c_allocator.free(serial_trap);

    var new_set = SingleSet{};
    try new_set.init(combined_source_trap);
    defer new_set.deinit();
    var new_session = session_mod.Session.init(std.heap.c_allocator, .{
        .max_workers = 1,
        .max_batch_instructions = 100_000,
        .max_memory_bytes = 16 * 1024 * 1024,
    });
    defer new_session.deinit();
    try new_session.addModule(new_set.module);
    var changes = try new_session.invalidate(&old_manifest, options);
    defer changes.deinit();
    try std.testing.expect(changes.moduleInvalid(0));
    try std.testing.expectEqual(@as(usize, 2), changes.invalid_functions);

    var result = try new_session.executeIncremental(options, &old_manifest, old_result.outputs);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 1), result.compiled_modules);
    try std.testing.expectEqual(@as(usize, 0), result.reused_modules);
    try std.testing.expectEqualSlices(u8, serial_trap, result.outputs[0].bytes);
    try std.testing.expectEqual(@as(usize, 0), cache.stats.hits);
    try std.testing.expectEqual(@as(usize, 2), cache.stats.misses);
    try std.testing.expect(cache.stats.writes >= 3);
}

// NOTE: holds back the body of a parsed function, to hand it over when it is asked for.
const HeldBody = struct {
    func: *ir.Function,
    blocks: @FieldType(ir.Function, "blocks"),
    entry: @FieldType(ir.Function, "entry"),
    values: @FieldType(ir.Function, "values"),

    fn take(self: *HeldBody, module: *ir.Module, name: []const u8) void {
        const func = module.findFunction(name).?;
        self.* = .{ .func = func, .blocks = func.blocks, .entry = func.entry, .values = func.values };
        func.values = func.params;
        func.blocks = .empty;
        func.entry = null;
        func.lazy = true;
        module.body_provider = .{ .context = self, .materialize = materialize };
    }

    fn materialize(context: *anyopaque, func: *ir.Function) anyerror!void {
        const self: *HeldBody = @ptrCast(@alignCast(context));
        std.debug.assert(func == self.func);
        func.blocks = self.blocks;
        func.entry = self.entry;
        func.values = self.values;
    }
};

test "an incremental session sees a change inside a lazy body" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();

    const before = try text.parseModule(alloc, &ctx,
        \\func @value(%x: i64) -> i64 {
        \\entry:
        \\  %a = add.i64 %x, %x
        \\  ret %a
        \\}
        \\
    );
    const after = try text.parseModule(alloc, &ctx,
        \\func @value(%x: i64) -> i64 {
        \\entry:
        \\  %a = sub.i64 %x, %x
        \\  ret %a
        \\}
        \\
    );
    var old_body: HeldBody = undefined;
    old_body.take(before, "value");
    var new_body: HeldBody = undefined;
    new_body.take(after, "value");

    var old_session = session_mod.Session.init(alloc, .{ .max_workers = 1 });
    defer old_session.deinit();
    try old_session.addModule(before);
    var old_manifest = try old_session.manifest(.{});
    defer old_manifest.deinit();

    var new_session = session_mod.Session.init(alloc, .{ .max_workers = 1 });
    defer new_session.deinit();
    try new_session.addModule(after);
    var changes = try new_session.invalidate(&old_manifest, .{});
    defer changes.deinit();

    try std.testing.expect(changes.moduleInvalid(0));
}

test "an incremental session reuses an unchanged lazy body" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();

    const before = try text.parseModule(alloc, &ctx,
        \\func @value(%x: i64) -> i64 {
        \\entry:
        \\  %a = add.i64 %x, %x
        \\  ret %a
        \\}
        \\
    );
    const after = try text.parseModule(alloc, &ctx,
        \\func @value(%x: i64) -> i64 {
        \\entry:
        \\  %a = add.i64 %x, %x
        \\  ret %a
        \\}
        \\
    );
    var old_body: HeldBody = undefined;
    old_body.take(before, "value");
    var new_body: HeldBody = undefined;
    new_body.take(after, "value");

    var old_session = session_mod.Session.init(alloc, .{ .max_workers = 1 });
    defer old_session.deinit();
    try old_session.addModule(before);
    var old_manifest = try old_session.manifest(.{});
    defer old_manifest.deinit();

    var new_session = session_mod.Session.init(alloc, .{ .max_workers = 1 });
    defer new_session.deinit();
    try new_session.addModule(after);
    var changes = try new_session.invalidate(&old_manifest, .{});
    defer changes.deinit();

    try std.testing.expect(!changes.moduleInvalid(0));
}
