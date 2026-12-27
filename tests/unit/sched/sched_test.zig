const std = @import("std");
const mir = @import("../../../src/mir/mod.zig");
const sched_model = @import("../../../src/sched/model.zig");
const sched = @import("../../../src/sched/mod.zig");
const regalloc = @import("../../../src/regalloc/mod.zig");
const frame = @import("../../../src/mir/frame/layout.zig");

const Alloc = regalloc.Alloc;
const Location = regalloc.Location;

fn i64Type() mir.MirType {
    return .{ .kind = .int, .bits = 64 };
}

fn ptrType() mir.MirType {
    return .{ .kind = .ptr, .bits = 64 };
}

fn syntheticSchedule(inst: *const mir.Inst) sched_model.InstSchedule {
    return switch (inst.op) {
        .mul => .{ .unit = .mul, .latency = 4 },
        .load => .{ .unit = .mem, .latency = 5 },
        .store => .{ .unit = .mem, .latency = 1 },
        .call => .{ .unit = .call, .latency = 3 },
        .udiv, .sdiv, .urem, .srem => .{ .unit = .div, .latency = 10 },
        .fadd => .{ .unit = .fp, .latency = 3 },
        else => .{ .unit = .alu, .latency = 1 },
    };
}

const synthetic_model = sched_model.Model{ .lookup = syntheticSchedule };

const BlockBuilder = struct {
    params: std.ArrayList(mir.VReg) = .empty,
    insts: std.ArrayList(mir.Inst) = .empty,
};

const FuncBuilder = struct {
    arena: std.mem.Allocator,
    vregs: std.ArrayList(mir.VRegInfo) = .empty,
    params: std.ArrayList(mir.VReg) = .empty,
    blocks: std.ArrayList(BlockBuilder) = .empty,
    current: usize = 0,

    fn init(arena: std.mem.Allocator) !FuncBuilder {
        var builder = FuncBuilder{ .arena = arena };
        try builder.blocks.append(arena, .{});
        return builder;
    }

    fn addVreg(self: *FuncBuilder, ty: mir.MirType, kind: mir.ParamKind) !mir.VReg {
        const id: mir.VReg = @intCast(self.vregs.items.len);
        try self.vregs.append(self.arena, .{ .ty = ty, .param = kind });
        if (kind == .function) {
            try self.params.append(self.arena, id);
        }
        return id;
    }

    fn param(self: *FuncBuilder, ty: mir.MirType) !mir.VReg {
        return self.addVreg(ty, .function);
    }

    fn vreg(self: *FuncBuilder, ty: mir.MirType) !mir.VReg {
        return self.addVreg(ty, .none);
    }

    fn blockParam(self: *FuncBuilder, block_index: usize, ty: mir.MirType) !mir.VReg {
        const result = try self.addVreg(ty, .block);
        try self.blocks.items[block_index].params.append(self.arena, result);
        return result;
    }

    fn at(self: *FuncBuilder, block_index: usize) void {
        self.current = block_index;
    }

    fn newBlock(self: *FuncBuilder) !usize {
        const index = self.blocks.items.len;
        try self.blocks.append(self.arena, .{});
        return index;
    }

    fn emit(self: *FuncBuilder, inst: mir.Inst) !void {
        try self.blocks.items[self.current].insts.append(self.arena, inst);
    }

    fn finish(self: *FuncBuilder, name: []const u8) !*mir.Function {
        const blocks = try self.arena.alloc(mir.Block, self.blocks.items.len);
        for (self.blocks.items, 0..) |block, index| {
            blocks[index] = .{
                .params = try self.arena.dupe(mir.VReg, block.params.items),
                .insts = try self.arena.dupe(mir.Inst, block.insts.items),
            };
        }
        const func = try self.arena.create(mir.Function);
        func.* = .{
            .name = name,
            .ret_ty = i64Type(),
            .params = try self.arena.dupe(mir.VReg, self.params.items),
            .entry = 0,
            .blocks = blocks,
            .vregs = try self.arena.dupe(mir.VRegInfo, self.vregs.items),
        };
        return func;
    }
};

