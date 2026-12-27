const std = @import("std");
const mir = @import("../../../src/mir/mod.zig");
const target = @import("../../../src/mir/target.zig");
const regalloc = @import("../../../src/regalloc/mod.zig");
const frame = @import("../../../src/mir/frame/layout.zig");
const ssa_flow = @import("../../../src/regalloc/ssa/flow.zig");
const ssa_spill = @import("../../../src/regalloc/ssa/spill.zig");

const gpr_pool = [_]u8{ 30, 31, 32, 33, 34, 35 };
const leaf_gpr_pool = [_]u8{ 40, 41, 42, 43, 44, 45 };
const fpr_pool = [_]u8{ 8, 9, 10, 11 };
const callee_gprs = [_]u8{ 32, 33, 34, 35 };
const callee_fprs = [_]u8{ 10, 11 };
const no_callee_fprs = [_]u8{};

pub const test_config = target.Config{
    .gpr_pool = &gpr_pool,
    .leaf_gpr_pool = &leaf_gpr_pool,
    .fpr_pool = &fpr_pool,
    .callee_gprs = &callee_gprs,
    .callee_fprs = &callee_fprs,
    .int_arg_count = 6,
    .float_arg_count = 8,
    .gpr_caller_count = 2,
    .leaf_gpr_caller_count = 2,
    .fpr_caller_count = 2,
};

const no_callee_fpr_config = target.Config{
    .gpr_pool = &gpr_pool,
    .leaf_gpr_pool = &leaf_gpr_pool,
    .fpr_pool = &fpr_pool,
    .callee_gprs = &callee_gprs,
    .callee_fprs = &no_callee_fprs,
    .int_arg_count = 6,
    .float_arg_count = 8,
    .gpr_caller_count = 2,
    .leaf_gpr_caller_count = 2,
    .fpr_caller_count = 4,
};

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

const vector_pool = [_]u8{ 8, 9 };
const vector_config = target.Config{
    .gpr_pool = &gpr_pool,
    .leaf_gpr_pool = &leaf_gpr_pool,
    .fpr_pool = &vector_pool,
    .callee_gprs = &callee_gprs,
    .callee_fprs = &no_callee_fprs,
    .int_arg_count = 6,
    .float_arg_count = 8,
    .gpr_caller_count = 2,
    .leaf_gpr_caller_count = 2,
    .fpr_caller_count = 1,
};

pub fn i64Type() mir.MirType {
    return .{ .kind = .int, .bits = 64 };
}

fn f64Type() mir.MirType {
    return .{ .kind = .float, .bits = 64 };
}

fn v4i32Type() mir.MirType {
    return .{ .kind = .vector, .bits = 32, .lanes = 4, .elem_kind = .int };
}

pub fn ops(arena: std.mem.Allocator, values: []const mir.VReg) ![]mir.VReg {
    return try arena.dupe(mir.VReg, values);
}

pub fn locationEql(a: regalloc.Location, b: regalloc.Location) bool {
    return switch (a) {
        .gpr => |ar| switch (b) {
            .gpr => |br| ar == br,
            else => false,
        },
        .fpr => |ax| switch (b) {
            .fpr => |bx| ax == bx,
            else => false,
        },
        .slot => switch (b) {
            .slot => true,
            else => false,
        },
        .unused => switch (b) {
            .unused => true,
            else => false,
        },
    };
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

fn isCallee(config: *const target.Config, is_fpr: bool, reg: u8) bool {
    return inPool(reg, if (is_fpr) config.callee_fprs else config.callee_gprs);
}

pub fn validateSsaAlloc(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    config: *const target.Config,
) !void {
    const analysis = (try ssa_flow.analyze(arena, func)) orelse return error.InvalidSsa;
    try std.testing.expectEqual(func.vregs.len, alloc.locations.len);
    try std.testing.expectEqual(func.vregs.len, alloc.representative.len);
    // NOTE: only spilled values share, and only ones that are never live together.
    for (alloc.representative, 0..) |rep, index| {
        if (rep == index) continue;
        try std.testing.expect(alloc.locations[index] == .slot);
        try std.testing.expectEqual(rep, alloc.representative[rep]);
    }
    for (alloc.representative, 0..) |rep, a| {
        for (alloc.representative[a + 1 ..], a + 1..) |other, b| {
            if (rep == other) try std.testing.expect(!analysis.interference.has(a, b));
        }
    }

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
        if (analysis.call_crossing[index]) {
            switch (location) {
                .gpr => |reg| try std.testing.expect(isCallee(config, false, reg)),
                .fpr => |reg| try std.testing.expect(isCallee(config, true, reg)),
                .slot, .unused => {},
            }
        }
    }

    for (0..func.vregs.len) |a| {
        for (a + 1..func.vregs.len) |b| {
            if (!analysis.interference.has(a, b)) continue;
            try std.testing.expect(!sameRegister(alloc.locations[a], alloc.locations[b]));
        }
    }

    for (alloc.entries) |entry| {
        try std.testing.expect(entry.vreg < alloc.locations.len);
        try std.testing.expect(locationEql(entry.location, alloc.locations[entry.vreg]));
        try std.testing.expect(entry.start <= entry.end);
    }
}

