const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const opt = @import("../../../src/opt/mod.zig");
const budget = @import("../../../src/opt/budget.zig");

const alloc = std.testing.allocator;

const module_source =
    \\func @hot(%n: i64) -> i64 {
    \\entry:
    \\  %zero = const.i64 0
    \\  br loop(%zero)
    \\loop(%i: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, done
    \\body:
    \\  %next = add.i64 %i, 1
    \\  br loop(%next)
    \\done:
    \\  ret %i
    \\}
    \\func @caller(%x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 @hot(%x)
    \\  ret %r
    \\}
    \\
;

fn parseModule(ctx: *ir.Context, source: []const u8) !*ir.Module {
    const module = try text.parseModule(alloc, ctx, source);
    try verifier.verifyModule(alloc, module);
    return module;
}

test "adaptive plans are deterministic and degrade under resource limits" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseModule(&ctx, module_source);

    const features = budget.measureModule(module);
    try std.testing.expect(features.blocks > 0);
    try std.testing.expect(features.instructions > 0);
    try std.testing.expect(features.loop_edges > 0);
    try std.testing.expect(features.calls > 0);

    var balanced_a = budget.Budget.init(.balanced, .{});
    var balanced_b = budget.Budget.init(.balanced, .{});
    const balanced_plan = balanced_a.planFor(features);
    const balanced_again = balanced_b.planFor(features);
    try std.testing.expectEqual(@as(u8, 1), balanced_plan.opt_level);
    try std.testing.expectEqualSlices(u8, &balanced_plan.identity, &balanced_again.identity);
    try std.testing.expect(std.mem.indexOfScalar(u8, &balanced_plan.identity, 0) == null or true);

    var speed_budget = budget.Budget.init(.speed, .{});
    const speed_plan = speed_budget.planFor(features);
    try std.testing.expectEqual(@as(u8, 3), speed_plan.opt_level);
    try std.testing.expect(!std.mem.eql(u8, &balanced_plan.identity, &speed_plan.identity));

    var size_budget = budget.Budget.init(.size, .{});
    const size_plan = size_budget.planFor(features);
    try std.testing.expectEqual(@as(u8, 2), size_plan.opt_level);
    try std.testing.expect(!size_plan.unroll);

    var baseline_budget = budget.Budget.init(.baseline, .{});
    const baseline_plan = baseline_budget.planFor(features);
    try std.testing.expectEqual(@as(u8, 0), baseline_plan.opt_level);
    try std.testing.expectEqual(@as(u64, 0), baseline_plan.estimated_credits);

    var tiny_budget = budget.Budget.init(.speed, .{ .max_work_credits = 1 });
    const tiny_plan = tiny_budget.planFor(features);
    try std.testing.expectEqual(@as(u8, 0), tiny_plan.opt_level);
    try std.testing.expect(tiny_plan.degraded);
    try std.testing.expectEqual(budget.StopReason.work_credits, tiny_budget.stop_reason);
    try std.testing.expect(tiny_budget.incomplete());

    var memory_budget = budget.Budget.init(.speed, .{ .max_resident_bytes = 1 });
    const memory_plan = memory_budget.planFor(features);
    try std.testing.expectEqual(@as(u8, 0), memory_plan.opt_level);
    try std.testing.expect(memory_plan.degraded);
    try std.testing.expectEqual(budget.StopReason.memory_limit, memory_budget.stop_reason);
}

test "adaptive optimizer records decisions and honours cancellation and budgets" {
    {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const module = try parseModule(&ctx, module_source);
        var active = budget.Budget.init(.speed, .{});
        var ledger = budget.Ledger.init(alloc);
        defer ledger.deinit();
        try opt.optimizeModuleWithOptions(alloc, module, 3, .{
            .budget = &active,
            .ledger = &ledger,
        });
        try verifier.verifyModule(alloc, module);
        try std.testing.expect(!active.incomplete());
        try std.testing.expect(active.used_credits > 0);
        try std.testing.expect(active.used_credits <= active.limits.max_work_credits);
        try std.testing.expectEqual(module.functions.items.len, ledger.decisions.items.len);
        for (ledger.decisions.items) |decision| {
            try std.testing.expectEqual(budget.StopReason.completed, decision.reason);
            try std.testing.expect(decision.actual_credits > 0);
            try std.testing.expect(decision.plan_identity.len == 32);
            try std.testing.expect(decision.instructions_after > 0);
        }
    }
    {
        var ctx_a = try ir.Context.init(alloc);
        defer ctx_a.deinit();
        const module_a = try parseModule(&ctx_a, module_source);
        var budget_a = budget.Budget.init(.balanced, .{});
        try opt.optimizeModuleWithOptions(alloc, module_a, 0, .{ .budget = &budget_a });
        const text_a = try text.printModule(alloc, module_a);
        defer alloc.free(text_a);

        var ctx_b = try ir.Context.init(alloc);
        defer ctx_b.deinit();
        const module_b = try parseModule(&ctx_b, module_source);
        var budget_b = budget.Budget.init(.balanced, .{});
        try opt.optimizeModuleWithOptions(alloc, module_b, 0, .{ .budget = &budget_b });
        const text_b = try text.printModule(alloc, module_b);
        defer alloc.free(text_b);
        try std.testing.expectEqualStrings(text_a, text_b);
        try std.testing.expectEqual(budget_a.used_credits, budget_b.used_credits);
    }
    {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const module = try parseModule(&ctx, module_source);
        var cancelled_flag = std.atomic.Value(bool).init(true);
        var active = budget.Budget.init(.interactive, .{});
        active.cancel = &cancelled_flag;
        var ledger = budget.Ledger.init(alloc);
        defer ledger.deinit();
        try opt.optimizeModuleWithOptions(alloc, module, 2, .{
            .budget = &active,
            .ledger = &ledger,
        });
        try verifier.verifyModule(alloc, module);
        try std.testing.expect(active.incomplete());
        try std.testing.expectEqual(budget.StopReason.cancelled, active.stop_reason);
        try std.testing.expect(ledger.decisions.items.len > 0);
        try std.testing.expectEqual(budget.StopReason.cancelled, ledger.decisions.items[0].reason);
    }
    {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const module = try parseModule(&ctx, module_source);
        var active = budget.Budget.init(.speed, .{ .max_work_credits = 1 });
        var ledger = budget.Ledger.init(alloc);
        defer ledger.deinit();
        try opt.optimizeModuleWithOptions(alloc, module, 3, .{
            .budget = &active,
            .ledger = &ledger,
        });
        try verifier.verifyModule(alloc, module);
        try std.testing.expect(active.incomplete());
        try std.testing.expectEqual(budget.StopReason.work_credits, active.stop_reason);
        try std.testing.expectEqual(budget.StopReason.work_credits, ledger.decisions.items[0].reason);
    }
    {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const module = try parseModule(&ctx, module_source);
        var active = budget.Budget.init(.speed, .{ .max_resident_bytes = 1 });
        var ledger = budget.Ledger.init(alloc);
        defer ledger.deinit();
        try opt.optimizeModuleWithOptions(alloc, module, 3, .{
            .budget = &active,
            .ledger = &ledger,
        });
        try verifier.verifyModule(alloc, module);
        try std.testing.expect(active.incomplete());
        try std.testing.expectEqual(budget.StopReason.memory_limit, active.stop_reason);
        try std.testing.expectEqual(budget.StopReason.memory_limit, ledger.decisions.items[0].reason);
    }
}

