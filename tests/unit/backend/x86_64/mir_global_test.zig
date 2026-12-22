const std = @import("std");
const ir = @import("../../../../src/ir/ir.zig");
const types = @import("../../../../src/ir/types.zig");
const builder_mod = @import("../../../../src/ir/builder.zig");
const jit_mod = @import("../../../../src/jit/jit.zig");
const mir = @import("../../../../src/mir/mir.zig");
const interp = @import("../../../../src/interp/interp.zig");
const mir_lower = @import("../../../../src/mir/lower.zig");
const mir_regalloc = @import("../../../../src/regalloc/regalloc.zig");
const mir_config = @import("../../../../src/backend/x86_64/mir_config.zig");

const Jit = jit_mod.Jit;
const FunctionBuilder = builder_mod.FunctionBuilder;
const Type = types.Type;

fn lookupFunction(comptime Fn: type, jit: *Jit, name: []const u8) !Fn {
    const raw = jit.lookup(name) orelse return error.TestUnexpectedResult;
    return @ptrCast(@alignCast(raw));
}

fn locationIsGpr(location: mir_regalloc.Location) bool {
    return switch (location) {
        .gpr => true,
        else => false,
    };
}

fn lowerForAlloc(func: *const ir.Function) !struct { arena: std.heap.ArenaAllocator, mir_func: *mir.Function, alloc: mir_regalloc.Alloc } {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    errdefer arena.deinit();
    const allocator = arena.allocator();
    const mir_func = try mir_lower.lower(allocator, func, &mir_config.lower_config);
    const alloc = try mir_regalloc.allocate(allocator, mir_func, &mir_config.target_config);
    return .{
        .arena = arena,
        .mir_func = mir_func,
        .alloc = alloc,
    };
}

test "mir global allocator keeps loop block params in registers" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("global_loop_mod");
    const i64_ty = try ctx.typeInt(64);

    const sum_params = [_]*const Type{i64_ty};
    const sum_loop = try mod.createFunction("sum_loop", .c, &sum_params, i64_ty);
    {
        var fb = try FunctionBuilder.init(sum_loop);
        const limit_var = try fb.paramVar(0, "n");
        const limit = try fb.use(limit_var);
        const zero = try fb.constInt(i64_ty, 0);
        const one = try fb.constInt(i64_ty, 1);
        const loop = try fb.newBlock("loop");
        const exit = try fb.newBlock("exit");
        const sum = try loop.addParam(i64_ty, "sum");
        const index = try loop.addParam(i64_ty, "i");
        const lim_param = try loop.addParam(i64_ty, "lim");
        const result = try exit.addParam(i64_ty, "result");
        _ = try fb.brArgs(loop, &.{ zero, one, limit });
        fb.at(loop);
        const one_body = try fb.constInt(i64_ty, 1);
        const next_sum = try fb.binary(.add, sum, index, .{});
        const next_index = try fb.binary(.add, index, one_body, .{});
        const cond = try fb.icmp(.sle, index, lim_param);
        _ = try fb.brifArgs(cond, loop, &.{ next_sum, next_index, lim_param }, exit, &.{sum});
        fb.at(exit);
        _ = try fb.ret(result);
        try fb.seal(loop);
        try fb.seal(exit);
    }

    const lowered = try lowerForAlloc(sum_loop);
    defer lowered.arena.deinit();
    var found_loop = false;
    for (lowered.mir_func.blocks) |block| {
        if (block.params.len != 3) continue;
        found_loop = true;
        for (block.params) |param| {
            try std.testing.expect(locationIsGpr(lowered.alloc.locations[param]));
        }
    }
    try std.testing.expect(found_loop);

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});
    const UnaryFn = *const fn (i64) callconv(.c) i64;
    const sum_fn = try lookupFunction(UnaryFn, &jit, "sum_loop");
    try std.testing.expectEqual(@as(i64, 55), sum_fn(10));
    try std.testing.expectEqual(@as(i64, 0), sum_fn(0));
    try std.testing.expectEqual(@as(i64, 5050), sum_fn(100));
}