test "ssa allocator interface selects linear scan at O0 and SSA allocator at O1" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const makeCopy = struct {
        fn call(alloc: std.mem.Allocator) !mir.Function {
            const vregs = try alloc.alloc(mir.VRegInfo, 2);
            vregs[0] = .{ .ty = i64Type(), .param = .function };
            vregs[1] = .{ .ty = i64Type() };
            const entry_insts = try alloc.alloc(mir.Inst, 2);
            entry_insts[0] = .{
                .op = .mov,
                .dst = 1,
                .ty = i64Type(),
                .operands = try ops(alloc, &.{0}),
            };
            entry_insts[1] = .{
                .op = .ret,
                .ty = .{},
                .operands = try ops(alloc, &.{1}),
            };
            const blocks = try alloc.alloc(mir.Block, 1);
            blocks[0] = .{ .params = &.{}, .insts = entry_insts };
            const params = try alloc.alloc(mir.VReg, 1);
            params[0] = 0;
            return .{
                .name = "copy",
                .ret_ty = i64Type(),
                .params = params,
                .entry = 0,
                .blocks = blocks,
                .vregs = vregs,
            };
        }
    }.call;

    var linear_func = try makeCopy(arena);
    const linear_alloc = try regalloc.allocateWithOptions(
        arena,
        &linear_func,
        &test_config,
        .{ .opt_level = 0 },
    );
    var linear_merged = false;
    for (linear_alloc.representative, 0..) |rep, index| {
        if (rep != index) linear_merged = true;
    }
    try std.testing.expect(linear_merged);
    try std.testing.expect(locationEql(linear_alloc.locations[0], linear_alloc.locations[1]));

    var ssa_func = try makeCopy(arena);
    const ssa_alloc = try regalloc.allocateWithOptions(
        arena,
        &ssa_func,
        &test_config,
        .{ .opt_level = 1 },
    );
    for (ssa_alloc.representative, 0..) |rep, index| {
        try std.testing.expectEqual(@as(mir.VReg, @intCast(index)), rep);
    }
    try std.testing.expect(locationEql(ssa_alloc.locations[0], ssa_alloc.locations[1]));
    try validateSsaAlloc(arena, &ssa_func, &ssa_alloc, &test_config);
}

test "ssa allocator falls back to linear scan for non-ssa mir" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const vregs = try arena.alloc(mir.VRegInfo, 2);
    vregs[0] = .{ .ty = i64Type() };
    vregs[1] = .{ .ty = i64Type() };
    const insts = try arena.alloc(mir.Inst, 3);
    insts[0] = .{ .op = .const_int, .dst = 0, .ty = i64Type(), .imm = 5 };
    insts[1] = .{ .op = .const_int, .dst = 0, .ty = i64Type(), .imm = 7 };
    insts[2] = .{ .op = .ret, .ty = .{}, .operands = try ops(arena, &.{0}) };
    const blocks = try arena.alloc(mir.Block, 1);
    blocks[0] = .{ .params = &.{}, .insts = insts };
    var func = mir.Function{
        .name = "non_ssa",
        .ret_ty = i64Type(),
        .params = &.{},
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
    try std.testing.expectEqual(@as(usize, 2), alloc.locations.len);
    try std.testing.expect(alloc.locations[0] != .unused);
}

