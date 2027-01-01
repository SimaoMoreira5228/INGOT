const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const types = @import("../../../../src/ir/types.zig");
const builder_mod = @import("../../../../src/ir/builder.zig");
const interp = @import("../../../../src/interp/mod.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");
const mir = @import("../../../../src/mir/mod.zig");
const mir_lower = @import("../../../../src/mir/lower/mod.zig");
const mir_opt = @import("../../../../src/mir/opt/mod.zig");
const mir_regalloc = @import("../../../../src/regalloc/mod.zig");
const mir_config = @import("../../../../src/backend/x86_64/mir/config.zig");
const text = @import("../../../../src/ir/text/mod.zig");

const Jit = jit_mod.Jit;
const FunctionBuilder = builder_mod.FunctionBuilder;
const Type = types.Type;
const Value = ir.Value;
const Result = interp.Result;
const Gpa = std.testing.allocator;

fn lookupFunction(comptime Fn: type, jit: *Jit, name: []const u8) !Fn {
    const raw = jit.lookup(name) orelse return error.TestUnexpectedResult;
    return @ptrCast(@alignCast(raw));
}

fn buildStressModule(ctx: *ir.Context, name: []const u8) !*ir.Module {
    const mod = try ctx.createModule(name);
    const i64_ty = try ctx.typeInt(64);
    const i32_ty = try ctx.typeInt(32);
    const f64_ty = try ctx.typeFloat(64);

    const two_i64 = [_]*const Type{ i64_ty, i64_ty };
    const heavy = try mod.createFunction("heavy_scalar", .c, &two_i64, i64_ty);
    {
        var fb = try FunctionBuilder.init(heavy);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const y = try fb.use(try fb.paramVar(1, "y"));
        var values: [12]*Value = undefined;
        for (0..values.len) |index| {
            const constant = try fb.constInt(i64_ty, @intCast(index + 1));
            const base = if (index % 2 == 0) x else y;
            const op: ir.Op = switch (index % 3) {
                0 => .mul,
                1 => .add,
                else => .xor,
            };
            values[index] = try fb.binary(op, base, constant, .{});
        }
        var sum = values[0];
        for (values[1..]) |value| {
            sum = try fb.binary(.add, sum, value, .{});
        }
        _ = try fb.ret(sum);
    }

    const inc = try mod.createFunction("inc", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(inc);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const three = try fb.constInt(i64_ty, 3);
        _ = try fb.ret(try fb.binary(.add, x, three, .{}));
    }

    const call_heavy = try mod.createFunction("call_heavy", .c, &two_i64, i64_ty);
    {
        var fb = try FunctionBuilder.init(call_heavy);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const y = try fb.use(try fb.paramVar(1, "y"));
        var values: [8]*Value = undefined;
        for (0..values.len) |index| {
            const constant = try fb.constInt(i64_ty, @intCast(index + 5));
            const base = if (index % 2 == 0) x else y;
            const op: ir.Op = switch (index % 3) {
                0 => .add,
                1 => .xor,
                else => .mul,
            };
            values[index] = try fb.binary(op, base, constant, .{});
        }
        const first = try fb.call(.{ .function = inc }, &.{x}, i64_ty, .c);
        const second = try fb.call(.{ .function = inc }, &.{y}, i64_ty, .c);
        var sum = try fb.binary(.add, first, second, .{});
        for (values) |value| {
            sum = try fb.binary(.add, sum, value, .{});
        }
        _ = try fb.ret(sum);
    }

    const finc = try mod.createFunction("finc", .c, &.{f64_ty}, f64_ty);
    {
        var fb = try FunctionBuilder.init(finc);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const one = try fb.constFloat(f64_ty, @bitCast(@as(f64, 1.25)));
        _ = try fb.ret(try fb.binary(.fadd, x, one, .{}));
    }

    const two_f64 = [_]*const Type{ f64_ty, f64_ty };
    const float_heavy = try mod.createFunction("float_heavy", .c, &two_f64, f64_ty);
    {
        var fb = try FunctionBuilder.init(float_heavy);
        const a = try fb.use(try fb.paramVar(0, "a"));
        const b = try fb.use(try fb.paramVar(1, "b"));
        const half = try fb.constFloat(f64_ty, @bitCast(@as(f64, 3.5)));
        var values: [7]*Value = undefined;
        for (0..values.len) |index| {
            const constant = try fb.constFloat(
                f64_ty,
                @bitCast(@as(f64, @floatFromInt(index + 2)) * 0.25),
            );
            const base = if (index % 2 == 0) a else b;
            const op: ir.Op = switch (index % 3) {
                0 => .fadd,
                1 => .fmul,
                else => .fsub,
            };
            values[index] = try fb.binary(op, base, constant, .{});
        }
        const called = try fb.call(.{ .function = finc }, &.{a}, f64_ty, .c);
        var sum = called;
        for (values) |value| {
            sum = try fb.binary(.fadd, sum, value, .{});
        }
        sum = try fb.binary(.fadd, sum, half, .{});
        sum = try fb.binary(.fsub, sum, half, .{});
        _ = try fb.ret(sum);
    }

    const v4 = try ctx.typeVector(4, i32_ty, false);
    const vec_pressure = try mod.createFunction("vec_pressure", .c, &.{i32_ty}, i32_ty);
    {
        var fb = try FunctionBuilder.init(vec_pressure);
        const lane = try fb.use(try fb.paramVar(0, "x"));
        const base = try fb.splat(lane, v4);
        var values: [9]*Value = undefined;
        for (0..values.len) |index| {
            const constant = try fb.constInt(i32_ty, @intCast(index + 3));
            const splat = try fb.splat(constant, v4);
            values[index] = try fb.binary(.add, base, splat, .{});
        }
        var sum = values[0];
        for (values[1..]) |value| {
            sum = try fb.binary(.add, sum, value, .{});
        }
        const extracted = try fb.extract(sum, 2);
        _ = try fb.ret(extracted);
    }

    const swap_loop = try mod.createFunction("swap_loop", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(swap_loop);
        const iters = try fb.use(try fb.paramVar(0, "iters"));
        const loop = try fb.newBlock("loop");
        const exit = try fb.newBlock("exit");
        const pa = try loop.addParam(i64_ty, "a");
        const pb = try loop.addParam(i64_ty, "b");
        const pn = try loop.addParam(i64_ty, "n");
        const result = try exit.addParam(i64_ty, "result");
        const one = try fb.constInt(i64_ty, 1);
        const two = try fb.constInt(i64_ty, 2);
        _ = try fb.brArgs(loop, &.{ one, two, iters });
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

    const split_pressure = try mod.createFunction("split_pressure", .c, &two_i64, i64_ty);
    {
        var fb = try FunctionBuilder.init(split_pressure);
        const n = try fb.use(try fb.paramVar(0, "n"));
        const e = try fb.use(try fb.paramVar(1, "e"));
        var values: [8]*Value = undefined;
        for (0..values.len) |index| {
            const constant = try fb.constInt(i64_ty, @intCast(index + 7));
            const op: ir.Op = switch (index % 3) {
                0 => .mul,
                1 => .add,
                else => .xor,
            };
            values[index] = try fb.binary(op, n, constant, .{});
        }
        var acc = values[0];
        for (values[1..]) |value| {
            acc = try fb.binary(.add, acc, value, .{});
        }
        for (0..120) |index| {
            const op: ir.Op = if (index % 2 == 0) .add else .xor;
            acc = try fb.binary(op, acc, n, .{});
        }
        const zero = try fb.constInt(i64_ty, 0);
        const limit = try fb.constInt(i64_ty, 5);
        const loop = try fb.newBlock("loop");
        const body = try fb.newBlock("body");
        const exit = try fb.newBlock("exit");
        const pi = try loop.addParam(i64_ty, "i");
        const pacc = try loop.addParam(i64_ty, "acc");
        const plim = try loop.addParam(i64_ty, "lim");
        const result = try exit.addParam(i64_ty, "result");
        _ = try fb.brArgs(loop, &.{ zero, acc, limit });
        fb.at(loop);
        const cond = try fb.icmp(.slt, pi, plim);
        _ = try fb.brifArgs(cond, body, &.{}, exit, &.{pacc});
        fb.at(body);
        const one = try fb.constInt(i64_ty, 1);
        const term = try fb.binary(.add, e, pi, .{});
        const next_acc = try fb.binary(.add, pacc, term, .{});
        const next_i = try fb.binary(.add, pi, one, .{});
        _ = try fb.brArgs(loop, &.{ next_i, next_acc, plim });
        fb.at(exit);
        _ = try fb.ret(result);
        try fb.seal(loop);
        try fb.seal(body);
        try fb.seal(exit);
    }

    return mod;
}

fn expectInterpMatchesJit(opt_level: u8) !void {
    var interp_ctx = try ir.Context.init(Gpa);
    defer interp_ctx.deinit();
    const interp_mod = try buildStressModule(&interp_ctx, "ssa_stress_interp");
    var jit_ctx = try ir.Context.init(Gpa);
    defer jit_ctx.deinit();
    const jit_module = try buildStressModule(&jit_ctx, "ssa_stress_jit");

    const i64_ty = try interp_ctx.typeInt(64);
    const i32_ty = try interp_ctx.typeInt(32);
    const f64_ty = try interp_ctx.typeFloat(64);

    const heavy_interp = interp_mod.findFunction("heavy_scalar").?;
    const call_interp = interp_mod.findFunction("call_heavy").?;
    const float_interp = interp_mod.findFunction("float_heavy").?;
    const vec_interp = interp_mod.findFunction("vec_pressure").?;
    const swap_interp = interp_mod.findFunction("swap_loop").?;
    const split_interp = interp_mod.findFunction("split_pressure").?;

    var jit = Jit.init(Gpa);
    defer jit.deinit();
    try jit.addModule(jit_module, .{ .opt_level = opt_level });

    const BinaryInt = *const fn (i64, i64) callconv(.c) i64;
    const heavy_fn = try lookupFunction(BinaryInt, &jit, "heavy_scalar");
    const call_fn = try lookupFunction(BinaryInt, &jit, "call_heavy");
    const split_fn = try lookupFunction(BinaryInt, &jit, "split_pressure");
    const int_inputs = [_][2]i64{ .{ 3, 5 }, .{ 11, 2 }, .{ 0, 7 } };
    for (int_inputs) |input| {
        const args = [_]Result{
            Result.fromInt(i64_ty, input[0]),
            Result.fromInt(i64_ty, input[1]),
        };
        const expected_heavy = try interp.evalFunction(Gpa, heavy_interp, &args);
        try std.testing.expectEqual(
            @as(i64, @bitCast(@as(u64, @truncate(expected_heavy.bits)))),
            heavy_fn(input[0], input[1]),
        );
        const expected_call = try interp.evalFunction(Gpa, call_interp, &args);
        try std.testing.expectEqual(
            @as(i64, @bitCast(@as(u64, @truncate(expected_call.bits)))),
            call_fn(input[0], input[1]),
        );
        const expected_split = try interp.evalFunction(Gpa, split_interp, &args);
        try std.testing.expectEqual(
            @as(i64, @bitCast(@as(u64, @truncate(expected_split.bits)))),
            split_fn(input[0], input[1]),
        );
    }

    const BinaryFloat = *const fn (f64, f64) callconv(.c) f64;
    const float_fn = try lookupFunction(BinaryFloat, &jit, "float_heavy");
    const float_inputs = [_][2]f64{ .{ 1.5, 2.25 }, .{ -3.0, 0.5 }, .{ 4.0, 110.0 } };
    for (float_inputs) |input| {
        const args = [_]Result{
            Result.fromFloat(f64_ty, @bitCast(input[0])),
            Result.fromFloat(f64_ty, @bitCast(input[1])),
        };
        const expected = try interp.evalFunction(Gpa, float_interp, &args);
        const expected_float: f64 = @bitCast(@as(u64, @truncate(expected.bits)));
        try std.testing.expectApproxEqAbs(expected_float, float_fn(input[0], input[1]), 1e-9);
    }

    const UnaryByte = *const fn (i32) callconv(.c) i32;
    const vec_fn = try lookupFunction(UnaryByte, &jit, "vec_pressure");
    for ([_]i32{ 0, 7, -13, 1000 }) |input| {
        const args = [_]Result{Result.fromInt(i32_ty, input)};
        const expected = try interp.evalFunction(Gpa, vec_interp, &args);
        const expected_i32: i32 = @bitCast(@as(u32, @truncate(expected.bits)));
        try std.testing.expectEqual(expected_i32, vec_fn(input));
    }

    const UnaryInt = *const fn (i64) callconv(.c) i64;
    const swap_fn = try lookupFunction(UnaryInt, &jit, "swap_loop");
    for ([_]i64{ 0, 1, 2, 3, 10 }) |input| {
        const args = [_]Result{Result.fromInt(i64_ty, input)};
        const expected = try interp.evalFunction(Gpa, swap_interp, &args);
        try std.testing.expectEqual(
            @as(i64, @bitCast(@as(u64, @truncate(expected.bits)))),
            swap_fn(input),
        );
    }
}

test "x86 ssa allocator stress functions match interpreter at O1 and O2" {
    try expectInterpMatchesJit(1);
    try expectInterpMatchesJit(2);
}

fn countMirConstFloatBits(func: *const mir.Function, bits: u64) usize {
    var count: usize = 0;
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op == .const_float and inst.imm == bits) count += 1;
        }
    }
    return count;
}

