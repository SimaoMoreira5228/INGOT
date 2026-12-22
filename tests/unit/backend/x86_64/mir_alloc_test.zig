const std = @import("std");
const ir = @import("../../../../src/ir/ir.zig");
const types = @import("../../../../src/ir/types.zig");
const builder_mod = @import("../../../../src/ir/builder.zig");
const jit_mod = @import("../../../../src/jit/jit.zig");
const mir = @import("../../../../src/mir/mir.zig");
const ct = @import("../../../../src/backend/x86_64/codegen_types.zig");
const encode = @import("x86_64_gen");
const mir_config = @import("../../../../src/backend/x86_64/mir_config.zig");
const mir_codegen = @import("../../../../src/backend/x86_64/mir_codegen.zig");
const mir_lower = @import("../../../../src/mir/lower.zig");
const mir_opt = @import("../../../../src/mir/opt.zig");
const mir_regalloc = @import("../../../../src/regalloc/regalloc.zig");
const mir_frame = @import("../../../../src/mir/frame/layout.zig");

const Jit = jit_mod.Jit;
const FunctionBuilder = builder_mod.FunctionBuilder;
const Type = types.Type;

fn lookupFunction(comptime Fn: type, jit: *Jit, name: []const u8) !Fn {
    const raw = jit.lookup(name) orelse return error.TestUnexpectedResult;
    return @ptrCast(@alignCast(raw));
}