test "ssa allocator keeps call-crossing values in callee registers or slots" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const vregs = try arena.alloc(mir.VRegInfo, 3);
    vregs[0] = .{ .ty = i64Type(), .param = .function };
    vregs[1] = .{ .ty = i64Type() };
    vregs[2] = .{ .ty = i64Type() };
    const insts = try arena.alloc(mir.Inst, 3);
    insts[0] = .{
        .op = .call,
        .dst = 1,
        .ty = i64Type(),
        .operands = try ops(arena, &.{0}),
        .extra = .{ .call = .{ .symbol = "callee" } },
    };
    insts[1] = .{
        .op = .add,
        .dst = 2,
        .ty = i64Type(),
        .operands = try ops(arena, &.{ 0, 1 }),
    };
    insts[2] = .{ .op = .ret, .ty = .{}, .operands = try ops(arena, &.{2}) };
    const blocks = try arena.alloc(mir.Block, 1);
    blocks[0] = .{ .params = &.{}, .insts = insts };
    const params = try arena.alloc(mir.VReg, 1);
    params[0] = 0;
    var func = mir.Function{
        .name = "call_cross",
        .ret_ty = i64Type(),
        .params = params,
        .entry = 0,
        .blocks = blocks,
        .vregs = vregs,
    };

    const alloc = try regalloc.allocateWithOptions(arena, &func, &test_config, .{ .opt_level = 1 });
    try std.testing.expect(alloc.locations[0] == .gpr);
    try std.testing.expect(isCallee(&test_config, false, alloc.locations[0].gpr));
    try validateSsaAlloc(arena, &func, &alloc, &test_config);

    const fregs = try arena.alloc(mir.VRegInfo, 3);
    fregs[0] = .{ .ty = f64Type(), .param = .function };
    fregs[1] = .{ .ty = f64Type() };
    fregs[2] = .{ .ty = f64Type() };
    const finsts = try arena.alloc(mir.Inst, 3);
    finsts[0] = .{
        .op = .call,
        .dst = 1,
        .ty = f64Type(),
        .operands = try ops(arena, &.{0}),
        .extra = .{ .call = .{ .symbol = "fcallee" } },
    };
    finsts[1] = .{
        .op = .fadd,
        .dst = 2,
        .ty = f64Type(),
        .operands = try ops(arena, &.{ 0, 1 }),
    };
    finsts[2] = .{ .op = .ret, .ty = .{}, .operands = try ops(arena, &.{2}) };
    const fblocks = try arena.alloc(mir.Block, 1);
    fblocks[0] = .{ .params = &.{}, .insts = finsts };
    var ffunc = mir.Function{
        .name = "float_call_cross",
        .ret_ty = f64Type(),
        .params = params,
        .entry = 0,
        .blocks = fblocks,
        .vregs = fregs,
    };
    const falloc = try regalloc.allocateWithOptions(
        arena,
        &ffunc,
        &no_callee_fpr_config,
        .{ .opt_level = 1 },
    );
    try std.testing.expectEqual(regalloc.Location.slot, falloc.locations[0]);
    try validateSsaAlloc(arena, &ffunc, &falloc, &no_callee_fpr_config);
}