fn ops(arena: std.mem.Allocator, values: []const mir.VReg) ![]const mir.VReg {
    return try arena.dupe(mir.VReg, values);
}

fn binInst(
    arena: std.mem.Allocator,
    op: mir.Op,
    dst: mir.VReg,
    lhs: mir.VReg,
    rhs: mir.VReg,
) !mir.Inst {
    return .{
        .op = op,
        .dst = dst,
        .ty = i64Type(),
        .operands = try ops(arena, &.{ lhs, rhs }),
    };
}

fn retInst(arena: std.mem.Allocator, value: mir.VReg) !mir.Inst {
    return .{
        .op = .ret,
        .ty = i64Type(),
        .operands = try ops(arena, &.{value}),
    };
}

fn makeAlloc(
    arena: std.mem.Allocator,
    vcount: usize,
    locations: []const Location,
) !Alloc {
    const locs = try arena.dupe(Location, locations);
    const representative = try arena.alloc(mir.VReg, vcount);
    for (representative, 0..) |*rep, index| {
        rep.* = @intCast(index);
    }
    return .{
        .locations = locs,
        .entries = &.{},
        .callee_used = &.{},
        .callee_fpr_used = &.{},
        .representative = representative,
    };
}

fn dummyFrame() frame.FrameInfo {
    return .{
        .value_disp = &.{},
        .alloca_disp = &.{},
        .temp_disp = &.{},
        .frame_size = 0,
    };
}

fn findOpIndex(func: *const mir.Function, block_index: usize, op: mir.Op, dst: ?mir.VReg) ?usize {
    const block = &func.blocks[block_index];
    for (block.insts, 0..) |inst, index| {
        if (inst.op != op) {
            continue;
        }
        if (dst) |want| {
            if (inst.dst == null or inst.dst.? != want) {
                continue;
            }
        }
        return index;
    }
    return null;
}

fn peakGprPressure(arena: std.mem.Allocator, func: *const mir.Function) !usize {
    const vcount = func.vregs.len;
    const rem = try arena.alloc(u32, vcount);
    @memset(rem, 0);
    const live = try arena.alloc(bool, vcount);
    @memset(live, false);
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            for (inst.operands) |operand| {
                if (operand < vcount) {
                    rem[operand] += 1;
                }
            }
        }
    }
    var count: usize = 0;
    for (func.params) |param| {
        if (param < vcount and rem[param] > 0) {
            live[param] = true;
            count += 1;
        }
    }
    var peak = count;
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            for (inst.operands) |operand| {
                if (operand >= vcount) {
                    continue;
                }
                if (rem[operand] > 0) {
                    rem[operand] -= 1;
                }
                if (rem[operand] == 0 and live[operand]) {
                    live[operand] = false;
                    count -= 1;
                }
            }
            if (inst.dst) |dst| {
                if (dst < vcount and rem[dst] > 0 and !live[dst]) {
                    live[dst] = true;
                    count += 1;
                }
            }
            peak = @max(peak, count);
        }
    }
    return peak;
}

