const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const types = @import("../../../src/ir/types.zig");
const builder_mod = @import("../../../src/ir/builder.zig");
const mir = @import("../../../src/mir/mod.zig");
const lower = @import("../../../src/mir/lower/mod.zig");
const opt = @import("../../../src/mir/opt/mod.zig");
const regalloc = @import("../../../src/regalloc/mod.zig");
const frame = @import("../../../src/mir/frame/layout.zig");
const edges = @import("../../../src/mir/edges.zig");
const target = @import("../../../src/mir/target.zig");

const FunctionBuilder = builder_mod.FunctionBuilder;
const Type = types.Type;

const synthetic_gpr_pool = [_]u8{ 30, 31, 32, 33, 34, 35 };
const synthetic_leaf_gpr_pool = [_]u8{ 30, 31, 36, 37, 32, 33, 34, 35 };
const synthetic_fpr_pool = [_]u8{ 40, 41, 42, 43 };
const synthetic_callee_gprs = [_]u8{ 32, 33, 34, 35 };
const synthetic_callee_fprs = [_]u8{ 42, 43 };

const synthetic_target = target.Config{
    .gpr_pool = &synthetic_gpr_pool,
    .leaf_gpr_pool = &synthetic_leaf_gpr_pool,
    .fpr_pool = &synthetic_fpr_pool,
    .callee_gprs = &synthetic_callee_gprs,
    .callee_fprs = &synthetic_callee_fprs,
    .gpr_caller_count = 2,
    .leaf_gpr_caller_count = 4,
    .fpr_caller_count = 2,
    .stack_alignment = 16,
    .frame_alignment = 8,
    .word_size = 8,
    .entry_stack_offset = 8,
};

test "shared lower uses configured call argument limits" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("shared_lower_limits_mod");
    const i64_ty = try ctx.typeInt(64);

    const params = [_]*const Type{ i64_ty, i64_ty, i64_ty, i64_ty, i64_ty, i64_ty, i64_ty, i64_ty };
    const fn_ty = try mod.createFunction("eight_args", .c, &params, i64_ty);
    {
        var fb = try FunctionBuilder.init(fn_ty);
        const first = try fb.use(try fb.paramVar(0, "a0"));
        for (1..8) |i| {
            _ = try fb.use(try fb.paramVar(@intCast(i), "a"));
        }
        _ = try fb.ret(first);
    }

    const narrow = lower.LowerConfig{ .max_int_args = 6, .max_float_args = 8 };
    const wide = lower.LowerConfig{ .max_int_args = 8, .max_float_args = 8 };
    try std.testing.expect(!lower.supports(fn_ty, &narrow));
    try std.testing.expect(lower.supports(fn_ty, &wide));

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const lowered = try lower.lower(arena_state.allocator(), fn_ty, &wide);
    try std.testing.expectEqual(@as(usize, 8), lowered.params.len);
}