test "ssa allocator uses leaf pool for single-param leaf functions and normal pool otherwise" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const leaf_vregs = try arena.alloc(mir.VRegInfo, 3);
    leaf_vregs[0] = .{ .ty = i64Type(), .param = .function };
    leaf_vregs[1] = .{ .ty = i64Type() };
    leaf_vregs[2] = .{ .ty = i64Type() };
    const leaf_insts = try arena.alloc(mir.Inst, 3);
    leaf_insts[0] = .{ .op = .const_int, .dst = 1, .ty = i64Type(), .imm = 7 };
    leaf_insts[1] = .{
        .op = .add,
        .dst = 2,
        .ty = i64Type(),
        .operands = try ops(arena, &.{ 0, 1 }),
    };
    leaf_insts[2] = .{ .op = .ret, .ty = .{}, .operands = try ops(arena, &.{2}) };
    const leaf_blocks = try arena.alloc(mir.Block, 1);
    leaf_blocks[0] = .{ .params = &.{}, .insts = leaf_insts };
    const params = try arena.alloc(mir.VReg, 1);
    params[0] = 0;
    var leaf_func = mir.Function{
        .name = "leaf",
        .ret_ty = i64Type(),
        .params = params,
        .entry = 0,
        .blocks = leaf_blocks,
        .vregs = leaf_vregs,
    };

    const leaf_alloc = try regalloc.allocateWithOptions(
        arena,
        &leaf_func,
        &test_config,
        .{ .opt_level = 1 },
    );
    var leaf_gpr_seen = false;
    for (leaf_alloc.locations) |location| {
        switch (location) {
            .gpr => |reg| {
                try std.testing.expect(inPool(reg, &leaf_gpr_pool));
                leaf_gpr_seen = true;
            },
            else => {},
        }
    }
    try std.testing.expect(leaf_gpr_seen);
    try validateSsaAlloc(arena, &leaf_func, &leaf_alloc, &test_config);

    const two_params = try arena.alloc(mir.VReg, 2);
    two_params[0] = 0;
    two_params[1] = 1;
    const normal_vregs = try arena.alloc(mir.VRegInfo, 3);
    normal_vregs[0] = .{ .ty = i64Type(), .param = .function };
    normal_vregs[1] = .{ .ty = i64Type(), .param = .function };
    normal_vregs[2] = .{ .ty = i64Type() };
    const normal_insts = try arena.alloc(mir.Inst, 2);
    normal_insts[0] = .{
        .op = .add,
        .dst = 2,
        .ty = i64Type(),
        .operands = try ops(arena, &.{ 0, 1 }),
    };
    normal_insts[1] = .{ .op = .ret, .ty = .{}, .operands = try ops(arena, &.{2}) };
    const normal_blocks = try arena.alloc(mir.Block, 1);
    normal_blocks[0] = .{ .params = &.{}, .insts = normal_insts };
    var normal_func = mir.Function{
        .name = "normal",
        .ret_ty = i64Type(),
        .params = two_params,
        .entry = 0,
        .blocks = normal_blocks,
        .vregs = normal_vregs,
    };
    const normal_alloc = try regalloc.allocateWithOptions(
        arena,
        &normal_func,
        &test_config,
        .{ .opt_level = 1 },
    );
    var normal_gpr_seen = false;
    for (normal_alloc.locations) |location| {
        switch (location) {
            .gpr => |reg| {
                try std.testing.expect(inPool(reg, &gpr_pool));
                normal_gpr_seen = true;
            },
            else => {},
        }
    }
    try std.testing.expect(normal_gpr_seen);
    try validateSsaAlloc(arena, &normal_func, &normal_alloc, &test_config);
}

test "ssa allocator spills under register pressure without interfering colors" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const param_count = 6;
    const vregs = try arena.alloc(mir.VRegInfo, param_count + 5);
    for (0..param_count) |index| {
        vregs[index] = .{ .ty = i64Type(), .param = .function };
    }
    for (param_count..vregs.len) |index| {
        vregs[index] = .{ .ty = i64Type() };
    }
    const insts = try arena.alloc(mir.Inst, 6);
    insts[0] = .{
        .op = .add,
        .dst = 6,
        .ty = i64Type(),
        .operands = try ops(arena, &.{ 0, 1 }),
    };
    insts[1] = .{
        .op = .add,
        .dst = 7,
        .ty = i64Type(),
        .operands = try ops(arena, &.{ 2, 3 }),
    };
    insts[2] = .{
        .op = .add,
        .dst = 8,
        .ty = i64Type(),
        .operands = try ops(arena, &.{ 4, 5 }),
    };
    insts[3] = .{
        .op = .add,
        .dst = 9,
        .ty = i64Type(),
        .operands = try ops(arena, &.{ 6, 7 }),
    };
    insts[4] = .{
        .op = .add,
        .dst = 10,
        .ty = i64Type(),
        .operands = try ops(arena, &.{ 8, 9 }),
    };
    insts[5] = .{ .op = .ret, .ty = .{}, .operands = try ops(arena, &.{10}) };
    const blocks = try arena.alloc(mir.Block, 1);
    blocks[0] = .{ .params = &.{}, .insts = insts };
    const params = try arena.alloc(mir.VReg, param_count);
    for (0..param_count) |index| params[index] = @intCast(index);
    var func = mir.Function{
        .name = "pressure",
        .ret_ty = i64Type(),
        .params = params,
        .entry = 0,
        .blocks = blocks,
        .vregs = vregs,
    };

    const alloc = try regalloc.allocateWithOptions(arena, &func, &small_config, .{ .opt_level = 1 });
    var slot_count: usize = 0;
    var gpr_count: usize = 0;
    for (alloc.locations) |location| {
        switch (location) {
            .slot => slot_count += 1,
            .gpr => gpr_count += 1,
            else => {},
        }
    }
    try std.testing.expect(slot_count > 0);
    try std.testing.expect(gpr_count > 0);
    try validateSsaAlloc(arena, &func, &alloc, &small_config);
}