fn findConstFloatDst(func: *const mir.Function, bits: u64) ?mir.VReg {
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op == .const_float and inst.imm == bits) return inst.dst;
        }
    }
    return null;
}

test "x86 ssa allocator splits spilled loop values and rematerializes float constants" {
    var ctx = try ir.Context.init(Gpa);
    defer ctx.deinit();
    const module = try buildStressModule(&ctx, "ssa_rewrite_mod");

    var split_arena = std.heap.ArenaAllocator.init(Gpa);
    defer split_arena.deinit();
    const split_allocator = split_arena.allocator();
    const split_ir = module.findFunction("split_pressure").?;
    const split_mir = try mir_lower.lower(
        split_allocator,
        split_ir,
        &mir_config.lower_config,
    );
    try mir_opt.optimize(split_allocator, split_mir, &mir_config.opt_config);
    const split_vregs = split_mir.vregs.len;
    const split_alloc = try mir_regalloc.allocateWithOptions(
        split_allocator,
        split_mir,
        &mir_config.target_config,
        .{ .opt_level = 1 },
    );
    try std.testing.expect(split_mir.vregs.len > split_vregs);
    var found_fresh_gpr = false;
    for (split_mir.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .mov) continue;
            const dst = inst.dst orelse continue;
            if (dst < split_vregs) continue;
            switch (split_alloc.locations[dst]) {
                .gpr => found_fresh_gpr = true,
                else => {},
            }
        }
    }
    try std.testing.expect(found_fresh_gpr);

    var float_o1_arena = std.heap.ArenaAllocator.init(Gpa);
    defer float_o1_arena.deinit();
    const float_o1_allocator = float_o1_arena.allocator();
    const float_ir = module.findFunction("float_heavy").?;
    const float_o1_mir = try mir_lower.lower(
        float_o1_allocator,
        float_ir,
        &mir_config.lower_config,
    );
    try mir_opt.optimize(float_o1_allocator, float_o1_mir, &mir_config.opt_config);
    const half_bits: u64 = @bitCast(@as(f64, 3.5));
    const half_before = countMirConstFloatBits(float_o1_mir, half_bits);
    try std.testing.expectEqual(@as(usize, 1), half_before);
    const half_o1_dst = findConstFloatDst(float_o1_mir, half_bits) orelse return error.MissingSlot;
    const float_o1_alloc = try mir_regalloc.allocateWithOptions(
        float_o1_allocator,
        float_o1_mir,
        &mir_config.target_config,
        .{ .opt_level = 1 },
    );
    try std.testing.expectEqual(@as(usize, 1), countMirConstFloatBits(float_o1_mir, half_bits));
    try std.testing.expectEqual(
        mir_regalloc.Location.slot,
        float_o1_alloc.locations[half_o1_dst],
    );

    var float_o2_arena = std.heap.ArenaAllocator.init(Gpa);
    defer float_o2_arena.deinit();
    const float_o2_allocator = float_o2_arena.allocator();
    const float_o2_mir = try mir_lower.lower(
        float_o2_allocator,
        float_ir,
        &mir_config.lower_config,
    );
    try mir_opt.optimize(float_o2_allocator, float_o2_mir, &mir_config.opt_config);
    const half_o2_dst = findConstFloatDst(float_o2_mir, half_bits) orelse return error.MissingSlot;
    const float_o2_alloc = try mir_regalloc.allocateWithOptions(
        float_o2_allocator,
        float_o2_mir,
        &mir_config.target_config,
        .{ .opt_level = 2 },
    );
    try std.testing.expectEqual(@as(usize, 1), countMirConstFloatBits(float_o2_mir, half_bits));
    try std.testing.expectEqual(
        mir_regalloc.Location.unused,
        float_o2_alloc.locations[half_o2_dst],
    );
    for (float_o2_mir.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .const_float or inst.imm != half_bits) continue;
            const dst = inst.dst orelse return error.MissingSlot;
            try std.testing.expect(float_o2_alloc.locations[dst] != .slot);
        }
    }
}