test "shared regalloc and frame use configured register pools" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("shared_pools_mod");
    const i64_ty = try ctx.typeInt(64);
    const f64_ty = try ctx.typeFloat(64);
    const params = [_]*const Type{ i64_ty, i64_ty, f64_ty };
    const fn_ty = try mod.createFunction("synthetic_pools", .c, &params, i64_ty);
    {
        var fb = try FunctionBuilder.init(fn_ty);
        const a = try fb.use(try fb.paramVar(0, "a"));
        const b = try fb.use(try fb.paramVar(1, "b"));
        const c = try fb.use(try fb.paramVar(2, "c"));
        const called = try fb.call(.{ .symbol = "callee" }, &.{}, i64_ty, .c);
        const sum_ab = try fb.binary(.add, called, a, .{});
        const sum_b = try fb.binary(.add, sum_ab, b, .{});
        const cast = try fb.convert(.fptosi, c, i64_ty);
        _ = try fb.ret(try fb.binary(.add, sum_b, cast, .{}));
    }

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lower_config = lower.LowerConfig{ .max_int_args = 8, .max_float_args = 8 };
    const opt_config = opt.Config{ .immediate_bits = 32 };
    const mir_func = try lower.lower(arena, fn_ty, &lower_config);
    try opt.optimize(arena, mir_func, &opt_config);
    const alloc = try regalloc.allocate(arena, mir_func, &synthetic_target);

    const int_a = alloc.locations[mir_func.params[0]];
    const int_b = alloc.locations[mir_func.params[1]];
    const floating = alloc.locations[mir_func.params[2]];
    try std.testing.expect(int_a == .gpr);
    try std.testing.expect(int_b == .gpr);
    try std.testing.expect(floating == .fpr);
    try std.testing.expect(int_a.gpr >= 32);
    try std.testing.expect(int_b.gpr >= 32);
    try std.testing.expect(floating.fpr >= 42);

    var callee_gpr_count: usize = 0;
    for (alloc.callee_used) |used| {
        if (used) callee_gpr_count += 1;
    }
    var callee_fpr_count: usize = 0;
    for (alloc.callee_fpr_used) |used| {
        if (used) callee_fpr_count += 1;
    }
    try std.testing.expect(callee_gpr_count > 0);
    try std.testing.expect(callee_fpr_count > 0);

    const frame_info = try frame.layoutFrame(arena, mir_func, &alloc, 0, &synthetic_target);
    const callee_count = callee_gpr_count + callee_fpr_count;
    const stack_used = synthetic_target.entry_stack_offset + @as(u64, @intCast(callee_count)) * synthetic_target.word_size + frame_info.frame_size;
    try std.testing.expectEqual(@as(u64, 0), stack_used % synthetic_target.stack_alignment);
}

test "shared edge planner resolves parallel copy cycles with temporary slots" {
    const i64_ty = mir.MirType{ .kind = .int, .bits = 64 };
    var vregs = [_]mir.VRegInfo{
        .{ .ty = i64_ty },
        .{ .ty = i64_ty },
    };
    var locations = [_]regalloc.Location{
        .{ .gpr = 30 },
        .{ .gpr = 31 },
    };
    var representative = [_]mir.VReg{ 0, 1 };
    const alloc = regalloc.Alloc{
        .locations = &locations,
        .entries = &.{},
        .callee_used = &.{},
        .callee_fpr_used = &.{},
        .representative = &representative,
    };
    const edge_args = [_]mir.VReg{ 1, 0 };
    var target_params = [_]mir.VReg{ 0, 1 };
    const edge = mir.Edge{ .target = 1, .args = &edge_args };
    var entry_insts = [_]mir.Inst{
        .{ .op = .br, .extra = .{ .edge = edge } },
    };
    var blocks = [_]mir.Block{
        .{ .params = &.{}, .insts = &entry_insts },
        .{ .params = &target_params, .insts = &.{} },
    };
    const func = mir.Function{
        .name = "edge_cycle",
        .ret_ty = .{},
        .params = &.{},
        .entry = 0,
        .blocks = &blocks,
        .vregs = &vregs,
    };
    const value_disp = [_]i32{ frame.no_disp, frame.no_disp };
    const temp_disp = [_]i32{64};

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expect(try edges.edgeHasCopies(&func, &alloc, &value_disp, edge));
    try std.testing.expect(try edges.edgeNeedsTemp(arena, &func, &alloc, &value_disp, edge));
    try std.testing.expect(try edges.anyEdgeNeedsTemp(arena, &func, &alloc, &value_disp));
    const moves = try edges.plan(arena, &func, &alloc, &value_disp, &temp_disp, edge);
    try std.testing.expectEqual(@as(usize, 3), moves.len);
    try std.testing.expectEqual(@as(u8, 30), moves[0].src.gpr);
    try std.testing.expectEqual(@as(i32, 64), moves[0].dst.disp);
    try std.testing.expectEqual(@as(u8, 31), moves[1].src.gpr);
    try std.testing.expectEqual(@as(u8, 30), moves[1].dst.gpr);
    try std.testing.expectEqual(@as(i32, 64), moves[2].src.disp);
    try std.testing.expectEqual(@as(u8, 31), moves[2].dst.gpr);
}