test "pre scheduler reorders pure chains by critical path and is idempotent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var builder = try FuncBuilder.init(arena);
    const x = try builder.param(i64Type());
    const y = try builder.param(i64Type());
    const a = try builder.vreg(i64Type());
    const b = try builder.vreg(i64Type());
    const c = try builder.vreg(i64Type());
    const d = try builder.vreg(i64Type());
    const result = try builder.vreg(i64Type());

    try builder.emit(try binInst(arena, .add, c, x, y));
    try builder.emit(try binInst(arena, .add, d, c, x));
    try builder.emit(try binInst(arena, .mul, a, x, y));
    try builder.emit(try binInst(arena, .mul, b, a, x));
    try builder.emit(try binInst(arena, .add, result, b, d));
    try builder.emit(try retInst(arena, result));
    const func = try builder.finish("pure_chains");

    const config = sched.Config{ .gpr_cap = 16, .fpr_cap = 16, .vector_cap = 8 };
    try std.testing.expect(try sched.schedulePre(arena, func, &synthetic_model, config));
    const block = &func.blocks[0];
    try std.testing.expectEqual(@as(usize, 6), block.insts.len);
    try std.testing.expectEqual(@as(?mir.VReg, a), block.insts[0].dst);
    try std.testing.expectEqual(@as(?mir.VReg, b), block.insts[1].dst);
    try std.testing.expectEqual(@as(?mir.VReg, c), block.insts[2].dst);
    try std.testing.expectEqual(@as(?mir.VReg, d), block.insts[3].dst);
    try std.testing.expectEqual(@as(?mir.VReg, result), block.insts[4].dst);
    try std.testing.expectEqual(mir.Op.ret, block.insts[5].op);
    try std.testing.expect(!try sched.schedulePre(arena, func, &synthetic_model, config));
    try std.testing.expectEqual(@as(?mir.VReg, a), block.insts[0].dst);
    try std.testing.expectEqual(@as(?mir.VReg, result), block.insts[4].dst);
}

test "pre scheduler respects pressure cap over critical path" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var builder = try FuncBuilder.init(arena);
    const a = try builder.param(i64Type());
    const b = try builder.param(i64Type());
    const c = try builder.param(i64Type());
    const rel = try builder.vreg(i64Type());
    const high = try builder.vreg(i64Type());
    const f1 = try builder.vreg(i64Type());
    const f2 = try builder.vreg(i64Type());

    try builder.emit(try binInst(arena, .mul, high, a, b));
    try builder.emit(try binInst(arena, .add, rel, a, c));
    try builder.emit(try binInst(arena, .add, f1, high, rel));
    try builder.emit(try binInst(arena, .add, f2, f1, b));
    try builder.emit(try retInst(arena, f2));
    const func = try builder.finish("pressure_cap");

    const before_peak = try peakGprPressure(arena, func);
    try std.testing.expect(before_peak > 3);
    const capped = sched.Config{ .gpr_cap = 3, .fpr_cap = 8, .vector_cap = 4 };
    try std.testing.expect(try sched.schedulePre(arena, func, &synthetic_model, capped));
    const block = &func.blocks[0];
    try std.testing.expectEqual(@as(?mir.VReg, rel), block.insts[0].dst);
    const after_peak = try peakGprPressure(arena, func);
    try std.testing.expect(after_peak <= 3);
    try std.testing.expect(!try sched.schedulePre(arena, func, &synthetic_model, capped));

    const uncapped = sched.Config{};
    var builder2 = try FuncBuilder.init(arena);
    const a2 = try builder2.param(i64Type());
    const b2 = try builder2.param(i64Type());
    const c2 = try builder2.param(i64Type());
    const rel2 = try builder2.vreg(i64Type());
    const high2 = try builder2.vreg(i64Type());
    const g1 = try builder2.vreg(i64Type());
    const g2 = try builder2.vreg(i64Type());
    try builder2.emit(try binInst(arena, .mul, high2, a2, b2));
    try builder2.emit(try binInst(arena, .add, rel2, a2, c2));
    try builder2.emit(try binInst(arena, .add, g1, high2, rel2));
    try builder2.emit(try binInst(arena, .add, g2, g1, b2));
    try builder2.emit(try retInst(arena, g2));
    const func2 = try builder2.finish("pressure_uncapped");
    _ = try sched.schedulePre(arena, func2, &synthetic_model, uncapped);
    try std.testing.expectEqual(@as(?mir.VReg, high2), func2.blocks[0].insts[0].dst);
}

