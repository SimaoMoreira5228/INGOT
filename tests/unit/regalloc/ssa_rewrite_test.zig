const std = @import("std");
const mir = @import("../../../src/mir/mod.zig");
const target = @import("../../../src/mir/target.zig");
const regalloc = @import("../../../src/regalloc/mod.zig");
const ssa_flow = @import("../../../src/regalloc/ssa/flow.zig");
const ssa_spill = @import("../../../src/regalloc/ssa/spill.zig");
const ssa_ranges = @import("../../../src/regalloc/ssa/ranges.zig");
const ssa_points = @import("../../../src/regalloc/ssa/points.zig");

const small_gpr_pool = [_]u8{ 30, 31, 32, 33 };
const small_fpr_pool = [_]u8{ 8, 9 };
const small_callee_gprs = [_]u8{ 32, 33 };
const small_callee_fprs = [_]u8{9};

const small_config = target.Config{
    .gpr_pool = &small_gpr_pool,
    .leaf_gpr_pool = &small_gpr_pool,
    .fpr_pool = &small_fpr_pool,
    .callee_gprs = &small_callee_gprs,
    .callee_fprs = &small_callee_fprs,
    .int_arg_count = 6,
    .float_arg_count = 8,
    .gpr_caller_count = 2,
    .leaf_gpr_caller_count = 2,
    .fpr_caller_count = 1,
};

fn i64Type() mir.MirType {
    return .{ .kind = .int, .bits = 64 };
}

fn ops(arena: std.mem.Allocator, values: []const mir.VReg) ![]mir.VReg {
    return try arena.dupe(mir.VReg, values);
}

fn sameRegister(a: regalloc.Location, b: regalloc.Location) bool {
    return switch (a) {
        .gpr => |ar| switch (b) {
            .gpr => |br| ar == br,
            else => false,
        },
        .fpr => |ax| switch (b) {
            .fpr => |bx| ax == bx,
            else => false,
        },
        .slot, .unused => false,
    };
}

fn inPool(reg: u8, pool: []const u8) bool {
    for (pool) |candidate| {
        if (candidate == reg) return true;
    }
    return false;
}

fn validateSsaAlloc(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    config: *const target.Config,
) !void {
    const analysis = (try ssa_flow.analyze(arena, func)) orelse return error.InvalidSsa;
    const points = try ssa_points.Points.init(arena, func, analysis.rpo);
    const ranges = try ssa_ranges.build(arena, func, &analysis, config, &points);
    try std.testing.expectEqual(func.vregs.len, alloc.locations.len);
    const pools = try ssa_spill.classPools(arena, func, config);
    for (alloc.locations, 0..) |location, index| {
        switch (location) {
            .gpr => |reg| try std.testing.expect(inPool(reg, pools.gpr)),
            .fpr => |reg| try std.testing.expect(inPool(reg, config.fpr_pool)),
            .slot, .unused => {},
        }
        if (!analysis.ignored[index] and
            analysis.defs[index].kind != .dead and
            !func.vregs[index].ty.isVoid())
        {
            try std.testing.expect(location != .unused);
        }
    }
    for (0..func.vregs.len) |a| {
        for (a + 1..func.vregs.len) |b| {
            if (!ranges.interfere(@intCast(a), @intCast(b))) continue;
            try std.testing.expect(!sameRegister(alloc.locations[a], alloc.locations[b]));
        }
    }
}

fn findSplitCopy(
    func: *const mir.Function,
    original: mir.VReg,
    original_vcount: usize,
) ?struct { block: u32, dst: mir.VReg } {
    for (func.blocks, 0..) |block, block_index| {
        for (block.insts) |inst| {
            if (inst.op != .mov) continue;
            const dst = inst.dst orelse continue;
            if (dst < original_vcount or inst.operands.len != 1) continue;
            if (inst.operands[0] != original) continue;
            return .{
                .block = @intCast(block_index),
                .dst = dst,
            };
        }
    }
    return null;
}

fn countConstImm(func: *const mir.Function, value: u64) usize {
    var count: usize = 0;
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op == .const_int and inst.imm == value) count += 1;
        }
    }
    return count;
}

