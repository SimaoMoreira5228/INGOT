const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const types = @import("../../../../src/ir/types.zig");
const builder_mod = @import("../../../../src/ir/builder.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");
const interp = @import("../../../../src/interp/mod.zig");
const mir = @import("../../../../src/mir/mod.zig");
const mir_lower = @import("../../../../src/mir/lower/mod.zig");
const mir_opt = @import("../../../../src/mir/opt/mod.zig");
const mir_regalloc = @import("../../../../src/regalloc/mod.zig");
const mir_frame = @import("../../../../src/mir/frame/layout.zig");
const mir_config = @import("../../../../src/backend/x86_64/mir/config.zig");

const Jit = jit_mod.Jit;
const FunctionBuilder = builder_mod.FunctionBuilder;
const Type = types.Type;

fn lookupFunction(comptime Fn: type, jit: *Jit, name: []const u8) !Fn {
    const raw = jit.lookup(name) orelse return error.TestUnexpectedResult;
    return @ptrCast(@alignCast(raw));
}

const Lowered = struct {
    arena: std.heap.ArenaAllocator,
    mir_func: *mir.Function,
    alloc: mir_regalloc.Alloc,
};

fn lowerOptimized(func: *const ir.Function) !Lowered {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    errdefer arena.deinit();
    const allocator = arena.allocator();
    const mir_func = try mir_lower.lower(allocator, func, &mir_config.lower_config);
    try mir_opt.optimize(allocator, mir_func, &mir_config.opt_config);
    const alloc = try mir_regalloc.allocate(allocator, mir_func, &mir_config.target_config);
    return .{
        .arena = arena,
        .mir_func = mir_func,
        .alloc = alloc,
    };
}

fn locationEql(a: mir_regalloc.Location, b: mir_regalloc.Location) bool {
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

fn countOp(func: *const mir.Function, op: mir.Op) usize {
    var count: usize = 0;
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op == op) count += 1;
        }
    }
    return count;
}

fn expectUnaryMatchesInterp(jit_fn: anytype, func: *ir.Function, ty: *const Type, inputs: []const i64) !void {
    for (inputs) |input| {
        const expected = try interp.evalFunction(std.testing.allocator, func, &.{
            .{ .ty = ty, .bits = @as(u64, @bitCast(input)) },
        });
        const got = jit_fn(input);
        try std.testing.expectEqual(@as(u64, @truncate(expected.bits)), @as(u64, @bitCast(got)));
    }
}