test "pre scheduler preserves effect order, dependencies, and addr operands" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var builder = try FuncBuilder.init(arena);
    const x = try builder.param(i64Type());
    const ptr = try builder.param(ptrType());
    const seven = try builder.vreg(i64Type());
    const alloca = try builder.vreg(ptrType());
    const loaded = try builder.vreg(i64Type());
    const scaled = try builder.vreg(i64Type());
    const sum = try builder.vreg(i64Type());
    const called = try builder.vreg(i64Type());
    const result = try builder.vreg(i64Type());

    try builder.emit(.{
        .op = .const_int,
        .dst = seven,
        .ty = i64Type(),
        .imm = 7,
    });
    try builder.emit(.{
        .op = .alloca,
        .dst = alloca,
        .ty = ptrType(),
        .extra = .{ .alloca = .{ .alignment = 8, .bytes = 16 } },
    });
    try builder.emit(try binInst(arena, .add, scaled, x, seven));
    try builder.emit(.{
        .op = .load,
        .dst = loaded,
        .ty = i64Type(),
        .operands = try ops(arena, &.{ptr}),
        .addr_index = scaled,
        .addr_scale = 1,
        .addr_disp = 0,
    });
    try builder.emit(try binInst(arena, .add, sum, loaded, scaled));
    try builder.emit(.{
        .op = .store,
        .ty = i64Type(),
        .operands = try ops(arena, &.{ptr}),
        .addr_alloca = alloca,
        .addr_disp = 0,
    });
    try builder.emit(.{
        .op = .store,
        .ty = i64Type(),
        .operands = try ops(arena, &.{ ptr, sum }),
    });
    try builder.emit(.{
        .op = .call,
        .dst = called,
        .ty = i64Type(),
        .operands = try ops(arena, &.{x}),
        .extra = .{ .call = .{ .symbol = "callee" } },
    });
    try builder.emit(try binInst(arena, .add, result, called, x));
    try builder.emit(try retInst(arena, result));
    const func = try builder.finish("effects");

    const config = sched.Config{ .gpr_cap = 16, .fpr_cap = 16 };
    try std.testing.expect(try sched.schedulePre(arena, func, &synthetic_model, config));
    const block = &func.blocks[0];
    var effect_ops: std.ArrayList(mir.Op) = .empty;
    for (block.insts) |inst| {
        switch (inst.op) {
            .alloca, .load, .store, .call, .ret, .unreachable_ => try effect_ops.append(arena, inst.op),
            else => {},
        }
    }
    try std.testing.expectEqualSlices(mir.Op, &.{ .alloca, .load, .store, .store, .call, .ret }, effect_ops.items);
    const scaled_index = findOpIndex(func, 0, .add, scaled) orelse return error.TestUnexpectedResult;
    const loaded_index = findOpIndex(func, 0, .load, loaded) orelse return error.TestUnexpectedResult;
    try std.testing.expect(scaled_index < loaded_index);
    const load_index = findOpIndex(func, 0, .load, loaded) orelse return error.TestUnexpectedResult;
    const sum_index = findOpIndex(func, 0, .add, sum) orelse return error.TestUnexpectedResult;
    try std.testing.expect(load_index < sum_index);
    try std.testing.expectEqual(mir.Op.ret, block.insts[block.insts.len - 1].op);
}