test "ssa allocator spills vectors into aligned frame slots" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const vregs = try arena.alloc(mir.VRegInfo, 7);
    for (0..4) |index| {
        vregs[index] = .{ .ty = v4i32Type(), .param = .function };
    }
    for (4..7) |index| {
        vregs[index] = .{ .ty = v4i32Type() };
    }
    const insts = try arena.alloc(mir.Inst, 4);
    insts[0] = .{
        .op = .add,
        .dst = 4,
        .ty = v4i32Type(),
        .operands = try ops(arena, &.{ 0, 1 }),
    };
    insts[1] = .{
        .op = .add,
        .dst = 5,
        .ty = v4i32Type(),
        .operands = try ops(arena, &.{ 2, 3 }),
    };
    insts[2] = .{
        .op = .add,
        .dst = 6,
        .ty = v4i32Type(),
        .operands = try ops(arena, &.{ 4, 5 }),
    };
    insts[3] = .{ .op = .ret, .ty = .{}, .operands = try ops(arena, &.{6}) };
    const blocks = try arena.alloc(mir.Block, 1);
    blocks[0] = .{ .params = &.{}, .insts = insts };
    const params = try arena.alloc(mir.VReg, 4);
    const param_ids = [_]mir.VReg{ 0, 1, 2, 3 };
    @memcpy(params, &param_ids);
    var func = mir.Function{
        .name = "vector_pressure",
        .ret_ty = v4i32Type(),
        .params = params,
        .entry = 0,
        .blocks = blocks,
        .vregs = vregs,
    };

    const alloc = try regalloc.allocateWithOptions(
        arena,
        &func,
        &vector_config,
        .{ .opt_level = 1 },
    );
    var slot_count: usize = 0;
    var fpr_count: usize = 0;
    for (alloc.locations, 0..) |location, vreg| {
        switch (location) {
            .slot => {
                slot_count += 1;
                try std.testing.expect(vreg < func.vregs.len);
            },
            .fpr => |reg| {
                fpr_count += 1;
                try std.testing.expect(inPool(reg, &vector_pool));
            },
            else => {},
        }
    }
    try std.testing.expect(slot_count > 0);
    try std.testing.expect(fpr_count > 0);
    const frame_info = try frame.layoutFrame(arena, &func, &alloc, 0, &vector_config);
    var saw_disp = false;
    for (alloc.locations, 0..) |location, vreg| {
        if (location != .slot) continue;
        const disp = frame_info.value_disp[vreg];
        try std.testing.expect(disp != frame.no_disp);
        try std.testing.expectEqual(@as(i32, 0), @mod(disp, 16));
        saw_disp = true;
    }
    try std.testing.expect(saw_disp);
    try std.testing.expect(frame_info.frame_size > 0);
    try validateSsaAlloc(arena, &func, &alloc, &vector_config);

    const call_vregs = try arena.alloc(mir.VRegInfo, 3);
    call_vregs[0] = .{ .ty = v4i32Type(), .param = .function };
    call_vregs[1] = .{ .ty = v4i32Type() };
    call_vregs[2] = .{ .ty = v4i32Type() };
    const call_insts = try arena.alloc(mir.Inst, 3);
    call_insts[0] = .{
        .op = .call,
        .dst = 1,
        .ty = v4i32Type(),
        .extra = .{ .call = .{ .symbol = "vcallee" } },
    };
    call_insts[1] = .{
        .op = .add,
        .dst = 2,
        .ty = v4i32Type(),
        .operands = try ops(arena, &.{ 0, 1 }),
    };
    call_insts[2] = .{ .op = .ret, .ty = .{}, .operands = try ops(arena, &.{2}) };
    const call_blocks = try arena.alloc(mir.Block, 1);
    call_blocks[0] = .{ .params = &.{}, .insts = call_insts };
    const call_params = try arena.alloc(mir.VReg, 1);
    call_params[0] = 0;
    var call_func = mir.Function{
        .name = "vector_call_cross",
        .ret_ty = v4i32Type(),
        .params = call_params,
        .entry = 0,
        .blocks = call_blocks,
        .vregs = call_vregs,
    };
    const call_alloc = try regalloc.allocateWithOptions(
        arena,
        &call_func,
        &vector_config,
        .{ .opt_level = 1 },
    );
    try std.testing.expectEqual(regalloc.Location.slot, call_alloc.locations[0]);
    try validateSsaAlloc(arena, &call_func, &call_alloc, &vector_config);
}