test "mir global allocation handles diamond joins, nested loops, and edge cycles" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("global_cfg_mod");
    const i64_ty = try ctx.typeInt(64);

    const diamond_params = [_]*const Type{ i64_ty, i64_ty, i64_ty };
    const diamond = try mod.createFunction("diamond", .c, &diamond_params, i64_ty);
    {
        var fb = try FunctionBuilder.init(diamond);
        const a = try fb.use(try fb.paramVar(0, "a"));
        const b = try fb.use(try fb.paramVar(1, "b"));
        const c = try fb.use(try fb.paramVar(2, "c"));
        const cond = try fb.icmp(.slt, a, b);
        const cross = try fb.binary(.add, a, c, .{});
        const left = try fb.newBlock("left");
        const right = try fb.newBlock("right");
        const join = try fb.newBlock("join");
        const lx = try left.addParam(i64_ty, "lx");
        const rx = try right.addParam(i64_ty, "rx");
        const jv = try join.addParam(i64_ty, "jv");
        const jk = try join.addParam(i64_ty, "jk");
        _ = try fb.brifArgs(cond, left, &.{a}, right, &.{b});
        fb.at(left);
        const lt = try fb.binary(.add, lx, cross, .{});
        _ = try fb.brArgs(join, &.{ lt, lx });
        fb.at(right);
        const rt = try fb.binary(.sub, rx, cross, .{});
        _ = try fb.brArgs(join, &.{ rt, rx });
        fb.at(join);
        const result = try fb.binary(.add, jv, jk, .{});
        _ = try fb.ret(result);
        try fb.seal(left);
        try fb.seal(right);
        try fb.seal(join);
    }

    const nested_params = [_]*const Type{i64_ty};
    const nested = try mod.createFunction("nested", .c, &nested_params, i64_ty);
    {
        var fb = try FunctionBuilder.init(nested);
        const n = try fb.use(try fb.paramVar(0, "n"));
        const zero = try fb.constInt(i64_ty, 0);
        const one = try fb.constInt(i64_ty, 1);
        const outer = try fb.newBlock("outer");
        const inner = try fb.newBlock("inner");
        const after = try fb.newBlock("after");
        const exit = try fb.newBlock("exit");
        const oi = try outer.addParam(i64_ty, "oi");
        const oacc = try outer.addParam(i64_ty, "oacc");
        const ij = try inner.addParam(i64_ty, "ij");
        const iacc = try inner.addParam(i64_ty, "iacc");
        const new_acc = try after.addParam(i64_ty, "new_acc");
        const result = try exit.addParam(i64_ty, "result");
        _ = try fb.brArgs(outer, &.{ zero, zero });
        fb.at(outer);
        const outer_cond = try fb.icmp(.slt, oi, n);
        _ = try fb.brifArgs(outer_cond, inner, &.{ zero, oacc }, exit, &.{oacc});
        fb.at(inner);
        const inner_cond = try fb.icmp(.slt, ij, n);
        const next_inner = try fb.binary(.add, iacc, oi, .{});
        const next_j = try fb.binary(.add, ij, one, .{});
        _ = try fb.brifArgs(inner_cond, inner, &.{ next_j, next_inner }, after, &.{iacc});
        fb.at(after);
        const next_i = try fb.binary(.add, oi, one, .{});
        _ = try fb.brArgs(outer, &.{ next_i, new_acc });
        fb.at(exit);
        _ = try fb.ret(result);
        try fb.seal(outer);
        try fb.seal(inner);
        try fb.seal(after);
        try fb.seal(exit);
    }

    const rotate_params = [_]*const Type{i64_ty};
    const rotate = try mod.createFunction("rotate", .c, &rotate_params, i64_ty);
    {
        var fb = try FunctionBuilder.init(rotate);
        const n = try fb.use(try fb.paramVar(0, "n"));
        const one_e = try fb.constInt(i64_ty, 1);
        const two_e = try fb.constInt(i64_ty, 2);
        const three_e = try fb.constInt(i64_ty, 3);
        const loop = try fb.newBlock("loop");
        const exit = try fb.newBlock("exit");
        const a = try loop.addParam(i64_ty, "a");
        const b = try loop.addParam(i64_ty, "b");
        const c = try loop.addParam(i64_ty, "c");
        const n_param = try loop.addParam(i64_ty, "n");
        const result = try exit.addParam(i64_ty, "result");
        _ = try fb.brArgs(loop, &.{ one_e, two_e, three_e, n });
        fb.at(loop);
        const zero = try fb.constInt(i64_ty, 0);
        const one = try fb.constInt(i64_ty, 1);
        const cond = try fb.icmp(.sgt, n_param, zero);
        const next_n = try fb.binary(.sub, n_param, one, .{});
        _ = try fb.brifArgs(cond, loop, &.{ b, c, a, next_n }, exit, &.{a});
        fb.at(exit);
        _ = try fb.ret(result);
        try fb.seal(loop);
        try fb.seal(exit);
    }

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const DiamondFn = *const fn (i64, i64, i64) callconv(.c) i64;
    const diamond_fn = try lookupFunction(DiamondFn, &jit, "diamond");
    try std.testing.expectEqual(@as(i64, 11), diamond_fn(3, 7, 2));
    try std.testing.expectEqual(@as(i64, -6), diamond_fn(8, 2, 2));

    const UnaryFn = *const fn (i64) callconv(.c) i64;
    const nested_fn = try lookupFunction(UnaryFn, &jit, "nested");
    try std.testing.expectEqual(@as(i64, 24), nested_fn(4));
    try std.testing.expectEqual(@as(i64, 0), nested_fn(0));

    const rotate_fn = try lookupFunction(UnaryFn, &jit, "rotate");
    try std.testing.expectEqual(@as(i64, 1), rotate_fn(0));
    try std.testing.expectEqual(@as(i64, 2), rotate_fn(1));
    try std.testing.expectEqual(@as(i64, 3), rotate_fn(2));
    try std.testing.expectEqual(@as(i64, 2), rotate_fn(4));
    try std.testing.expectEqual(@as(i64, 3), rotate_fn(5));
}