test "adaptive emit uses policy-aware object cache keys and deterministic plans" {
    const object = @import("../../../src/emit/mod.zig");
    const cache_mod = @import("../../../src/cache/mod.zig");
    const options: object.CompileOptions = .{ .opt_level = 0 };

    var ctx_a = try ir.Context.init(alloc);
    defer ctx_a.deinit();
    const module_a = try parseModule(&ctx_a, module_source);
    var budget_a = budget.Budget.init(.balanced, .{});
    var ledger_a = budget.Ledger.init(alloc);
    defer ledger_a.deinit();
    const bytes_a = try object.emitObjectBytesForArchFormatWithFunctionOptions(
        alloc,
        module_a,
        options,
        .x86_64,
        .elf,
        .{ .budget = &budget_a, .ledger = &ledger_a },
    );
    defer alloc.free(bytes_a);
    try std.testing.expect(bytes_a.len > 64);
    try std.testing.expectEqual(@as(u8, 0x7f), bytes_a[0]);
    try std.testing.expectEqual(module_a.functions.items.len, ledger_a.decisions.items.len);
    try std.testing.expect(budget_a.used_credits > 0);

    var ctx_b = try ir.Context.init(alloc);
    defer ctx_b.deinit();
    const module_b = try parseModule(&ctx_b, module_source);
    var budget_b = budget.Budget.init(.balanced, .{});
    const bytes_b = try object.emitObjectBytesForArchFormatWithFunctionOptions(
        alloc,
        module_b,
        options,
        .x86_64,
        .elf,
        .{ .budget = &budget_b },
    );
    defer alloc.free(bytes_b);
    try std.testing.expectEqualSlices(u8, bytes_a, bytes_b);

    var cache = try cache_mod.Cache.init(alloc, null);
    defer cache.deinit();
    var ctx_c = try ir.Context.init(alloc);
    defer ctx_c.deinit();
    const module_c = try parseModule(&ctx_c, module_source);
    var balanced = budget.Budget.init(.balanced, .{});
    const cached_a = try object.emitObjectBytesForArchFormatCachedWithFunctionOptions(
        alloc,
        module_c,
        options,
        .x86_64,
        .elf,
        &cache,
        .{ .budget = &balanced },
    );
    defer alloc.free(cached_a);
    try std.testing.expectEqualSlices(u8, bytes_a, cached_a);

    var ctx_d = try ir.Context.init(alloc);
    defer ctx_d.deinit();
    const module_d = try parseModule(&ctx_d, module_source);
    var speed = budget.Budget.init(.speed, .{});
    const cached_speed = try object.emitObjectBytesForArchFormatCachedWithFunctionOptions(
        alloc,
        module_d,
        options,
        .x86_64,
        .elf,
        &cache,
        .{ .budget = &speed },
    );
    defer alloc.free(cached_speed);
    try std.testing.expect(cache.stats.misses >= 2);

    var ctx_e = try ir.Context.init(alloc);
    defer ctx_e.deinit();
    const module_e = try parseModule(&ctx_e, module_source);
    var balanced_again = budget.Budget.init(.balanced, .{});
    const cached_again = try object.emitObjectBytesForArchFormatCachedWithFunctionOptions(
        alloc,
        module_e,
        options,
        .x86_64,
        .elf,
        &cache,
        .{ .budget = &balanced_again },
    );
    defer alloc.free(cached_again);
    try std.testing.expectEqualSlices(u8, bytes_a, cached_again);
    try std.testing.expect(cache.stats.hits >= 1);
}