test "ssa allocator splits spilled loop-invariant value into loop register" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const padding_count = 60;
    const initial_vcount = 23;
    const total_vregs = initial_vcount + padding_count;
    const vregs = try arena.alloc(mir.VRegInfo, total_vregs);
    for (vregs) |*info| info.* = .{ .ty = i64Type() };
    const param_names = [_]mir.VReg{ 0, 1, 2, 3, 4 };
    for (param_names) |vreg| vregs[vreg].param = .function;

    var entry_list: std.ArrayList(mir.Inst) = .empty;
    try entry_list.append(arena, .{
        .op = .add,
        .dst = 9,
        .ty = i64Type(),
        .operands = try ops(arena, &.{ 0, 1 }),
    });
    try entry_list.append(arena, .{
        .op = .add,
        .dst = 10,
        .ty = i64Type(),
        .operands = try ops(arena, &.{ 9, 1 }),
    });
    try entry_list.append(arena, .{
        .op = .add,
        .dst = 11,
        .ty = i64Type(),
        .operands = try ops(arena, &.{ 10, 0 }),
    });
    try entry_list.append(arena, .{
        .op = .add,
        .dst = 12,
        .ty = i64Type(),
        .operands = try ops(arena, &.{ 11, 2 }),
    });
    try entry_list.append(arena, .{
        .op = .add,
        .dst = 13,
        .ty = i64Type(),
        .operands = try ops(arena, &.{ 12, 3 }),
    });
    try entry_list.append(arena, .{
        .op = .add,
        .dst = 14,
        .ty = i64Type(),
        .operands = try ops(arena, &.{ 13, 2 }),
    });
    try entry_list.append(arena, .{
        .op = .add,
        .dst = 15,
        .ty = i64Type(),
        .operands = try ops(arena, &.{ 14, 3 }),
    });
    for (0..padding_count) |index| {
        const dst: mir.VReg = @intCast(initial_vcount + index);
        try entry_list.append(arena, .{
            .op = .const_int,
            .dst = dst,
            .ty = i64Type(),
            .imm = @intCast(index + 100),
        });
    }
    try entry_list.append(arena, .{
        .op = .const_int,
        .dst = 16,
        .ty = i64Type(),
        .imm = 0,
    });
    try entry_list.append(arena, .{
        .op = .const_int,
        .dst = 17,
        .ty = i64Type(),
        .imm = 1000,
    });
    const header_block: u32 = 1;
    const body_block: u32 = 2;
    const exit_block: u32 = 3;
    try entry_list.append(arena, .{
        .op = .br,
        .ty = .{},
        .extra = .{ .edge = .{
            .target = header_block,
            .args = try ops(arena, &.{ 16, 15 }),
        } },
    });
    const entry_insts = try entry_list.toOwnedSlice(arena);

    const header_insts = try arena.alloc(mir.Inst, 3);
    header_insts[0] = .{ .op = .const_int, .dst = 7, .ty = i64Type(), .imm = 5 };
    header_insts[1] = .{
        .op = .icmp,
        .dst = 18,
        .ty = .{ .kind = .int, .bits = 1 },
        .operands = try ops(arena, &.{ 5, 7 }),
        .extra = .{ .cmp = .slt },
    };
    header_insts[2] = .{
        .op = .brif,
        .ty = .{},
        .operands = try ops(arena, &.{18}),
        .extra = .{ .brif = .{
            .then_edge = .{ .target = body_block, .args = &.{} },
            .else_edge = .{ .target = exit_block, .args = try ops(arena, &.{6}) },
        } },
    };

    const body_insts = try arena.alloc(mir.Inst, 5);
    body_insts[0] = .{ .op = .const_int, .dst = 19, .ty = i64Type(), .imm = 1 };
    body_insts[1] = .{
        .op = .add,
        .dst = 20,
        .ty = i64Type(),
        .operands = try ops(arena, &.{ 4, 5 }),
    };
    body_insts[2] = .{
        .op = .add,
        .dst = 21,
        .ty = i64Type(),
        .operands = try ops(arena, &.{ 6, 20 }),
    };
    body_insts[3] = .{
        .op = .add,
        .dst = 22,
        .ty = i64Type(),
        .operands = try ops(arena, &.{ 5, 19 }),
    };
    body_insts[4] = .{
        .op = .br,
        .ty = .{},
        .extra = .{ .edge = .{
            .target = header_block,
            .args = try ops(arena, &.{ 22, 21 }),
        } },
    };

    const exit_insts = try arena.alloc(mir.Inst, 1);
    exit_insts[0] = .{ .op = .ret, .ty = .{}, .operands = try ops(arena, &.{8}) };

    const blocks = try arena.alloc(mir.Block, 4);
    blocks[0] = .{ .params = &.{}, .insts = entry_insts };
    blocks[1] = .{ .params = try ops(arena, &.{ 5, 6 }), .insts = header_insts };
    blocks[2] = .{ .params = &.{}, .insts = body_insts };
    blocks[3] = .{ .params = try ops(arena, &.{8}), .insts = exit_insts };

    const params = try arena.alloc(mir.VReg, 5);
    const param_ids = [_]mir.VReg{ 0, 1, 2, 3, 4 };
    @memcpy(params, &param_ids);
    var func = mir.Function{
        .name = "split_loop",
        .ret_ty = i64Type(),
        .params = params,
        .entry = 0,
        .blocks = blocks,
        .vregs = vregs,
    };

    const original_vcount = func.vregs.len;
    // NOTE: the loop needs five values at once, so a fifth register lets the invariant one stay.
    var config = small_config;
    config.gpr_pool = &.{ 30, 31, 32, 33, 34 };
    config.leaf_gpr_pool = config.gpr_pool;
    const alloc = try regalloc.allocateWithOptions(
        arena,
        &func,
        &config,
        .{ .opt_level = 1 },
    );
    try std.testing.expect(func.vregs.len > original_vcount);
    const split = findSplitCopy(&func, 4, original_vcount) orelse return error.MissingSplitCopy;
    try std.testing.expectEqual(@as(u32, 0), split.block);
    switch (alloc.locations[split.dst]) {
        .gpr => {},
        else => return error.SplitPieceNotInRegister,
    }
    switch (alloc.locations[4]) {
        .slot => {},
        else => return error.OriginalNotSpilled,
    }
    try validateSsaAlloc(arena, &func, &alloc, &config);
}