test "ssa allocator uses sparse liveness for large straight-line functions" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const chain_length = 3000;
    const vregs = try arena.alloc(mir.VRegInfo, chain_length + 1);
    vregs[0] = .{ .ty = i64Type(), .param = .function };
    for (1..vregs.len) |index| vregs[index] = .{ .ty = i64Type() };

    const insts = try arena.alloc(mir.Inst, chain_length + 1);
    for (0..chain_length) |index| {
        const src: mir.VReg = @intCast(index);
        insts[index] = .{
            .op = .add,
            .dst = src + 1,
            .ty = i64Type(),
            .operands = try ops(arena, &.{ src, src }),
        };
    }
    insts[chain_length] = .{
        .op = .ret,
        .ty = .{},
        .operands = try ops(arena, &.{@intCast(chain_length)}),
    };
    const blocks = try arena.alloc(mir.Block, 1);
    blocks[0] = .{ .params = &.{}, .insts = insts };
    const params = try arena.alloc(mir.VReg, 1);
    params[0] = 0;
    var func = mir.Function{
        .name = "large_chain",
        .ret_ty = i64Type(),
        .params = params,
        .entry = 0,
        .blocks = blocks,
        .vregs = vregs,
    };

    const alloc = try regalloc.allocateWithOptions(arena, &func, &test_config, .{ .opt_level = 1 });
    const analysis = (try ssa_flow.analyze(arena, &func)) orelse return error.InvalidSsa;
    try std.testing.expect(analysis.sparse_live);
    try std.testing.expectEqual(@as(usize, 0), analysis.live_before_words.len);
    const before_last = analysis.liveBefore(0, chain_length - 1);
    try std.testing.expect(before_last.has(chain_length - 1));
    try validateSsaAlloc(arena, &func, &alloc, &test_config);
}

test "ssa interference drops repeated edges before coloring" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var interference = try ssa_flow.Interference.init(arena, 3);
    try interference.add(arena, 0, 1);
    try interference.add(arena, 0, 1);
    try interference.add(arena, 1, 0);
    try interference.add(arena, 1, 2);
    interference.finalize();

    try std.testing.expectEqual(@as(usize, 1), interference.row(0).len);
    try std.testing.expectEqual(@as(usize, 2), interference.row(1).len);
    try std.testing.expectEqual(@as(usize, 1), interference.row(2).len);
    try std.testing.expect(interference.has(0, 1));
    try std.testing.expect(interference.has(2, 1));
    try std.testing.expect(!interference.has(0, 2));
}