const loop_after_pressure =
    \\module @entry_pressure {
    \\func @f(%p: ptr, %n: i64) -> i64 {
    \\entry:
    \\  %oa = const.i64 0
    \\  %pa = ptradd %p, %oa
    \\  %a = load.i64 %pa, align 8, volatile
    \\  %ob = const.i64 8
    \\  %pb = ptradd %p, %ob
    \\  %b = load.i64 %pb, align 8, volatile
    \\  %oc = const.i64 16
    \\  %pc = ptradd %p, %oc
    \\  %c = load.i64 %pc, align 8, volatile
    \\  %o0 = const.i64 24
    \\  %p0 = ptradd %p, %o0
    \\  %x0 = load.i64 %p0, align 8, volatile
    \\  %o1 = const.i64 32
    \\  %p1 = ptradd %p, %o1
    \\  %x1 = load.i64 %p1, align 8, volatile
    \\  %o2 = const.i64 40
    \\  %p2 = ptradd %p, %o2
    \\  %x2 = load.i64 %p2, align 8, volatile
    \\  %o3 = const.i64 48
    \\  %p3 = ptradd %p, %o3
    \\  %x3 = load.i64 %p3, align 8, volatile
    \\  %o4 = const.i64 56
    \\  %p4 = ptradd %p, %o4
    \\  %x4 = load.i64 %p4, align 8, volatile
    \\  %o5 = const.i64 64
    \\  %p5 = ptradd %p, %o5
    \\  %x5 = load.i64 %p5, align 8, volatile
    \\  %o6 = const.i64 72
    \\  %p6 = ptradd %p, %o6
    \\  %x6 = load.i64 %p6, align 8, volatile
    \\  %o7 = const.i64 80
    \\  %p7 = ptradd %p, %o7
    \\  %x7 = load.i64 %p7, align 8, volatile
    \\  %o8 = const.i64 88
    \\  %p8 = ptradd %p, %o8
    \\  %x8 = load.i64 %p8, align 8, volatile
    \\  %o9 = const.i64 96
    \\  %p9 = ptradd %p, %o9
    \\  %x9 = load.i64 %p9, align 8, volatile
    \\  %o10 = const.i64 104
    \\  %p10 = ptradd %p, %o10
    \\  %x10 = load.i64 %p10, align 8, volatile
    \\  %o11 = const.i64 112
    \\  %p11 = ptradd %p, %o11
    \\  %x11 = load.i64 %p11, align 8, volatile
    \\  %o12 = const.i64 120
    \\  %p12 = ptradd %p, %o12
    \\  %x12 = load.i64 %p12, align 8, volatile
    \\  %o13 = const.i64 128
    \\  %p13 = ptradd %p, %o13
    \\  %x13 = load.i64 %p13, align 8, volatile
    \\  %o14 = const.i64 136
    \\  %p14 = ptradd %p, %o14
    \\  %x14 = load.i64 %p14, align 8, volatile
    \\  %o15 = const.i64 144
    \\  %p15 = ptradd %p, %o15
    \\  %x15 = load.i64 %p15, align 8, volatile
    \\  %o16 = const.i64 152
    \\  %p16 = ptradd %p, %o16
    \\  %x16 = load.i64 %p16, align 8, volatile
    \\  %o17 = const.i64 160
    \\  %p17 = ptradd %p, %o17
    \\  %x17 = load.i64 %p17, align 8, volatile
    \\  %s1 = xor.i64 %x0, %x17
    \\  %s2 = xor.i64 %s1, %x16
    \\  %s3 = xor.i64 %s2, %x15
    \\  %s4 = xor.i64 %s3, %x14
    \\  %s5 = xor.i64 %s4, %x13
    \\  %s6 = xor.i64 %s5, %x12
    \\  %s7 = xor.i64 %s6, %x11
    \\  %s8 = xor.i64 %s7, %x10
    \\  %s9 = xor.i64 %s8, %x9
    \\  %s10 = xor.i64 %s9, %x8
    \\  %s11 = xor.i64 %s10, %x7
    \\  %s12 = xor.i64 %s11, %x6
    \\  %s13 = xor.i64 %s12, %x5
    \\  %s14 = xor.i64 %s13, %x4
    \\  %s15 = xor.i64 %s14, %x3
    \\  %s16 = xor.i64 %s15, %x2
    \\  %s17 = xor.i64 %s16, %x1
    \\  %zero = const.i64 0
    \\  %runs = icmp.sgt.i64 %n, %zero
    \\  brif %runs, loop(%zero, %s17), done(%s17)
    \\loop(%i: i64, %acc: i64):
    \\  %one = const.i64 1
    \\  %t0 = add.i64 %acc, %a
    \\  %t1 = mul.i64 %t0, %b
    \\  %t2 = add.i64 %t1, %c
    \\  %next = add.i64 %i, %one
    \\  %more = icmp.slt.i64 %next, %n
    \\  brif %more, loop(%next, %t2), done(%t2)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\}
;

fn branchesToItself(block: mir.Block, index: usize) bool {
    return switch (block.insts[block.insts.len - 1].extra) {
        .brif => |info| info.then_edge.target == index or info.else_edge.target == index,
        else => false,
    };
}

test "x86 ssa allocator reloads loop values on a conditional entry edge" {
    var ctx = try ir.Context.init(Gpa);
    defer ctx.deinit();
    const module = try text.parseModule(Gpa, &ctx, loop_after_pressure);
    var arena = std.heap.ArenaAllocator.init(Gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    const func = try mir_lower.lower(allocator, module.findFunction("f").?, &mir_config.lower_config);
    try mir_opt.optimize(allocator, func, &mir_config.opt_config);
    const allocation = try mir_regalloc.allocateWithOptions(
        allocator,
        func,
        &mir_config.target_config,
        .{ .opt_level = 2 },
    );

    var loops: usize = 0;
    for (func.blocks, 0..) |block, index| {
        if (!branchesToItself(block, index)) continue;
        loops += 1;
        for (block.insts) |inst| {
            for (inst.operands) |operand| {
                try std.testing.expect(allocation.locations[operand] != .slot);
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 1), loops);
}