test "pre scheduler preserves edge arguments and terminator placement" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var builder = try FuncBuilder.init(arena);
    const x = try builder.param(i64Type());
    const one = try builder.vreg(i64Type());
    const cond = try builder.vreg(i64Type());
    const then_value = try builder.vreg(i64Type());
    const else_value = try builder.vreg(i64Type());
    const then_block = try builder.newBlock();
    const else_block = try builder.newBlock();
    const then_param = try builder.blockParam(then_block, i64Type());
    const else_param = try builder.blockParam(else_block, i64Type());

    try builder.emit(.{ .op = .const_int, .dst = one, .ty = i64Type(), .imm = 1 });
    try builder.emit(try binInst(arena, .mul, then_value, x, x));
    try builder.emit(try binInst(arena, .add, else_value, x, one));
    try builder.emit(.{
        .op = .icmp,
        .dst = cond,
        .ty = .{ .kind = .int, .bits = 1 },
        .operands = try ops(arena, &.{ x, one }),
        .extra = .{ .cmp = .sgt },
    });
    try builder.emit(.{
        .op = .brif,
        .ty = i64Type(),
        .operands = try ops(arena, &.{cond}),
        .extra = .{ .brif = .{
            .then_edge = .{ .target = @intCast(then_block), .args = try ops(arena, &.{then_value}) },
            .else_edge = .{ .target = @intCast(else_block), .args = try ops(arena, &.{else_value}) },
        } },
    });
    builder.at(then_block);
    try builder.emit(try retInst(arena, then_param));
    builder.at(else_block);
    try builder.emit(try retInst(arena, else_param));
    const func = try builder.finish("edges");

    const config = sched.Config{ .gpr_cap = 16, .fpr_cap = 16 };
    try std.testing.expect(try sched.schedulePre(arena, func, &synthetic_model, config));
    const entry = &func.blocks[0];
    const term = entry.insts[entry.insts.len - 1];
    try std.testing.expectEqual(mir.Op.brif, term.op);
    const info = switch (term.extra) {
        .brif => |b| b,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualSlices(mir.VReg, &.{then_value}, info.then_edge.args);
    try std.testing.expectEqualSlices(mir.VReg, &.{else_value}, info.else_edge.args);
    try std.testing.expectEqual(mir.Op.ret, func.blocks[then_block].insts[0].op);
    try std.testing.expectEqual(mir.Op.ret, func.blocks[else_block].insts[0].op);
    const then_index = findOpIndex(func, 0, .mul, then_value) orelse return error.TestUnexpectedResult;
    const else_index = findOpIndex(func, 0, .add, else_value) orelse return error.TestUnexpectedResult;
    try std.testing.expect(then_index < entry.insts.len - 1);
    try std.testing.expect(else_index < entry.insts.len - 1);
}

test "pre scheduler is a no-op without a model" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var builder = try FuncBuilder.init(arena);
    const x = try builder.param(i64Type());
    const y = try builder.param(i64Type());
    const a = try builder.vreg(i64Type());
    const b = try builder.vreg(i64Type());
    try builder.emit(try binInst(arena, .add, a, x, y));
    try builder.emit(try binInst(arena, .mul, b, x, y));
    try builder.emit(try retInst(arena, b));
    const func = try builder.finish("noop_pre");
    const before = try arena.dupe(mir.Inst, func.blocks[0].insts);
    try std.testing.expect(!try sched.schedulePre(arena, func, null, sched.Config{}));
    try std.testing.expectEqualSlices(mir.Op, &.{ .add, .mul, .ret }, &.{ before[0].op, before[1].op, before[2].op });
    try std.testing.expectEqualSlices(
        mir.Op,
        &.{ .add, .mul, .ret },
        &.{ func.blocks[0].insts[0].op, func.blocks[0].insts[1].op, func.blocks[0].insts[2].op },
    );
}

test "post scheduler reorders register-only ops by latency and is idempotent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var builder = try FuncBuilder.init(arena);
    const a = try builder.param(i64Type());
    const b = try builder.param(i64Type());
    const c = try builder.vreg(i64Type());
    const m = try builder.vreg(i64Type());
    const result = try builder.vreg(i64Type());
    try builder.emit(try binInst(arena, .add, c, a, b));
    try builder.emit(try binInst(arena, .mul, m, a, b));
    try builder.emit(try binInst(arena, .add, result, c, m));
    try builder.emit(try retInst(arena, result));
    const func = try builder.finish("post_latency");
    const locations = [_]Location{
        .{ .gpr = 10 },
        .{ .gpr = 11 },
        .{ .gpr = 12 },
        .{ .gpr = 13 },
        .{ .gpr = 14 },
    };
    const alloc = try makeAlloc(arena, func.vregs.len, &locations);
    const frame_info = dummyFrame();
    const config = sched.Config{ .gpr_cap = 8, .fpr_cap = 8 };

    try std.testing.expect(try sched.schedulePost(arena, func, &alloc, &frame_info, &synthetic_model, config));
    const block = &func.blocks[0];
    try std.testing.expectEqual(@as(?mir.VReg, m), block.insts[0].dst);
    try std.testing.expectEqual(@as(?mir.VReg, c), block.insts[1].dst);
    try std.testing.expectEqual(@as(?mir.VReg, result), block.insts[2].dst);
    try std.testing.expectEqual(mir.Op.ret, block.insts[3].op);
    try std.testing.expect(!try sched.schedulePost(arena, func, &alloc, &frame_info, &synthetic_model, config));
    try std.testing.expectEqual(@as(?mir.VReg, m), block.insts[0].dst);
}