test "mir global allocation spills across blocks and preserves calls" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("global_spill_mod");
    const i64_ty = try ctx.typeInt(64);

    const mix_params = [_]*const Type{ i64_ty, i64_ty, i64_ty };
    const mix = try mod.createFunction("mix", .c, &mix_params, i64_ty);
    {
        var fb = try FunctionBuilder.init(mix);
        const p = try fb.use(try fb.paramVar(0, "p"));
        const q = try fb.use(try fb.paramVar(1, "q"));
        const r = try fb.use(try fb.paramVar(2, "r"));
        const c3 = try fb.constInt(i64_ty, 3);
        const c5 = try fb.constInt(i64_ty, 5);
        const c7 = try fb.constInt(i64_ty, 7);
        const t0 = try fb.binary(.mul, p, c3, .{});
        const t1 = try fb.binary(.mul, q, c5, .{});
        const t2 = try fb.binary(.mul, r, c7, .{});
        const s0 = try fb.binary(.add, t0, t1, .{});
        const s1 = try fb.binary(.add, s0, t2, .{});
        _ = try fb.ret(s1);
    }

    const call_params = [_]*const Type{ i64_ty, i64_ty, i64_ty, i64_ty, i64_ty, i64_ty };
    const pressure_call = try mod.createFunction("pressure_call", .c, &call_params, i64_ty);
    {
        var fb = try FunctionBuilder.init(pressure_call);
        const a = try fb.use(try fb.paramVar(0, "a"));
        const b = try fb.use(try fb.paramVar(1, "b"));
        const c = try fb.use(try fb.paramVar(2, "c"));
        const d = try fb.use(try fb.paramVar(3, "d"));
        const e = try fb.use(try fb.paramVar(4, "e"));
        const f = try fb.use(try fb.paramVar(5, "f"));
        const v0 = try fb.binary(.add, a, b, .{});
        const v1 = try fb.binary(.sub, c, d, .{});
        const v2 = try fb.binary(.xor, e, f, .{});
        const v3 = try fb.binary(.mul, a, c, .{});
        const v4 = try fb.binary(.add, b, d, .{});
        const v5 = try fb.binary(.sub, e, a, .{});
        const v6 = try fb.binary(.xor, f, b, .{});
        const v7 = try fb.binary(.mul, c, e, .{});
        const v8 = try fb.binary(.add, d, f, .{});
        const v9 = try fb.binary(.sub, a, e, .{});
        const cond = try fb.icmp(.slt, a, b);
        const left = try fb.newBlock("left");
        const right = try fb.newBlock("right");
        const join = try fb.newBlock("join");
        const jr = try join.addParam(i64_ty, "jr");
        const jx = try join.addParam(i64_ty, "jx");
        const jy = try join.addParam(i64_ty, "jy");
        _ = try fb.brif(cond, left, right);
        fb.at(left);
        const lres = try fb.call(.{ .function = mix }, &.{ v0, v1, v2 }, i64_ty, .c);
        _ = try fb.brArgs(join, &.{ lres, v3, v4 });
        fb.at(right);
        const rres = try fb.call(.{ .function = mix }, &.{ v5, v6, v7 }, i64_ty, .c);
        _ = try fb.brArgs(join, &.{ rres, v8, v9 });
        fb.at(join);
        const s0 = try fb.binary(.add, jr, jx, .{});
        const s1 = try fb.binary(.add, s0, jy, .{});
        _ = try fb.ret(s1);
        try fb.seal(left);
        try fb.seal(right);
        try fb.seal(join);
    }

    const lowered = try lowerForAlloc(pressure_call);
    defer lowered.arena.deinit();
    var callee_saved_used = false;
    for (lowered.alloc.callee_used) |used| {
        if (used) callee_saved_used = true;
    }
    try std.testing.expect(callee_saved_used);

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const PressureFn = *const fn (i64, i64, i64, i64, i64, i64) callconv(.c) i64;
    const pressure_fn = try lookupFunction(PressureFn, &jit, "pressure_call");
    try std.testing.expectEqual(@as(i64, 568), pressure_fn(10, 20, 30, 5, 7, 3));
    try std.testing.expectEqual(@as(i64, 134), pressure_fn(40, 10, 3, 5, 7, 3));
    try std.testing.expectEqual(@as(i64, 134), pressure_fn(40, 10, 3, 5, 7, 3));
}