test "mir coalesces loop-carried integer and float params" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("mir_coalesce_loop_mod");
    const i64_ty = try ctx.typeInt(64);
    const f64_ty = try ctx.typeFloat(64);

    const params = [_]*const Type{i64_ty};
    const sum_loop = try mod.createFunction("sum_loop", .c, &params, i64_ty);
    {
        var fb = try FunctionBuilder.init(sum_loop);
        const limit = try fb.use(try fb.paramVar(0, "n"));
        const zero = try fb.constInt(i64_ty, 0);
        const one = try fb.constInt(i64_ty, 1);
        const loop = try fb.newBlock("loop");
        const body = try fb.newBlock("body");
        const exit = try fb.newBlock("exit");
        const sum = try loop.addParam(i64_ty, "sum");
        const index = try loop.addParam(i64_ty, "index");
        const lim_param = try loop.addParam(i64_ty, "lim");
        const result = try exit.addParam(i64_ty, "result");
        _ = try fb.brArgs(loop, &.{ zero, one, limit });
        fb.at(loop);
        const cond = try fb.icmp(.sle, index, lim_param);
        _ = try fb.brifArgs(cond, body, &.{}, exit, &.{sum});
        fb.at(body);
        const next_sum = try fb.binary(.add, sum, index, .{});
        const next_index = try fb.binary(.add, index, one, .{});
        _ = try fb.brArgs(loop, &.{ next_sum, next_index, lim_param });
        fb.at(exit);
        _ = try fb.ret(result);
        try fb.seal(loop);
        try fb.seal(body);
        try fb.seal(exit);
    }

    const lowered_sum = try lowerOptimized(sum_loop);
    defer lowered_sum.arena.deinit();
    var sum_found = false;
    for (lowered_sum.mir_func.blocks, 0..) |block, block_index| {
        if (block.params.len != 3) continue;
        sum_found = true;
        for (lowered_sum.mir_func.blocks) |pred| {
            if (pred.insts.len == 0) continue;
            const term = pred.insts[pred.insts.len - 1];
            const edge = switch (term.op) {
                .br => switch (term.extra) {
                    .edge => |e| e,
                    else => continue,
                },
                .brif => switch (term.extra) {
                    .brif => |b| if (b.then_edge.target == block_index) b.then_edge else if (b.else_edge.target == block_index) b.else_edge else continue,
                    else => continue,
                },
                else => continue,
            };
            if (edge.target != block_index or edge.args.len != 3) continue;
            if (edge.args[0] == block.params[0]) continue;
            for (edge.args, 0..) |arg, i| {
                const param = block.params[i];
                const param_loc = lowered_sum.alloc.locations[param];
                const arg_loc = lowered_sum.alloc.locations[arg];
                try std.testing.expect(locationEql(param_loc, arg_loc));
            }
        }
    }
    try std.testing.expect(sum_found);

    const float_params = [_]*const Type{i64_ty};
    const float_loop = try mod.createFunction("float_loop", .c, &float_params, f64_ty);
    {
        var fb = try FunctionBuilder.init(float_loop);
        const n = try fb.use(try fb.paramVar(0, "n"));
        const zero_i = try fb.constInt(i64_ty, 0);
        const one = try fb.constInt(i64_ty, 1);
        const zero_f = try fb.constFloat(f64_ty, @bitCast(@as(f64, 0.0)));
        const step = try fb.constFloat(f64_ty, @bitCast(@as(f64, 0.5)));
        const loop = try fb.newBlock("loop");
        const body = try fb.newBlock("body");
        const exit = try fb.newBlock("exit");
        const index = try loop.addParam(i64_ty, "index");
        const acc = try loop.addParam(f64_ty, "acc");
        const lim = try loop.addParam(i64_ty, "lim");
        const result = try exit.addParam(f64_ty, "result");
        _ = try fb.brArgs(loop, &.{ zero_i, zero_f, n });
        fb.at(loop);
        const cond = try fb.icmp(.slt, index, lim);
        _ = try fb.brifArgs(cond, body, &.{}, exit, &.{acc});
        fb.at(body);
        const next_acc = try fb.binary(.fadd, acc, step, .{});
        const next_index = try fb.binary(.add, index, one, .{});
        _ = try fb.brArgs(loop, &.{ next_index, next_acc, lim });
        fb.at(exit);
        _ = try fb.ret(result);
        try fb.seal(loop);
        try fb.seal(body);
        try fb.seal(exit);
    }

    const lowered_float = try lowerOptimized(float_loop);
    defer lowered_float.arena.deinit();
    var float_found = false;
    for (lowered_float.mir_func.blocks, 0..) |block, block_index| {
        if (block.params.len != 3) continue;
        float_found = true;
        for (lowered_float.mir_func.blocks) |pred| {
            if (pred.insts.len == 0) continue;
            const term = pred.insts[pred.insts.len - 1];
            const edge = switch (term.op) {
                .br => switch (term.extra) {
                    .edge => |e| e,
                    else => continue,
                },
                .brif => switch (term.extra) {
                    .brif => |b| if (b.then_edge.target == block_index) b.then_edge else if (b.else_edge.target == block_index) b.else_edge else continue,
                    else => continue,
                },
                else => continue,
            };
            if (edge.target != block_index or edge.args.len != 3) continue;
            if (edge.args[0] == block.params[0]) continue;
            for (edge.args, 0..) |arg, i| {
                const param = block.params[i];
                const param_loc = lowered_float.alloc.locations[param];
                const arg_loc = lowered_float.alloc.locations[arg];
                try std.testing.expect(locationEql(param_loc, arg_loc));
                if (lowered_float.mir_func.vregs[param].ty.isFloat()) {
                    try std.testing.expect(param_loc == .fpr);
                } else {
                    try std.testing.expect(param_loc == .gpr);
                }
            }
        }
    }
    try std.testing.expect(float_found);

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const UnaryFn = *const fn (i64) callconv(.c) i64;
    const sum_fn = try lookupFunction(UnaryFn, &jit, "sum_loop");
    try expectUnaryMatchesInterp(sum_fn, sum_loop, i64_ty, &.{ 0, 1, 10, 100 });

    const FloatFn = *const fn (i64) callconv(.c) f64;
    const float_fn = try lookupFunction(FloatFn, &jit, "float_loop");
    for ([_]i64{ 0, 1, 5, 17 }) |n| {
        try std.testing.expectApproxEqAbs(@as(f64, @floatFromInt(n)) * 0.5, float_fn(n), 1e-9);
    }
}