test "post scheduler leaves oversized regions alone" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var builder = try FuncBuilder.init(arena);
    const left = try builder.param(i64Type());
    const right = try builder.param(i64Type());
    var results: [65]mir.VReg = undefined;
    for (0..32) |index| {
        results[index] = try builder.vreg(i64Type());
        try builder.emit(try binInst(arena, .add, results[index], left, right));
    }
    for (32..results.len) |index| {
        results[index] = try builder.vreg(i64Type());
        try builder.emit(try binInst(arena, .mul, results[index], left, right));
    }
    try builder.emit(try retInst(arena, results[results.len - 1]));
    const func = try builder.finish("post_large_region");

    const locations = try arena.alloc(Location, func.vregs.len);
    locations[0] = .{ .gpr = 200 };
    locations[1] = .{ .gpr = 201 };
    for (results, 0..) |_, index| {
        locations[index + 2] = .{ .gpr = @intCast(index) };
    }
    const alloc = try makeAlloc(arena, func.vregs.len, locations);
    const frame_info = dummyFrame();

    try std.testing.expect(!try sched.schedulePost(arena, func, &alloc, &frame_info, &synthetic_model, .{}));
    try std.testing.expectEqual(results[0], func.blocks[0].insts[0].dst.?);
    try std.testing.expectEqual(results[32], func.blocks[0].insts[32].dst.?);
}

test "post scheduler respects RAW WAR and WAW physical hazards and barriers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var builder = try FuncBuilder.init(arena);
    const ptr = try builder.param(ptrType());
    const a = try builder.param(i64Type());
    const b = try builder.param(i64Type());
    const c = try builder.param(i64Type());
    const indep_add = try builder.vreg(i64Type());
    const indep_mul = try builder.vreg(i64Type());
    const raw_write = try builder.vreg(i64Type());
    const raw_read = try builder.vreg(i64Type());
    const war_read = try builder.vreg(i64Type());
    const war_write = try builder.vreg(i64Type());
    const waw_first = try builder.vreg(i64Type());
    const waw_second = try builder.vreg(i64Type());

    try builder.emit(try binInst(arena, .add, indep_add, a, b));
    try builder.emit(try binInst(arena, .mul, indep_mul, c, c));
    try builder.emit(.{ .op = .store, .ty = i64Type(), .operands = try ops(arena, &.{ ptr, a }) });
    try builder.emit(try binInst(arena, .add, raw_write, a, b));
    try builder.emit(try binInst(arena, .mul, raw_read, raw_write, c));
    try builder.emit(.{ .op = .store, .ty = i64Type(), .operands = try ops(arena, &.{ ptr, a }) });
    try builder.emit(try binInst(arena, .add, war_read, c, a));
    try builder.emit(try binInst(arena, .mul, war_write, a, b));
    try builder.emit(.{ .op = .store, .ty = i64Type(), .operands = try ops(arena, &.{ ptr, a }) });
    try builder.emit(try binInst(arena, .add, waw_first, a, b));
    try builder.emit(try binInst(arena, .mul, waw_second, a, b));
    try builder.emit(try retInst(arena, waw_second));
    const func = try builder.finish("post_hazards");

    const locations = [_]Location{
        .{ .gpr = 10 },
        .{ .gpr = 11 },
        .{ .gpr = 12 },
        .{ .gpr = 13 },
        .{ .gpr = 14 },
        .{ .gpr = 15 },
        .{ .gpr = 16 },
        .{ .gpr = 17 },
        .{ .gpr = 18 },
        .{ .gpr = 13 },
        .{ .gpr = 19 },
        .{ .gpr = 19 },
    };
    const alloc = try makeAlloc(arena, func.vregs.len, &locations);
    const frame_info = dummyFrame();
    const config = sched.Config{ .gpr_cap = 16, .fpr_cap = 16 };
    try std.testing.expect(try sched.schedulePost(arena, func, &alloc, &frame_info, &synthetic_model, config));
    const block = &func.blocks[0];
    try std.testing.expectEqual(@as(?mir.VReg, indep_mul), block.insts[0].dst);
    try std.testing.expectEqual(@as(?mir.VReg, indep_add), block.insts[1].dst);
    try std.testing.expectEqual(mir.Op.store, block.insts[2].op);
    try std.testing.expectEqual(@as(?mir.VReg, raw_write), block.insts[3].dst);
    try std.testing.expectEqual(@as(?mir.VReg, raw_read), block.insts[4].dst);
    try std.testing.expectEqual(mir.Op.store, block.insts[5].op);
    try std.testing.expectEqual(@as(?mir.VReg, war_read), block.insts[6].dst);
    try std.testing.expectEqual(@as(?mir.VReg, war_write), block.insts[7].dst);
    try std.testing.expectEqual(mir.Op.store, block.insts[8].op);
    try std.testing.expectEqual(@as(?mir.VReg, waw_first), block.insts[9].dst);
    try std.testing.expectEqual(@as(?mir.VReg, waw_second), block.insts[10].dst);
    try std.testing.expectEqual(mir.Op.ret, block.insts[11].op);
    try std.testing.expect(!try sched.schedulePost(arena, func, &alloc, &frame_info, &synthetic_model, config));
}