test "ssa allocator rematerializes spilled constants at O2 but not O1" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const makeFunc = struct {
        fn call(alloc: std.mem.Allocator) !mir.Function {
            const vregs = try alloc.alloc(mir.VRegInfo, 24);
            for (vregs) |*info| info.* = .{ .ty = i64Type() };
            for (0..4) |index| vregs[index].param = .function;

            const entry_insts = try alloc.alloc(mir.Inst, 11);
            entry_insts[0] = .{ .op = .const_int, .dst = 4, .ty = i64Type(), .imm = 42 };
            entry_insts[1] = .{
                .op = .add,
                .dst = 5,
                .ty = i64Type(),
                .operands = try ops(alloc, &.{ 0, 1 }),
            };
            entry_insts[2] = .{
                .op = .add,
                .dst = 6,
                .ty = i64Type(),
                .operands = try ops(alloc, &.{ 2, 3 }),
            };
            entry_insts[3] = .{
                .op = .add,
                .dst = 7,
                .ty = i64Type(),
                .operands = try ops(alloc, &.{ 5, 0 }),
            };
            entry_insts[4] = .{
                .op = .add,
                .dst = 8,
                .ty = i64Type(),
                .operands = try ops(alloc, &.{ 6, 1 }),
            };
            entry_insts[5] = .{
                .op = .add,
                .dst = 9,
                .ty = i64Type(),
                .operands = try ops(alloc, &.{ 7, 2 }),
            };
            entry_insts[6] = .{
                .op = .add,
                .dst = 10,
                .ty = i64Type(),
                .operands = try ops(alloc, &.{ 8, 3 }),
            };
            entry_insts[7] = .{
                .op = .add,
                .dst = 11,
                .ty = i64Type(),
                .operands = try ops(alloc, &.{ 9, 10 }),
            };
            entry_insts[8] = .{ .op = .const_int, .dst = 12, .ty = i64Type(), .imm = 0 };
            entry_insts[9] = .{ .op = .const_int, .dst = 13, .ty = i64Type(), .imm = 5 };
            entry_insts[10] = .{
                .op = .br,
                .ty = .{},
                .extra = .{ .edge = .{
                    .target = 1,
                    .args = try ops(alloc, &.{ 12, 11, 13 }),
                } },
            };

            const header_insts = try alloc.alloc(mir.Inst, 2);
            header_insts[0] = .{
                .op = .icmp,
                .dst = 14,
                .ty = .{ .kind = .int, .bits = 1 },
                .operands = try ops(alloc, &.{ 15, 17 }),
                .extra = .{ .cmp = .slt },
            };
            header_insts[1] = .{
                .op = .brif,
                .ty = .{},
                .operands = try ops(alloc, &.{14}),
                .extra = .{ .brif = .{
                    .then_edge = .{ .target = 2, .args = &.{} },
                    .else_edge = .{ .target = 3, .args = try ops(alloc, &.{16}) },
                } },
            };

            const body_insts = try alloc.alloc(mir.Inst, 4);
            body_insts[0] = .{ .op = .const_int, .dst = 18, .ty = i64Type(), .imm = 1 };
            body_insts[1] = .{
                .op = .add,
                .dst = 19,
                .ty = i64Type(),
                .operands = try ops(alloc, &.{ 16, 15 }),
            };
            body_insts[2] = .{
                .op = .add,
                .dst = 20,
                .ty = i64Type(),
                .operands = try ops(alloc, &.{ 15, 18 }),
            };
            body_insts[3] = .{
                .op = .br,
                .ty = .{},
                .extra = .{ .edge = .{
                    .target = 1,
                    .args = try ops(alloc, &.{ 20, 19, 17 }),
                } },
            };

            const exit_insts = try alloc.alloc(mir.Inst, 3);
            exit_insts[0] = .{
                .op = .add,
                .dst = 22,
                .ty = i64Type(),
                .operands = try ops(alloc, &.{ 4, 21 }),
            };
            exit_insts[1] = .{
                .op = .add,
                .dst = 23,
                .ty = i64Type(),
                .operands = try ops(alloc, &.{ 22, 4 }),
            };
            exit_insts[2] = .{ .op = .ret, .ty = .{}, .operands = try ops(alloc, &.{23}) };

            const blocks = try alloc.alloc(mir.Block, 4);
            blocks[0] = .{ .params = &.{}, .insts = entry_insts };
            blocks[1] = .{
                .params = try ops(alloc, &.{ 15, 16, 17 }),
                .insts = header_insts,
            };
            blocks[2] = .{ .params = &.{}, .insts = body_insts };
            blocks[3] = .{ .params = try ops(alloc, &.{21}), .insts = exit_insts };

            const params = try alloc.alloc(mir.VReg, 4);
            const param_ids = [_]mir.VReg{ 0, 1, 2, 3 };
            @memcpy(params, &param_ids);
            return .{
                .name = "remat_loop",
                .ret_ty = i64Type(),
                .params = params,
                .entry = 0,
                .blocks = blocks,
                .vregs = vregs,
            };
        }
    }.call;

    var o1_func = try makeFunc(arena);
    const o1_alloc = try regalloc.allocateWithOptions(
        arena,
        &o1_func,
        &small_config,
        .{ .opt_level = 1 },
    );
    try std.testing.expectEqual(@as(usize, 1), countConstImm(&o1_func, 42));
    try std.testing.expectEqual(regalloc.Location.slot, o1_alloc.locations[4]);
    try validateSsaAlloc(arena, &o1_func, &o1_alloc, &small_config);

    var o2_func = try makeFunc(arena);
    const o2_alloc = try regalloc.allocateWithOptions(
        arena,
        &o2_func,
        &small_config,
        .{ .opt_level = 2 },
    );
    try std.testing.expectEqual(@as(usize, 1), countConstImm(&o2_func, 42));
    try std.testing.expectEqual(regalloc.Location.unused, o2_alloc.locations[4]);
    for (o2_func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .const_int or inst.imm != 42) continue;
            const dst = inst.dst orelse return error.MissingSlot;
            try std.testing.expect(o2_alloc.locations[dst] != .slot);
        }
    }
    try validateSsaAlloc(arena, &o2_func, &o2_alloc, &small_config);
}
