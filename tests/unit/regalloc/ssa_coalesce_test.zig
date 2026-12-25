const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const types = @import("../../../src/ir/types.zig");
const mir = @import("../../../src/mir/mod.zig");
const regalloc = @import("../../../src/regalloc/mod.zig");
const frame = @import("../../../src/mir/frame/layout.zig");
const edges = @import("../../../src/mir/edges.zig");
const builder_mod = @import("../../../src/ir/builder.zig");
const mir_lower = @import("../../../src/mir/lower/mod.zig");
const mir_opt = @import("../../../src/mir/opt/mod.zig");
const x86_mir_config = @import("../../../src/backend/x86_64/mir/config.zig");
const FunctionBuilder = builder_mod.FunctionBuilder;
const Type = types.Type;
const ssa_alloc_test = @import("ssa_alloc_test.zig");
const i64Type = ssa_alloc_test.i64Type;
const locationEql = ssa_alloc_test.locationEql;
const ops = ssa_alloc_test.ops;
const test_config = ssa_alloc_test.test_config;
const validateSsaAlloc = ssa_alloc_test.validateSsaAlloc;

test "ssa allocator coalesces move copies and edge parameters by recoloring" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const vregs = try arena.alloc(mir.VRegInfo, 2);
    vregs[0] = .{ .ty = i64Type(), .param = .function };
    vregs[1] = .{ .ty = i64Type(), .param = .block, .def_block = 1 };
    const operand = try ops(arena, &.{1});
    const target_args = try ops(arena, &.{0});
    const entry_edge = mir.Edge{ .target = 1, .args = target_args };
    const entry_insts = try arena.alloc(mir.Inst, 1);
    entry_insts[0] = .{ .op = .br, .ty = .{}, .extra = .{ .edge = entry_edge } };
    const target_insts = try arena.alloc(mir.Inst, 1);
    target_insts[0] = .{ .op = .ret, .ty = .{}, .operands = operand };
    const blocks = try arena.alloc(mir.Block, 2);
    blocks[0] = .{ .params = &.{}, .insts = entry_insts };
    blocks[1] = .{ .params = try ops(arena, &.{1}), .insts = target_insts };
    const params = try arena.alloc(mir.VReg, 1);
    params[0] = 0;
    var func = mir.Function{
        .name = "edge_coalesce",
        .ret_ty = i64Type(),
        .params = params,
        .entry = 0,
        .blocks = blocks,
        .vregs = vregs,
    };

    const alloc = try regalloc.allocateWithOptions(
        arena,
        &func,
        &test_config,
        .{ .opt_level = 1 },
    );
    try std.testing.expect(alloc.locations[0] == .gpr);
    try std.testing.expect(locationEql(alloc.locations[0], alloc.locations[1]));
    const value_disp = try arena.alloc(i32, 2);
    @memset(value_disp, frame.no_disp);
    try std.testing.expect(!try edges.edgeHasCopies(&func, &alloc, value_disp, entry_edge));
    try validateSsaAlloc(arena, &func, &alloc, &test_config);
}

test "ssa allocator keeps swap loop parameters distinct and edge planner valid" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("ssa_alloc_swap_mod");
    const i64_ty = try ctx.typeInt(64);
    const param_types = [_]*const Type{i64_ty};
    const func_ir = try mod.createFunction("swap_loop", .c, &param_types, i64_ty);
    {
        var fb = try FunctionBuilder.init(func_ir);
        const iters = try fb.paramVar(0, "iters");
        const loop = try fb.newBlock("loop");
        const exit = try fb.newBlock("exit");
        const pa = try loop.addParam(i64_ty, "a");
        const pb = try loop.addParam(i64_ty, "b");
        const pn = try loop.addParam(i64_ty, "n");
        const result = try exit.addParam(i64_ty, "result");
        const one = try fb.constInt(i64_ty, 1);
        const two = try fb.constInt(i64_ty, 2);
        const init_n = try fb.use(iters);
        _ = try fb.brArgs(loop, &.{ one, two, init_n });
        fb.at(loop);
        const one_body = try fb.constInt(i64_ty, 1);
        const cond = try fb.icmp(.sgt, pn, one_body);
        const next_n = try fb.binary(.sub, pn, one_body, .{});
        _ = try fb.brifArgs(cond, loop, &.{ pb, pa, next_n }, exit, &.{pa});
        fb.at(exit);
        _ = try fb.ret(result);
        try fb.seal(loop);
        try fb.seal(exit);
    }

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const mir_func = try mir_lower.lower(arena, func_ir, &x86_mir_config.lower_config);
    try mir_opt.optimize(arena, mir_func, &x86_mir_config.opt_config);
    const alloc = try regalloc.allocateWithOptions(
        arena,
        mir_func,
        &test_config,
        .{ .opt_level = 1 },
    );
    var found_loop = false;
    for (mir_func.blocks) |block| {
        if (block.params.len != 3) continue;
        found_loop = true;
        try std.testing.expect(!locationEql(
            alloc.locations[block.params[0]],
            alloc.locations[block.params[1]],
        ));
    }
    try std.testing.expect(found_loop);
    try validateSsaAlloc(arena, mir_func, &alloc, &test_config);
}