test "post scheduler keeps barriers, slots, and fused pairs in place" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var builder = try FuncBuilder.init(arena);
    const x = try builder.param(i64Type());
    const ptr = try builder.param(ptrType());
    const loaded = try builder.vreg(i64Type());
    const slot = try builder.vreg(i64Type());
    const a = try builder.vreg(i64Type());
    const b = try builder.vreg(i64Type());
    const cst = try builder.vreg(i64Type());
    const call_result = try builder.vreg(i64Type());
    const cond = try builder.vreg(i64Type());

    try builder.emit(.{ .op = .load, .dst = loaded, .ty = i64Type(), .operands = try ops(arena, &.{ptr}) });
    try builder.emit(.{ .op = .mov, .dst = slot, .ty = i64Type(), .operands = try ops(arena, &.{x}) });
    try builder.emit(try binInst(arena, .add, a, x, x));
    try builder.emit(try binInst(arena, .mul, b, x, x));
    try builder.emit(.{ .op = .const_int, .dst = cst, .ty = i64Type(), .imm = 9 });
    try builder.emit(.{
        .op = .call,
        .dst = call_result,
        .ty = i64Type(),
        .operands = try ops(arena, &.{cst}),
        .extra = .{ .call = .{ .symbol = "callee" } },
    });
    try builder.emit(.{
        .op = .icmp,
        .dst = cond,
        .ty = .{ .kind = .int, .bits = 1 },
        .operands = try ops(arena, &.{ x, x }),
        .extra = .{ .cmp = .eq },
    });
    try builder.emit(.{
        .op = .brif,
        .ty = i64Type(),
        .operands = try ops(arena, &.{cond}),
        .extra = .{ .brif = .{
            .then_edge = .{ .target = 0, .args = &.{} },
            .else_edge = .{ .target = 0, .args = &.{} },
        } },
    });
    const func = try builder.finish("post_barriers");

    const locations = [_]Location{
        .{ .gpr = 10 },
        .{ .gpr = 11 },
        .{ .gpr = 12 },
        .slot,
        .{ .gpr = 13 },
        .{ .gpr = 14 },
        .{ .gpr = 15 },
        .{ .gpr = 16 },
        .{ .gpr = 17 },
    };
    const alloc = try makeAlloc(arena, func.vregs.len, &locations);
    const frame_info = dummyFrame();
    const config = sched.Config{ .gpr_cap = 16, .fpr_cap = 16 };
    try std.testing.expect(try sched.schedulePost(arena, func, &alloc, &frame_info, &synthetic_model, config));
    const block = &func.blocks[0];
    try std.testing.expectEqual(mir.Op.load, block.insts[0].op);
    try std.testing.expectEqual(@as(?mir.VReg, slot), block.insts[1].dst);
    try std.testing.expectEqual(@as(?mir.VReg, b), block.insts[2].dst);
    try std.testing.expectEqual(@as(?mir.VReg, a), block.insts[3].dst);
    try std.testing.expectEqual(@as(?mir.VReg, cst), block.insts[4].dst);
    try std.testing.expectEqual(mir.Op.call, block.insts[5].op);
    try std.testing.expectEqual(@as(?mir.VReg, cond), block.insts[6].dst);
    try std.testing.expectEqual(mir.Op.brif, block.insts[7].op);
    try std.testing.expect(!try sched.schedulePost(arena, func, &alloc, &frame_info, &synthetic_model, config));
}

