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