test "mir coalescing preserves swaps, diamonds, and boolean joins" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("mir_coalesce_cfg_mod");
    const i64_ty = try ctx.typeInt(64);
    const i32_ty = try ctx.typeInt(32);

    const swap_params = [_]*const Type{i64_ty};
    const swap = try mod.createFunction("swap_loop", .c, &swap_params, i64_ty);
    {
        var fb = try FunctionBuilder.init(swap);
        const iters = try fb.use(try fb.paramVar(0, "iters"));
        const one = try fb.constInt(i64_ty, 1);
        const two = try fb.constInt(i64_ty, 2);
        const loop = try fb.newBlock("loop");
        const exit = try fb.newBlock("exit");
        const a = try loop.addParam(i64_ty, "a");
        const b = try loop.addParam(i64_ty, "b");
        const n = try loop.addParam(i64_ty, "n");
        const result = try exit.addParam(i64_ty, "result");
        _ = try fb.brArgs(loop, &.{ one, two, iters });
        fb.at(loop);
        const zero = try fb.constInt(i64_ty, 0);
        const cond = try fb.icmp(.sgt, n, zero);
        const next_n = try fb.binary(.sub, n, one, .{});
        _ = try fb.brifArgs(cond, loop, &.{ b, a, next_n }, exit, &.{a});
        fb.at(exit);
        _ = try fb.ret(result);
        try fb.seal(loop);
        try fb.seal(exit);
    }

    const lowered_swap = try lowerOptimized(swap);
    defer lowered_swap.arena.deinit();
    var swap_found = false;
    for (lowered_swap.mir_func.blocks) |block| {
        if (block.params.len != 3) continue;
        swap_found = true;
        const loc_a = lowered_swap.alloc.locations[block.params[0]];
        const loc_b = lowered_swap.alloc.locations[block.params[1]];
        try std.testing.expect(!locationEql(loc_a, loc_b));
    }
    try std.testing.expect(swap_found);

    const choose_params = [_]*const Type{ i64_ty, i64_ty, i64_ty };
    const choose = try mod.createFunction("choose", .c, &choose_params, i64_ty);
    {
        var fb = try FunctionBuilder.init(choose);
        const flag = try fb.use(try fb.paramVar(0, "flag"));
        const x = try fb.use(try fb.paramVar(1, "x"));
        const y = try fb.use(try fb.paramVar(2, "y"));
        const zero = try fb.constInt(i64_ty, 0);
        const one = try fb.constInt(i64_ty, 1);
        const cond = try fb.icmp(.ne, flag, zero);
        const then_block = try fb.newBlock("then");
        const else_block = try fb.newBlock("else");
        const join = try fb.newBlock("join");
        const result = try join.addParam(i64_ty, "result");
        _ = try fb.brifArgs(cond, then_block, &.{}, else_block, &.{});
        fb.at(then_block);
        _ = try fb.brArgs(join, &.{try fb.binary(.add, x, one, .{})});
        fb.at(else_block);
        _ = try fb.brArgs(join, &.{try fb.binary(.sub, y, one, .{})});
        fb.at(join);
        _ = try fb.ret(result);
        try fb.seal(then_block);
        try fb.seal(else_block);
        try fb.seal(join);
    }

    const lowered_choose = try lowerOptimized(choose);
    defer lowered_choose.arena.deinit();
    try std.testing.expect(countOp(lowered_choose.mir_func, .select) >= 1);

    const short_params = [_]*const Type{ i64_ty, i64_ty };
    const short_and = try mod.createFunction("short_and", .c, &short_params, i64_ty);
    {
        var fb = try FunctionBuilder.init(short_and);
        const a = try fb.use(try fb.paramVar(0, "a"));
        const b = try fb.use(try fb.paramVar(1, "b"));
        const zero_i64 = try fb.constInt(i64_ty, 0);
        const zero_i32 = try fb.constInt(i32_ty, 0);
        const one_i64 = try fb.constInt(i64_ty, 1);
        const cond_a = try fb.icmp(.sgt, a, zero_i64);
        const check = try fb.newBlock("check");
        const join = try fb.newBlock("join");
        const then_block = try fb.newBlock("then");
        const else_block = try fb.newBlock("else");
        const joined = try join.addParam(i32_ty, "joined");
        _ = try fb.brifArgs(cond_a, check, &.{}, join, &.{zero_i32});
        fb.at(check);
        const cond_b = try fb.icmp(.sgt, b, zero_i64);
        const bool_i32 = try fb.convert(.zext, cond_b, i32_ty);
        _ = try fb.brArgs(join, &.{bool_i32});
        fb.at(join);
        const cond_join = try fb.icmp(.ne, joined, zero_i32);
        _ = try fb.brif(cond_join, then_block, else_block);
        fb.at(then_block);
        _ = try fb.ret(one_i64);
        fb.at(else_block);
        _ = try fb.ret(zero_i64);
        try fb.seal(check);
        try fb.seal(join);
        try fb.seal(then_block);
        try fb.seal(else_block);
    }

    const lowered_short = try lowerOptimized(short_and);
    defer lowered_short.arena.deinit();
    try std.testing.expect(countOp(lowered_short.mir_func, .zext) == 0);

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const UnaryFn = *const fn (i64) callconv(.c) i64;
    const swap_fn = try lookupFunction(UnaryFn, &jit, "swap_loop");
    try expectUnaryMatchesInterp(swap_fn, swap, i64_ty, &.{ 0, 1, 2, 3, 10 });

    const ChooseFn = *const fn (i64, i64, i64) callconv(.c) i64;
    const choose_fn = try lookupFunction(ChooseFn, &jit, "choose");
    const choose_cases = [_][3]i64{
        .{ 1, 10, 20 },
        .{ 0, 10, 20 },
        .{ 7, -3, 5 },
        .{ 0, -3, 5 },
    };
    for (choose_cases) |case| {
        const expected = try interp.evalFunction(std.testing.allocator, choose, &.{
            .{ .ty = i64_ty, .bits = @as(u64, @bitCast(case[0])) },
            .{ .ty = i64_ty, .bits = @as(u64, @bitCast(case[1])) },
            .{ .ty = i64_ty, .bits = @as(u64, @bitCast(case[2])) },
        });
        try std.testing.expectEqual(@as(u64, @truncate(expected.bits)), @as(u64, @bitCast(choose_fn(case[0], case[1], case[2]))));
    }

    const ShortFn = *const fn (i64, i64) callconv(.c) i64;
    const short_fn = try lookupFunction(ShortFn, &jit, "short_and");
    const short_cases = [_][2]i64{
        .{ 1, 1 },
        .{ 1, 0 },
        .{ 0, 1 },
        .{ 0, 0 },
        .{ -1, 5 },
    };
    for (short_cases) |case| {
        const expected = try interp.evalFunction(std.testing.allocator, short_and, &.{
            .{ .ty = i64_ty, .bits = @as(u64, @bitCast(case[0])) },
            .{ .ty = i64_ty, .bits = @as(u64, @bitCast(case[1])) },
        });
        try std.testing.expectEqual(@as(u64, @truncate(expected.bits)), @as(u64, @bitCast(short_fn(case[0], case[1]))));
    }
}