test "mir global allocation handles narrow widths, conversions, selects, and float loops" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("global_width_mod");
    const i64_ty = try ctx.typeInt(64);
    const i32_ty = try ctx.typeInt(32);
    const i16_ty = try ctx.typeInt(16);
    const i8_ty = try ctx.typeInt(8);
    const f64_ty = try ctx.typeFloat(64);

    const width_params = [_]*const Type{ i64_ty, i64_ty };
    const width_ops = try mod.createFunction("width_ops", .c, &width_params, i64_ty);
    {
        var fb = try FunctionBuilder.init(width_ops);
        const a = try fb.use(try fb.paramVar(0, "a"));
        const b = try fb.use(try fb.paramVar(1, "b"));
        const a8 = try fb.convert(.trunc, a, i8_ty);
        const a_sext = try fb.convert(.sext, a8, i64_ty);
        const b16 = try fb.convert(.trunc, b, i16_ty);
        const b_zext = try fb.convert(.zext, b16, i64_ty);
        const a32 = try fb.convert(.trunc, a, i32_ty);
        const b32 = try fb.convert(.trunc, b, i32_ty);
        const cond = try fb.icmp(.ult, a32, b32);
        const picked = try fb.select(cond, a_sext, b_zext);
        const total = try fb.binary(.add, picked, a, .{});
        _ = try fb.ret(total);
    }

    const dot = try mod.createFunction("dot4", .c, &.{}, f64_ty);
    {
        var fb = try FunctionBuilder.init(dot);
        const count = try fb.constInt(i64_ty, 4);
        const buf_a = try fb.alloca(f64_ty, count, 8);
        const buf_b = try fb.alloca(f64_ty, count, 8);
        const offsets = [_]i64{ 0, 8, 16, 24 };
        const values_a = [_]f64{ 1.5, 2.5, 3.0, 4.0 };
        const values_b = [_]f64{ 0.5, 1.0, 2.0, 0.25 };
        for (offsets, 0..) |offset, i| {
            const off = try fb.constInt(i64_ty, offset);
            const pa = try fb.ptradd(buf_a, off, false);
            const va = try fb.constFloat(f64_ty, @bitCast(values_a[i]));
            _ = try fb.store(pa, va, .{ .alignment = 8 });
            const pb = try fb.ptradd(buf_b, off, false);
            const vb = try fb.constFloat(f64_ty, @bitCast(values_b[i]));
            _ = try fb.store(pb, vb, .{ .alignment = 8 });
        }
        const zero_i = try fb.constInt(i64_ty, 0);
        const zero_f = try fb.constFloat(f64_ty, @bitCast(@as(f64, 0.0)));
        const loop = try fb.newBlock("loop");
        const exit = try fb.newBlock("exit");
        const index = try loop.addParam(i64_ty, "index");
        const acc = try loop.addParam(f64_ty, "acc");
        const result = try exit.addParam(f64_ty, "result");
        _ = try fb.brArgs(loop, &.{ zero_i, zero_f });
        fb.at(loop);
        const four = try fb.constInt(i64_ty, 4);
        const one = try fb.constInt(i64_ty, 1);
        const three = try fb.constInt(i64_ty, 3);
        const cond = try fb.icmp(.slt, index, four);
        const byte_offset = try fb.binary(.shl, index, three, .{});
        const pa = try fb.ptradd(buf_a, byte_offset, false);
        const pb = try fb.ptradd(buf_b, byte_offset, false);
        const av = try fb.load(f64_ty, pa, .{ .alignment = 8 });
        const bv = try fb.load(f64_ty, pb, .{ .alignment = 8 });
        const prod = try fb.binary(.fmul, av, bv, .{});
        const next_acc = try fb.binary(.fadd, acc, prod, .{});
        const next_index = try fb.binary(.add, index, one, .{});
        _ = try fb.brifArgs(cond, loop, &.{ next_index, next_acc }, exit, &.{next_acc});
        fb.at(exit);
        _ = try fb.ret(result);
        try fb.seal(loop);
        try fb.seal(exit);
    }

    const lowered = try lowerForAlloc(dot);
    defer lowered.arena.deinit();
    var found_loop = false;
    for (lowered.mir_func.blocks) |block| {
        if (block.params.len != 2) continue;
        found_loop = true;
        for (block.params) |param| {
            const location = lowered.alloc.locations[param];
            switch (lowered.mir_func.vregs[param].ty.kind) {
                .float => try std.testing.expect(location == .fpr),
                .int => try std.testing.expect(locationIsGpr(location)),
                else => return error.TestUnexpectedResult,
            }
        }
    }
    try std.testing.expect(found_loop);

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const WidthFn = *const fn (i64, i64) callconv(.c) i64;
    const width_fn = try lookupFunction(WidthFn, &jit, "width_ops");
    const cases = [_][2]i64{
        .{ 0x1FF, 0x8001 },
        .{ 300, 0x1234 },
        .{ 100000, 5 },
        .{ -1, 77 },
    };
    for (cases) |case| {
        const interpreted = try interp.evalFunction(std.testing.allocator, width_ops, &.{
            .{ .ty = i64_ty, .bits = @as(u64, @bitCast(case[0])) },
            .{ .ty = i64_ty, .bits = @as(u64, @bitCast(case[1])) },
        });
        const compiled = width_fn(case[0], case[1]);
        try std.testing.expectEqual(@as(i64, @bitCast(@as(u64, @truncate(interpreted.bits)))), compiled);
    }

    const DotFn = *const fn () callconv(.c) f64;
    const dot_fn = try lookupFunction(DotFn, &jit, "dot4");
    try std.testing.expectApproxEqAbs(@as(f64, 10.25), dot_fn(), 1e-9);
}

