const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const session_mod = @import("../../../src/session/mod.zig");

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