test "ssa liveness accounts for sparse span metadata in storage choice" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const param_count = 88;
    const chain_length = 2761;
    const sum_length = param_count - 1;
    const chain_start = param_count;
    const sum_start = chain_start + chain_length;
    const vcount = sum_start + sum_length;

    const vregs = try arena.alloc(mir.VRegInfo, vcount);
    for (0..param_count) |index| vregs[index] = .{ .ty = i64Type(), .param = .function };
    for (param_count..vcount) |index| vregs[index] = .{ .ty = i64Type() };

    const insts = try arena.alloc(mir.Inst, chain_length + sum_length + 1);
    var prev: mir.VReg = 0;
    for (0..chain_length) |index| {
        const dst: mir.VReg = @intCast(chain_start + index);
        insts[index] = .{
            .op = .add,
            .dst = dst,
            .ty = i64Type(),
            .operands = try ops(arena, &.{ prev, 0 }),
        };
        prev = dst;
    }
    var acc: mir.VReg = 1;
    for (0..sum_length) |index| {
        const dst: mir.VReg = @intCast(sum_start + index);
        insts[chain_length + index] = .{
            .op = .add,
            .dst = dst,
            .ty = i64Type(),
            .operands = try ops(arena, &.{ acc, @as(mir.VReg, @intCast(index + 2)) }),
        };
        acc = dst;
    }
    insts[insts.len - 1] = .{
        .op = .ret,
        .ty = .{},
        .operands = try ops(arena, &.{acc}),
    };
    const blocks = try arena.alloc(mir.Block, 1);
    blocks[0] = .{ .params = &.{}, .insts = insts };
    const params = try arena.alloc(mir.VReg, param_count);
    for (0..param_count) |index| params[index] = @intCast(index);
    const func = mir.Function{
        .name = "span_boundary",
        .ret_ty = i64Type(),
        .params = params,
        .entry = 0,
        .blocks = blocks,
        .vregs = vregs,
    };

    const analysis = (try ssa_flow.analyze(arena, &func)) orelse return error.InvalidSsa;
    try std.testing.expect(!analysis.sparse_live);
    try std.testing.expectEqual(@as(usize, 0), analysis.live_before_sparse.len);
    try std.testing.expectEqual(@as(usize, 0), analysis.entry_live_sparse.len);
}

test "ssa liveness keeps dense storage when live sets are wide" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const param_count = 300;
    const chain_length = 2700;
    const sum_length = param_count - 1;
    const chain_start = param_count;
    const sum_start = chain_start + chain_length;
    const vcount = sum_start + sum_length;

    const vregs = try arena.alloc(mir.VRegInfo, vcount);
    for (0..param_count) |index| vregs[index] = .{ .ty = i64Type(), .param = .function };
    for (param_count..vcount) |index| vregs[index] = .{ .ty = i64Type() };

    const insts = try arena.alloc(mir.Inst, chain_length + sum_length + 1);
    var prev: mir.VReg = 0;
    for (0..chain_length) |index| {
        const dst: mir.VReg = @intCast(chain_start + index);
        insts[index] = .{
            .op = .add,
            .dst = dst,
            .ty = i64Type(),
            .operands = try ops(arena, &.{ prev, 0 }),
        };
        prev = dst;
    }
    var acc: mir.VReg = 1;
    for (0..sum_length) |index| {
        const dst: mir.VReg = @intCast(sum_start + index);
        insts[chain_length + index] = .{
            .op = .add,
            .dst = dst,
            .ty = i64Type(),
            .operands = try ops(arena, &.{ acc, @as(mir.VReg, @intCast(index + 2)) }),
        };
        acc = dst;
    }
    insts[insts.len - 1] = .{
        .op = .ret,
        .ty = .{},
        .operands = try ops(arena, &.{acc}),
    };
    const blocks = try arena.alloc(mir.Block, 1);
    blocks[0] = .{ .params = &.{}, .insts = insts };
    const params = try arena.alloc(mir.VReg, param_count);
    for (0..param_count) |index| params[index] = @intCast(index);
    const func = mir.Function{
        .name = "wide_live",
        .ret_ty = i64Type(),
        .params = params,
        .entry = 0,
        .blocks = blocks,
        .vregs = vregs,
    };

    const analysis = (try ssa_flow.analyze(arena, &func)) orelse return error.InvalidSsa;
    try std.testing.expect(!analysis.sparse_live);
    try std.testing.expectEqual(@as(usize, 0), analysis.live_before_sparse.len);
    const middle = analysis.liveBefore(0, chain_length / 2);
    try std.testing.expect(middle.has(0));
    try std.testing.expect(middle.has(param_count - 1));
}