test "post scheduler is a no-op without a model" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var builder = try FuncBuilder.init(arena);
    const a = try builder.param(i64Type());
    const b = try builder.param(i64Type());
    const c = try builder.vreg(i64Type());
    const m = try builder.vreg(i64Type());
    try builder.emit(try binInst(arena, .add, c, a, b));
    try builder.emit(try binInst(arena, .mul, m, a, b));
    try builder.emit(try retInst(arena, m));
    const func = try builder.finish("noop_post");
    const locations = [_]Location{
        .{ .gpr = 10 },
        .{ .gpr = 11 },
        .{ .gpr = 12 },
        .{ .gpr = 13 },
    };
    const alloc = try makeAlloc(arena, func.vregs.len, &locations);
    const frame_info = dummyFrame();
    try std.testing.expect(!try sched.schedulePost(arena, func, &alloc, &frame_info, null, sched.Config{}));
    try std.testing.expectEqual(mir.Op.add, func.blocks[0].insts[0].op);
    try std.testing.expectEqual(mir.Op.mul, func.blocks[0].insts[1].op);
}

test "pre scheduler keeps the results with a call whose argument was made just before it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var builder = try FuncBuilder.init(arena);
    const x = try builder.param(i64Type());
    const arg = try builder.vreg(i64Type());
    const low = try builder.vreg(i64Type());
    const high = try builder.vreg(i64Type());
    const product = try builder.vreg(i64Type());
    const scaled = try builder.vreg(i64Type());
    const sum = try builder.vreg(i64Type());

    try builder.emit(try binInst(arena, .add, arg, x, x));
    try builder.emit(.{
        .op = .call,
        .dst = low,
        .ty = i64Type(),
        .operands = try ops(arena, &.{arg}),
        .extra = .{ .call = .{ .symbol = "pair" } },
    });
    try builder.emit(.{
        .op = .call_result,
        .dst = high,
        .ty = i64Type(),
        .operands = try ops(arena, &.{low}),
        .extra = .{ .result_register = 1 },
    });
    // NOTE: a chain long enough to be preferred over reading the second result.
    try builder.emit(try binInst(arena, .mul, product, x, x));
    try builder.emit(try binInst(arena, .mul, scaled, product, x));
    try builder.emit(try binInst(arena, .add, sum, scaled, high));
    try builder.emit(try retInst(arena, sum));
    const func = try builder.finish("call_pair");

    const config = sched.Config{ .gpr_cap = 16, .fpr_cap = 16, .vector_cap = 8 };
    _ = try sched.schedulePre(arena, func, &synthetic_model, config);
    const call_at = findOpIndex(func, 0, .call, null).?;
    try std.testing.expectEqual(mir.Op.call_result, func.blocks[0].insts[call_at + 1].op);
}