test "mir prologue uses rsp frame slots and aligns calls" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("mir_prologue_mod");
    const i64_ty = try ctx.typeInt(64);

    const id = try mod.createFunction("id", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(id);
        const x = try fb.paramVar(0, "x");
        _ = try fb.ret(try fb.use(x));
    }

    const inc = try mod.createFunction("inc", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(inc);
        const x = try fb.paramVar(0, "x");
        const one = try fb.constInt(i64_ty, 1);
        _ = try fb.ret(try fb.binary(.add, try fb.use(x), one, .{}));
    }

    const with_call = try mod.createFunction("with_call", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(with_call);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const a = try fb.call(.{ .function = inc }, &.{x}, i64_ty, .c);
        const b = try fb.call(.{ .function = inc }, &.{x}, i64_ty, .c);
        _ = try fb.ret(try fb.binary(.add, a, b, .{}));
    }

    const with_alloca = try mod.createFunction("with_alloca", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(with_alloca);
        const n = try fb.use(try fb.paramVar(0, "n"));
        const four = try fb.constInt(i64_ty, 4);
        const buf = try fb.alloca(i64_ty, four, 8);
        const p = try fb.ptradd(buf, try fb.constInt(i64_ty, 8), false);
        _ = try fb.store(p, n, .{ .alignment = 8 });
        const value = try fb.load(i64_ty, p, .{ .alignment = 8 });
        _ = try fb.ret(value);
    }

    var id_lowered = try lowerOptimized(id);
    defer id_lowered.arena.deinit();
    var id_max_params: usize = 0;
    for (id_lowered.mir_func.blocks) |block| {
        id_max_params = @max(id_max_params, block.params.len);
    }
    const id_frame = try mir_frame.layoutFrame(
        id_lowered.arena.allocator(),
        id_lowered.mir_func,
        &id_lowered.alloc,
        id_max_params,
        &mir_config.target_config,
    );
    try std.testing.expectEqual(@as(u32, 0), id_frame.frame_size);

    var call_lowered = try lowerOptimized(with_call);
    defer call_lowered.arena.deinit();
    var call_max_params: usize = 0;
    for (call_lowered.mir_func.blocks) |block| {
        call_max_params = @max(call_max_params, block.params.len);
    }
    const call_frame = try mir_frame.layoutFrame(
        call_lowered.arena.allocator(),
        call_lowered.mir_func,
        &call_lowered.alloc,
        call_max_params,
        &mir_config.target_config,
    );
    var call_callee_count: usize = 0;
    for (call_lowered.alloc.callee_used) |used| {
        if (used) call_callee_count += 1;
    }
    try std.testing.expectEqual(@as(u32, 8), (@as(u32, @intCast(call_callee_count * 8)) + call_frame.frame_size) % 16);

    var alloca_lowered = try lowerOptimized(with_alloca);
    defer alloca_lowered.arena.deinit();
    var alloca_max_params: usize = 0;
    for (alloca_lowered.mir_func.blocks) |block| {
        alloca_max_params = @max(alloca_max_params, block.params.len);
    }
    const alloca_frame = try mir_frame.layoutFrame(
        alloca_lowered.arena.allocator(),
        alloca_lowered.mir_func,
        &alloca_lowered.alloc,
        alloca_max_params,
        &mir_config.target_config,
    );
    try std.testing.expect(alloca_frame.frame_size > 0);
    var saw_alloca = false;
    for (alloca_frame.alloca_disp) |disp| {
        if (disp == mir_frame.no_disp) continue;
        saw_alloca = true;
        try std.testing.expect(disp >= 0);
    }
    try std.testing.expect(saw_alloca);

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});
    const UnaryFn = *const fn (i64) callconv(.c) i64;
    const id_fn = try lookupFunction(UnaryFn, &jit, "id");
    try std.testing.expectEqual(@as(i64, 42), id_fn(42));
    const call_fn = try lookupFunction(UnaryFn, &jit, "with_call");
    try std.testing.expectEqual(@as(i64, 14), call_fn(6));
    const alloca_fn = try lookupFunction(UnaryFn, &jit, "with_alloca");
    try std.testing.expectEqual(@as(i64, 31), alloca_fn(31));
}