test "ssa allocator casts in place when the operand dies at the cast" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const i32_type: mir.MirType = .{ .kind = .int, .bits = 32 };
    const vregs = try arena.alloc(mir.VRegInfo, 3);
    vregs[0] = .{ .ty = i32_type, .param = .function };
    vregs[1] = .{ .ty = i64Type() };
    vregs[2] = .{ .ty = i32_type };
    const insts = try arena.alloc(mir.Inst, 3);
    insts[0] = .{ .op = .sext, .dst = 1, .ty = i64Type(), .operands = try ops(arena, &.{0}) };
    insts[1] = .{ .op = .trunc, .dst = 2, .ty = i32_type, .operands = try ops(arena, &.{1}) };
    insts[2] = .{ .op = .ret, .ty = .{}, .operands = try ops(arena, &.{2}) };
    const blocks = try arena.alloc(mir.Block, 1);
    blocks[0] = .{ .params = &.{}, .insts = insts };
    const params = try arena.alloc(mir.VReg, 1);
    params[0] = 0;
    var func = mir.Function{
        .name = "casts",
        .ret_ty = i32_type,
        .params = params,
        .entry = 0,
        .blocks = blocks,
        .vregs = vregs,
    };

    const alloc = try regalloc.allocateWithOptions(arena, &func, &test_config, .{ .opt_level = 1 });
    try std.testing.expect(sameRegister(alloc.locations[0], alloc.locations[1]));
    try std.testing.expect(sameRegister(alloc.locations[1], alloc.locations[2]));
    try validateSsaAlloc(arena, &func, &alloc, &test_config);
}

test "ssa allocator gives a spilled copy the slot of its source" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // NOTE: six values, a copy of each, and then both of every pair, so they are all live at once.
    const count = 6;
    const vregs = try arena.alloc(mir.VRegInfo, count * 4 - 1);
    for (vregs, 0..) |*info, index| {
        info.* = .{ .ty = i64Type(), .param = if (index < count) .function else .none };
    }
    const insts = try arena.alloc(mir.Inst, count * 3);
    for (0..count) |index| {
        insts[index] = .{
            .op = .mov,
            .dst = @intCast(count + index),
            .ty = i64Type(),
            .operands = try ops(arena, &.{@intCast(index)}),
        };
    }
    var sum: mir.VReg = 0;
    for (1..count * 2) |index| {
        const dst: mir.VReg = @intCast(count * 2 + index - 1);
        insts[count + index - 1] = .{
            .op = .add,
            .dst = dst,
            .ty = i64Type(),
            .operands = try ops(arena, &.{ sum, @intCast(index) }),
        };
        sum = dst;
    }
    insts[count * 3 - 1] = .{ .op = .ret, .ty = .{}, .operands = try ops(arena, &.{sum}) };
    const blocks = try arena.alloc(mir.Block, 1);
    blocks[0] = .{ .params = &.{}, .insts = insts };
    const params = try arena.alloc(mir.VReg, count);
    for (params, 0..) |*param, index| param.* = @intCast(index);
    var func = mir.Function{
        .name = "copies",
        .ret_ty = i64Type(),
        .params = params,
        .entry = 0,
        .blocks = blocks,
        .vregs = vregs,
    };

    const alloc = try regalloc.allocateWithOptions(arena, &func, &small_config, .{ .opt_level = 1 });
    var shared: usize = 0;
    for (func.blocks[0].insts) |inst| {
        if (inst.op != .mov) continue;
        const dst = inst.dst.?;
        const src = inst.operands[0];
        if (alloc.locations[dst] != .slot or alloc.locations[src] != .slot) continue;
        try std.testing.expectEqual(alloc.representative[src], alloc.representative[dst]);
        shared += 1;
    }
    try std.testing.expect(shared > 0);
}