test "mir global allocation resolves spilled block param cycles" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("global_cycle_mod");
    const i64_ty = try ctx.typeInt(64);

    const params = [_]*const Type{i64_ty};
    const slot_cycle = try mod.createFunction("slot_cycle", .c, &params, i64_ty);
    {
        var fb = try FunctionBuilder.init(slot_cycle);
        const n = try fb.use(try fb.paramVar(0, "n"));
        const loop = try fb.newBlock("loop");
        const exit = try fb.newBlock("exit");
        var init_values: [9]*ir.Value = undefined;
        for (0..9) |i| {
            init_values[i] = try fb.constInt(i64_ty, @intCast(i));
        }
        var loop_params: [9]*ir.Value = undefined;
        for (0..9) |i| {
            loop_params[i] = try loop.addParam(i64_ty, "p");
        }
        const n_param = try loop.addParam(i64_ty, "n");
        const result = try exit.addParam(i64_ty, "result");
        var entry_args: [10]*ir.Value = undefined;
        for (0..9) |i| {
            entry_args[i] = init_values[i];
        }
        entry_args[9] = n;
        _ = try fb.brArgs(loop, entry_args[0..]);
        fb.at(loop);
        const zero = try fb.constInt(i64_ty, 0);
        const one = try fb.constInt(i64_ty, 1);
        const cond = try fb.icmp(.sgt, n_param, zero);
        const next_n = try fb.binary(.sub, n_param, one, .{});
        var next_args: [10]*ir.Value = undefined;
        next_args[0] = loop_params[1];
        next_args[1] = loop_params[2];
        next_args[2] = loop_params[3];
        next_args[3] = loop_params[4];
        next_args[4] = loop_params[5];
        next_args[5] = loop_params[6];
        next_args[6] = loop_params[7];
        next_args[7] = loop_params[8];
        next_args[8] = loop_params[0];
        next_args[9] = next_n;
        _ = try fb.brifArgs(cond, loop, next_args[0..], exit, &.{loop_params[0]});
        fb.at(exit);
        _ = try fb.ret(result);
        try fb.seal(loop);
        try fb.seal(exit);
    }

    const lowered = try lowerForAlloc(slot_cycle);
    defer lowered.arena.deinit();
    var found_loop = false;
    var loop_gpr = false;
    var loop_slot = false;
    for (lowered.mir_func.blocks) |block| {
        if (block.params.len != 10) continue;
        found_loop = true;
        for (block.params) |param| {
            switch (lowered.alloc.locations[param]) {
                .gpr => loop_gpr = true,
                .slot => loop_slot = true,
                .fpr, .unused => return error.TestUnexpectedResult,
            }
        }
    }
    try std.testing.expect(found_loop);
    try std.testing.expect(loop_gpr);
    try std.testing.expect(loop_slot);

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});
    const UnaryFn = *const fn (i64) callconv(.c) i64;
    const cycle_fn = try lookupFunction(UnaryFn, &jit, "slot_cycle");
    try std.testing.expectEqual(@as(i64, 0), cycle_fn(0));
    try std.testing.expectEqual(@as(i64, 1), cycle_fn(1));
    try std.testing.expectEqual(@as(i64, 8), cycle_fn(8));
    try std.testing.expectEqual(@as(i64, 0), cycle_fn(9));
    try std.testing.expectEqual(@as(i64, 1), cycle_fn(10));
}