fn lowerAlloc(func: *const ir.Function) !struct { arena: std.heap.ArenaAllocator, mir_func: *mir.Function, alloc: mir_regalloc.Alloc } {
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

fn isCalleeGpr(location: mir_regalloc.Location) bool {
    return switch (location) {
        .gpr => |reg| blk: {
            for (mir_config.target_config.callee_gprs) |callee| {
                if (reg == callee) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

fn callDsts(allocator: std.mem.Allocator, func: *const mir.Function) ![]mir.VReg {
    var dsts: std.ArrayList(mir.VReg) = .empty;
    defer dsts.deinit(allocator);
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .call) continue;
            const dst = inst.dst orelse continue;
            try dsts.append(allocator, dst);
        }
    }
    return dsts.toOwnedSlice(allocator);
}

const FrameLayoutResult = struct {
    frame_size: u32,
    callee_count: usize,
};

fn frameSizeOf(func: *const ir.Function) !FrameLayoutResult {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const mir_func = try mir_lower.lower(allocator, func, &mir_config.lower_config);
    try mir_opt.optimize(allocator, mir_func, &mir_config.opt_config);
    const alloc = try mir_regalloc.allocate(allocator, mir_func, &mir_config.target_config);
    var max_params: usize = 0;
    for (mir_func.blocks) |block| {
        max_params = @max(max_params, block.params.len);
    }
    const frame = try mir_frame.layoutFrame(allocator, mir_func, &alloc, max_params, &mir_config.target_config);
    var callee_count: usize = 0;
    for (alloc.callee_used) |used| {
        if (used) callee_count += 1;
    }
    return .{
        .frame_size = frame.frame_size,
        .callee_count = callee_count,
    };
}

test "mir allocator places call-crossing integers in callee-saved registers" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("mir_call_cross_mod");
    const i64_ty = try ctx.typeInt(64);

    const inc = try mod.createFunction("inc", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(inc);
        const x = try fb.paramVar(0, "x");
        const one = try fb.constInt(i64_ty, 1);
        _ = try fb.ret(try fb.binary(.add, try fb.use(x), one, .{}));
    }

    const two = try mod.createFunction("two", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(two);
        const x = try fb.paramVar(0, "x");
        const a = try fb.call(.{ .function = inc }, &.{try fb.use(x)}, i64_ty, .c);
        const b = try fb.call(.{ .function = inc }, &.{try fb.use(x)}, i64_ty, .c);
        _ = try fb.ret(try fb.binary(.add, a, b, .{}));
    }

    const many = try mod.createFunction("many", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(many);
        const p = try fb.use(try fb.paramVar(0, "x"));
        var results: [5]*ir.Value = undefined;
        for (0..5) |i| {
            results[i] = try fb.call(.{ .function = inc }, &.{p}, i64_ty, .c);
        }
        var sum = results[0];
        for (results[1..]) |result| {
            sum = try fb.binary(.add, sum, result, .{});
        }
        _ = try fb.ret(sum);
    }

    const two_params = [_]*const Type{ i64_ty, i64_ty };
    const spill = try mod.createFunction("spill_call", .c, &two_params, i64_ty);
    {
        var fb = try FunctionBuilder.init(spill);
        const a = try fb.use(try fb.paramVar(0, "a"));
        const b = try fb.use(try fb.paramVar(1, "b"));
        var values: [6]*ir.Value = undefined;
        for (0..6) |i| {
            const c = try fb.constInt(i64_ty, @intCast(i + 1));
            values[i] = try fb.binary(.add, a, c, .{});
        }
        const called = try fb.call(.{ .function = inc }, &.{b}, i64_ty, .c);
        var sum = called;
        for (values) |value| {
            sum = try fb.binary(.add, sum, value, .{});
        }
        _ = try fb.ret(sum);
    }

    const loop_params = [_]*const Type{i64_ty};
    const loop_call = try mod.createFunction("loop_call", .c, &loop_params, i64_ty);
    {
        var fb = try FunctionBuilder.init(loop_call);
        const n = try fb.use(try fb.paramVar(0, "n"));
        const zero = try fb.constInt(i64_ty, 0);
        const one = try fb.constInt(i64_ty, 1);
        const header = try fb.newBlock("header");
        const body = try fb.newBlock("body");
        const exit = try fb.newBlock("exit");
        const index = try header.addParam(i64_ty, "index");
        const acc = try header.addParam(i64_ty, "acc");
        const n_param = try header.addParam(i64_ty, "n_param");
        const result = try exit.addParam(i64_ty, "result");
        _ = try fb.brArgs(header, &.{ zero, zero, n });
        fb.at(header);
        const cond = try fb.icmp(.slt, index, n_param);
        _ = try fb.brifArgs(cond, body, &.{}, exit, &.{acc});
        fb.at(body);
        const called = try fb.call(.{ .function = inc }, &.{index}, i64_ty, .c);
        const next_acc = try fb.binary(.add, acc, called, .{});
        const next_index = try fb.binary(.add, index, one, .{});
        _ = try fb.brArgs(header, &.{ next_index, next_acc, n_param });
        fb.at(exit);
        _ = try fb.ret(result);
        try fb.seal(header);
        try fb.seal(body);
        try fb.seal(exit);
    }

    const rec = try mod.createFunction("rec_sum", .c, &loop_params, i64_ty);
    {
        var fb = try FunctionBuilder.init(rec);
        const n = try fb.use(try fb.paramVar(0, "n"));
        const zero = try fb.constInt(i64_ty, 0);
        const one = try fb.constInt(i64_ty, 1);
        const base = try fb.newBlock("base");
        const step = try fb.newBlock("step");
        const cond = try fb.icmp(.sle, n, zero);
        _ = try fb.brif(cond, base, step);
        fb.at(base);
        _ = try fb.ret(zero);
        fb.at(step);
        const n_minus_one = try fb.binary(.sub, n, one, .{});
        const sub_result = try fb.call(.{ .function = rec }, &.{n_minus_one}, i64_ty, .c);
        _ = try fb.ret(try fb.binary(.add, n, sub_result, .{}));
        try fb.seal(base);
        try fb.seal(step);
    }

    const lowered_two = try lowerAlloc(two);
    defer lowered_two.arena.deinit();
    const two_calls = try callDsts(std.testing.allocator, lowered_two.mir_func);
    defer std.testing.allocator.free(two_calls);
    try std.testing.expectEqual(@as(usize, 2), two_calls.len);
    try std.testing.expect(isCalleeGpr(lowered_two.alloc.locations[two_calls[0]]));

    const lowered_many = try lowerAlloc(many);
    defer lowered_many.arena.deinit();
    const many_calls = try callDsts(std.testing.allocator, lowered_many.mir_func);
    defer std.testing.allocator.free(many_calls);
    try std.testing.expectEqual(@as(usize, 5), many_calls.len);
    for (many_calls[0..4]) |dst| {
        try std.testing.expect(isCalleeGpr(lowered_many.alloc.locations[dst]));
    }

    const lowered_spill = try lowerAlloc(spill);
    defer lowered_spill.arena.deinit();
    var crossing_count: usize = 0;
    var callee_count: usize = 0;
    var slot_count: usize = 0;
    for (lowered_spill.mir_func.blocks) |block| {
        var seen_call = false;
        for (block.insts) |inst| {
            if (inst.op == .call) {
                seen_call = true;
                continue;
            }
            if (seen_call or inst.op != .add) continue;
            const dst = inst.dst orelse continue;
            crossing_count += 1;
            const location = lowered_spill.alloc.locations[dst];
            if (isCalleeGpr(location)) callee_count += 1;
            switch (location) {
                .slot => slot_count += 1,
                else => {},
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 6), crossing_count);
    try std.testing.expectEqual(@as(usize, 6), callee_count);
    try std.testing.expectEqual(@as(usize, 0), slot_count);

    const lowered_loop = try lowerAlloc(loop_call);
    defer lowered_loop.arena.deinit();
    var loop_callee = false;
    for (lowered_loop.alloc.callee_used) |used| {
        if (used) loop_callee = true;
    }
    try std.testing.expect(loop_callee);

    const lowered_rec = try lowerAlloc(rec);
    defer lowered_rec.arena.deinit();
    var rec_callee = false;
    for (lowered_rec.alloc.callee_used) |used| {
        if (used) rec_callee = true;
    }
    try std.testing.expect(rec_callee);

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const UnaryFn = *const fn (i64) callconv(.c) i64;
    const two_fn = try lookupFunction(UnaryFn, &jit, "two");
    try std.testing.expectEqual(@as(i64, 22), two_fn(10));

    const many_fn = try lookupFunction(UnaryFn, &jit, "many");
    try std.testing.expectEqual(@as(i64, 55), many_fn(10));

    const TwoFn = *const fn (i64, i64) callconv(.c) i64;
    const spill_fn = try lookupFunction(TwoFn, &jit, "spill_call");
    try std.testing.expectEqual(@as(i64, 59), spill_fn(5, 7));

    const loop_fn = try lookupFunction(UnaryFn, &jit, "loop_call");
    try std.testing.expectEqual(@as(i64, 55), loop_fn(10));
    try std.testing.expectEqual(@as(i64, 0), loop_fn(0));

    const rec_fn = try lookupFunction(UnaryFn, &jit, "rec_sum");
    try std.testing.expectEqual(@as(i64, 55), rec_fn(10));
    try std.testing.expectEqual(@as(i64, 1), rec_fn(1));
}

test "mir frame layout reserves slots only for spilled values" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("mir_frame_mod");
    const i64_ty = try ctx.typeInt(64);

    const id = try mod.createFunction("id", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(id);
        const x = try fb.paramVar(0, "x");
        _ = try fb.ret(try fb.use(x));
    }

    const add_one = try mod.createFunction("add_one", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(add_one);
        const x = try fb.paramVar(0, "x");
        const one = try fb.constInt(i64_ty, 1);
        _ = try fb.ret(try fb.binary(.add, try fb.use(x), one, .{}));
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
        const x = try fb.paramVar(0, "x");
        const a = try fb.call(.{ .function = inc }, &.{try fb.use(x)}, i64_ty, .c);
        const b = try fb.call(.{ .function = inc }, &.{try fb.use(x)}, i64_ty, .c);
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

    const id_frame = try frameSizeOf(id);
    try std.testing.expectEqual(@as(u32, 0), id_frame.frame_size);
    const add_frame = try frameSizeOf(add_one);
    try std.testing.expectEqual(@as(u32, 0), add_frame.frame_size);

    const call_frame = try frameSizeOf(with_call);
    try std.testing.expect(call_frame.frame_size > 0);
    try std.testing.expectEqual(@as(u32, 8), (@as(u32, @intCast(call_frame.callee_count * 8)) + call_frame.frame_size) % 16);

    const alloca_frame = try frameSizeOf(with_alloca);
    try std.testing.expect(alloca_frame.frame_size > 0);
    try std.testing.expectEqual(@as(u32, 0), alloca_frame.frame_size % 8);

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});
    const UnaryFn = *const fn (i64) callconv(.c) i64;
    const id_fn = try lookupFunction(UnaryFn, &jit, "id");
    try std.testing.expectEqual(@as(i64, 42), id_fn(42));
    const add_fn = try lookupFunction(UnaryFn, &jit, "add_one");
    try std.testing.expectEqual(@as(i64, 43), add_fn(42));
    const call_fn = try lookupFunction(UnaryFn, &jit, "with_call");
    try std.testing.expectEqual(@as(i64, 14), call_fn(6));
    const alloca_fn = try lookupFunction(UnaryFn, &jit, "with_alloca");
    try std.testing.expectEqual(@as(i64, 31), alloca_fn(31));
}
