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

const Jit = jit_mod.Jit;
const FunctionBuilder = builder_mod.FunctionBuilder;
const Type = types.Type;

fn lookupFunction(comptime Fn: type, jit: *Jit, name: []const u8) !Fn {
    const raw = jit.lookup(name) orelse return error.TestUnexpectedResult;
    return @ptrCast(@alignCast(raw));
}

fn lowerOptimized(func: *const ir.Function) !struct {
    arena: std.heap.ArenaAllocator,
    mir_func: *mir.Function,
    alloc: mir_regalloc.Alloc,
} {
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

fn countOp(func: *const mir.Function, op: mir.Op) usize {
    var count: usize = 0;
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op == op) count += 1;
        }
    }
    return count;
}

fn countImmRhs(func: *const mir.Function) usize {
    var count: usize = 0;
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.imm_operand == .rhs) count += 1;
        }
    }
    return count;
}

fn expectInt64MatchesInterp(jit_fn: anytype, func: *ir.Function, ty: *const Type, inputs: []const i64) !void {
    for (inputs) |input| {
        const expected = try interp.evalFunction(std.testing.allocator, func, &.{
            .{ .ty = ty, .bits = @as(u64, @bitCast(input)) },
        });
        const got = jit_fn(input);
        try std.testing.expectEqual(@as(u64, @truncate(expected.bits)), @as(u64, @bitCast(got)));
    }
}

fn expectInt32MatchesInterp(jit_fn: anytype, func: *ir.Function, ty: *const Type, inputs: []const i32) !void {
    for (inputs) |input| {
        const expected = try interp.evalFunction(std.testing.allocator, func, &.{
            .{ .ty = ty, .bits = @as(u32, @bitCast(input)) },
        });
        const got = jit_fn(input);
        try std.testing.expectEqual(@as(u32, @truncate(expected.bits)), @as(u32, @bitCast(got)));
    }
}

test "mir folds integer immediates and shifts when operands are constant" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("mir_imm_mod");
    const i64_ty = try ctx.typeInt(64);
    const i32_ty = try ctx.typeInt(32);

    const imm64 = try mod.createFunction("imm64", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(imm64);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const five = try fb.constInt(i64_ty, 5);
        const seven = try fb.constInt(i64_ty, 7);
        const mask8 = try fb.constInt(i64_ty, 255);
        const bit8 = try fb.constInt(i64_ty, 256);
        const mask31 = try fb.constInt(i64_ty, 0x7FFFFFFF);
        const three = try fb.constInt(i64_ty, 3);
        const two = try fb.constInt(i64_ty, 2);
        const one = try fb.constInt(i64_ty, 1);
        const mul = try fb.constInt(i64_ty, 7);
        var value = try fb.binary(.add, x, five, .{});
        value = try fb.binary(.sub, value, seven, .{});
        value = try fb.binary(.and_, value, mask8, .{});
        value = try fb.binary(.or_, value, bit8, .{});
        value = try fb.binary(.xor, value, mask31, .{});
        value = try fb.binary(.shl, value, three, .{});
        value = try fb.binary(.lshr, value, two, .{});
        value = try fb.binary(.ashr, value, one, .{});
        value = try fb.binary(.mul, value, mul, .{});
        _ = try fb.ret(value);
    }

    const big64 = try mod.createFunction("big64", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(big64);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const big = try fb.constInt(i64_ty, 0x123456789);
        _ = try fb.ret(try fb.binary(.xor, x, big, .{}));
    }

    const imm32 = try mod.createFunction("imm32", .c, &.{i32_ty}, i32_ty);
    {
        var fb = try FunctionBuilder.init(imm32);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const high = try fb.constInt(i32_ty, -2147483648);
        const all_ones = try fb.constInt(i32_ty, -1);
        const mask = try fb.constInt(i32_ty, 0x00FF00FF);
        const mul = try fb.constInt(i32_ty, 33);
        var value = try fb.binary(.add, x, high, .{});
        value = try fb.binary(.xor, value, all_ones, .{});
        value = try fb.binary(.and_, value, mask, .{});
        value = try fb.binary(.mul, value, mul, .{});
        _ = try fb.ret(value);
    }

    const cmp_signed = try mod.createFunction("cmp_signed", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(cmp_signed);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const neg_five = try fb.constInt(i64_ty, -5);
        const ten = try fb.constInt(i64_ty, 10);
        const twenty = try fb.constInt(i64_ty, 20);
        const cond = try fb.icmp(.slt, x, neg_five);
        _ = try fb.ret(try fb.select(cond, ten, twenty));
    }

    const cmp_small = try mod.createFunction("cmp_small", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(cmp_small);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const hundred = try fb.constInt(i64_ty, 100);
        const one = try fb.constInt(i64_ty, 1);
        const zero = try fb.constInt(i64_ty, 0);
        const cond = try fb.icmp(.ult, x, hundred);
        _ = try fb.ret(try fb.select(cond, one, zero));
    }

    const cmp_big = try mod.createFunction("cmp_big", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(cmp_big);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const big = try fb.constInt(i64_ty, 0xFFFFFFFF);
        const one = try fb.constInt(i64_ty, 1);
        const zero = try fb.constInt(i64_ty, 0);
        const cond = try fb.icmp(.ult, x, big);
        _ = try fb.ret(try fb.select(cond, one, zero));
    }

    const cmp_reverse = try mod.createFunction("cmp_reverse", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(cmp_reverse);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const five = try fb.constInt(i64_ty, 5);
        const one = try fb.constInt(i64_ty, 1);
        const zero = try fb.constInt(i64_ty, 0);
        const cond = try fb.icmp(.slt, five, x);
        _ = try fb.ret(try fb.select(cond, one, zero));
    }

    const cmp_u32 = try mod.createFunction("cmp_u32", .c, &.{i32_ty}, i32_ty);
    {
        var fb = try FunctionBuilder.init(cmp_u32);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const all_ones = try fb.constInt(i32_ty, -1);
        const one = try fb.constInt(i32_ty, 1);
        const zero = try fb.constInt(i32_ty, 0);
        const cond = try fb.icmp(.ult, x, all_ones);
        _ = try fb.ret(try fb.select(cond, one, zero));
    }

    const lowered_imm64 = try lowerOptimized(imm64);
    defer lowered_imm64.arena.deinit();
    try std.testing.expectEqual(@as(usize, 0), countOp(lowered_imm64.mir_func, .const_int));
    try std.testing.expectEqual(@as(usize, 9), countImmRhs(lowered_imm64.mir_func));

    const lowered_big64 = try lowerOptimized(big64);
    defer lowered_big64.arena.deinit();
    try std.testing.expectEqual(@as(usize, 1), countOp(lowered_big64.mir_func, .const_int));
    try std.testing.expectEqual(@as(usize, 0), countImmRhs(lowered_big64.mir_func));

    const lowered_imm32 = try lowerOptimized(imm32);
    defer lowered_imm32.arena.deinit();
    try std.testing.expectEqual(@as(usize, 0), countOp(lowered_imm32.mir_func, .const_int));
    try std.testing.expectEqual(@as(usize, 4), countImmRhs(lowered_imm32.mir_func));

    const lowered_cmp_signed = try lowerOptimized(cmp_signed);
    defer lowered_cmp_signed.arena.deinit();
    var found_signed_imm = false;
    for (lowered_cmp_signed.mir_func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .icmp or inst.imm_operand != .rhs) continue;
            found_signed_imm = true;
            try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -5))), inst.imm);
        }
    }
    try std.testing.expect(found_signed_imm);

    const lowered_cmp_big = try lowerOptimized(cmp_big);
    defer lowered_cmp_big.arena.deinit();
    var big_icmp_unfolded = false;
    for (lowered_cmp_big.mir_func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .icmp) continue;
            big_icmp_unfolded = inst.imm_operand == .none;
        }
    }
    try std.testing.expect(big_icmp_unfolded);

    const lowered_cmp_reverse = try lowerOptimized(cmp_reverse);
    defer lowered_cmp_reverse.arena.deinit();
    var reversed_folded = false;
    for (lowered_cmp_reverse.mir_func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .icmp) continue;
            const pred = switch (inst.extra) {
                .cmp => |p| p,
                else => return error.TestUnexpectedResult,
            };
            reversed_folded = inst.imm_operand == .rhs and pred == .sgt;
        }
    }
    try std.testing.expect(reversed_folded);

    const lowered_cmp_u32 = try lowerOptimized(cmp_u32);
    defer lowered_cmp_u32.arena.deinit();
    var u32_folded = false;
    for (lowered_cmp_u32.mir_func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .icmp) continue;
            u32_folded = inst.imm_operand == .rhs and inst.imm == 0xFFFF_FFFF;
        }
    }
    try std.testing.expect(u32_folded);

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const UnaryFn = *const fn (i64) callconv(.c) i64;
    const imm64_fn = try lookupFunction(UnaryFn, &jit, "imm64");
    try expectInt64MatchesInterp(imm64_fn, imm64, i64_ty, &.{ 0, 1, -1, 123456789, -987654321, std.math.maxInt(i64) });
    const big64_fn = try lookupFunction(UnaryFn, &jit, "big64");
    try expectInt64MatchesInterp(big64_fn, big64, i64_ty, &.{ 0, 1, -1, 0x123456789 });
    const cmp_signed_fn = try lookupFunction(UnaryFn, &jit, "cmp_signed");
    try expectInt64MatchesInterp(cmp_signed_fn, cmp_signed, i64_ty, &.{ -6, -5, -4, 0, 100 });
    const cmp_small_fn = try lookupFunction(UnaryFn, &jit, "cmp_small");
    try expectInt64MatchesInterp(cmp_small_fn, cmp_small, i64_ty, &.{ 0, 99, 100, 101 });
    const cmp_big_fn = try lookupFunction(UnaryFn, &jit, "cmp_big");
    try expectInt64MatchesInterp(cmp_big_fn, cmp_big, i64_ty, &.{ 0, 0xFFFFFFFE, 0xFFFFFFFF, 0x100000000 });
    const cmp_reverse_fn = try lookupFunction(UnaryFn, &jit, "cmp_reverse");
    try expectInt64MatchesInterp(cmp_reverse_fn, cmp_reverse, i64_ty, &.{ 4, 5, 6 });

    const I32Fn = *const fn (i32) callconv(.c) i32;
    const imm32_fn = try lookupFunction(I32Fn, &jit, "imm32");
    try expectInt32MatchesInterp(imm32_fn, imm32, i32_ty, &.{ 0, 1, -1, 123456789, -2147483648 });
    const cmp_u32_fn = try lookupFunction(I32Fn, &jit, "cmp_u32");
    try expectInt32MatchesInterp(cmp_u32_fn, cmp_u32, i32_ty, &.{ -1, 0, 1, -2147483648 });
}

test "mir simplifies boolean compare chains feeding branches" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("mir_bool_mod");
    const i64_ty = try ctx.typeInt(64);
    const i32_ty = try ctx.typeInt(32);

    const choose = try mod.createFunction("choose_bool", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(choose);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const ten = try fb.constInt(i64_ty, 10);
        const yes = try fb.constInt(i64_ty, 100);
        const no = try fb.constInt(i64_ty, 200);
        const small = try fb.icmp(.ult, x, ten);
        const wide = try fb.convert(.zext, small, i32_ty);
        const zero = try fb.constInt(i32_ty, 0);
        const cond = try fb.icmp(.ne, wide, zero);
        const taken = try fb.newBlock("taken");
        const skipped = try fb.newBlock("skipped");
        _ = try fb.brif(cond, taken, skipped);
        fb.at(taken);
        _ = try fb.ret(yes);
        fb.at(skipped);
        _ = try fb.ret(no);
        try fb.seal(taken);
        try fb.seal(skipped);
    }

    const lowered = try lowerOptimized(choose);
    defer lowered.arena.deinit();
    try std.testing.expectEqual(@as(usize, 1), countOp(lowered.mir_func, .icmp));
    try std.testing.expectEqual(@as(usize, 0), countOp(lowered.mir_func, .zext));

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});
    const UnaryFn = *const fn (i64) callconv(.c) i64;
    const choose_fn = try lookupFunction(UnaryFn, &jit, "choose_bool");
    try std.testing.expectEqual(@as(i64, 100), choose_fn(9));
    try std.testing.expectEqual(@as(i64, 200), choose_fn(10));
    try std.testing.expectEqual(@as(i64, 200), choose_fn(100));
}

test "mir folds alloca and pointer offsets into memory addressing" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("mir_addr_mod");
    const i8_ty = try ctx.typeInt(8);
    const i16_ty = try ctx.typeInt(16);
    const i32_ty = try ctx.typeInt(32);
    const i64_ty = try ctx.typeInt(64);
    const f32_ty = try ctx.typeFloat(32);
    const f64_ty = try ctx.typeFloat(64);
    const ptr_ty = try ctx.typePtr(0);

    const int_fields = try mod.createFunction("int_fields", .c, &.{}, i64_ty);
    {
        var fb = try FunctionBuilder.init(int_fields);
        const count = try fb.constInt(i64_ty, 64);
        const buf = try fb.alloca(i8_ty, count, 16);
        const off0 = try fb.constInt(i64_ty, 0);
        const off2 = try fb.constInt(i64_ty, 2);
        const off4 = try fb.constInt(i64_ty, 4);
        const off8 = try fb.constInt(i64_ty, 8);
        const off32 = try fb.constInt(i64_ty, 32);
        const neg8 = try fb.constInt(i64_ty, -8);
        const v8 = try fb.constInt(i8_ty, 0x12);
        const v16 = try fb.constInt(i16_ty, 0x1234);
        const v32 = try fb.constInt(i32_ty, 0x12345678);
        const v64 = try fb.constInt(i64_ty, 0x0123456789ABCDEF);
        const v24 = try fb.constInt(i64_ty, 0x0F1E2D3C4B5A6978);
        const p0 = try fb.ptradd(buf, off0, false);
        const p2 = try fb.ptradd(buf, off2, false);
        const p4 = try fb.ptradd(buf, off4, false);
        const p8 = try fb.ptradd(buf, off8, false);
        const p32 = try fb.ptradd(buf, off32, false);
        const p24 = try fb.ptradd(p32, neg8, false);
        _ = try fb.store(p0, v8, .{ .alignment = 1 });
        _ = try fb.store(p2, v16, .{ .alignment = 2 });
        _ = try fb.store(p4, v32, .{ .alignment = 4 });
        _ = try fb.store(p8, v64, .{ .alignment = 8 });
        _ = try fb.store(p24, v24, .{ .alignment = 8 });
        const l0 = try fb.load(i8_ty, p0, .{ .alignment = 1 });
        const l2 = try fb.load(i16_ty, p2, .{ .alignment = 2 });
        const l4 = try fb.load(i32_ty, p4, .{ .alignment = 4 });
        const l8 = try fb.load(i64_ty, p8, .{ .alignment = 8 });
        const l24 = try fb.load(i64_ty, p24, .{ .alignment = 8 });
        const e0 = try fb.convert(.zext, l0, i64_ty);
        const e2 = try fb.convert(.zext, l2, i64_ty);
        const e4 = try fb.convert(.zext, l4, i64_ty);
        var sum = try fb.binary(.add, e0, e2, .{});
        sum = try fb.binary(.add, sum, e4, .{});
        sum = try fb.binary(.add, sum, l8, .{});
        sum = try fb.binary(.add, sum, l24, .{});
        _ = try fb.ret(sum);
    }

    const float_fields = try mod.createFunction("float_fields", .c, &.{}, f64_ty);
    {
        var fb = try FunctionBuilder.init(float_fields);
        const count = try fb.constInt(i64_ty, 64);
        const buf = try fb.alloca(i8_ty, count, 16);
        const off16 = try fb.constInt(i64_ty, 16);
        const off24 = try fb.constInt(i64_ty, 24);
        const off40 = try fb.constInt(i64_ty, 40);
        const neg8 = try fb.constInt(i64_ty, -8);
        const a = try fb.constFloat(f32_ty, @as(u32, @bitCast(@as(f32, 1.5))));
        const b = try fb.constFloat(f64_ty, @bitCast(@as(f64, 2.25)));
        const c = try fb.constFloat(f32_ty, @as(u32, @bitCast(@as(f32, 4.5))));
        const d = try fb.constFloat(f64_ty, @bitCast(@as(f64, 8.25)));
        const p16 = try fb.ptradd(buf, off16, false);
        const p24 = try fb.ptradd(buf, off24, false);
        const p40 = try fb.ptradd(buf, off40, false);
        const p32 = try fb.ptradd(p40, neg8, false);
        _ = try fb.store(p16, a, .{ .alignment = 4 });
        _ = try fb.store(p24, b, .{ .alignment = 8 });
        _ = try fb.store(p40, c, .{ .alignment = 4 });
        _ = try fb.store(p32, d, .{ .alignment = 8 });
        const la = try fb.load(f32_ty, p16, .{ .alignment = 4 });
        const lb = try fb.load(f64_ty, p24, .{ .alignment = 8 });
        const lc = try fb.load(f32_ty, p40, .{ .alignment = 4 });
        const ld = try fb.load(f64_ty, p32, .{ .alignment = 8 });
        const la64 = try fb.convert(.fpext, la, f64_ty);
        const lc64 = try fb.convert(.fpext, lc, f64_ty);
        var sum = try fb.binary(.fadd, la64, lb, .{});
        sum = try fb.binary(.fadd, sum, lc64, .{});
        sum = try fb.binary(.fadd, sum, ld, .{});
        _ = try fb.ret(sum);
    }

    const base_off = try mod.createFunction("base_off", .c, &.{ptr_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(base_off);
        const base = try fb.use(try fb.paramVar(0, "base"));
        const off8 = try fb.constInt(i64_ty, 8);
        const value = try fb.constInt(i64_ty, 0x77);
        const p0 = try fb.ptradd(base, off8, false);
        const p1 = try fb.ptradd(base, off8, false);
        _ = try fb.store(p0, value, .{ .alignment = 8 });
        _ = try fb.ret(try fb.load(i64_ty, p1, .{ .alignment = 8 }));
    }

    const sum_dyn = try mod.createFunction("sum_dyn", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(sum_dyn);
        const n = try fb.use(try fb.paramVar(0, "n"));
        const zero = try fb.constInt(i64_ty, 0);
        const one = try fb.constInt(i64_ty, 1);
        const count = try fb.constInt(i64_ty, 16);
        const three = try fb.constInt(i64_ty, 3);
        const buf = try fb.alloca(i64_ty, count, 8);
        const store_loop = try fb.newBlock("store_loop");
        const store_body = try fb.newBlock("store_body");
        const store_exit = try fb.newBlock("store_exit");
        const sum_loop = try fb.newBlock("sum_loop");
        const sum_body = try fb.newBlock("sum_body");
        const sum_exit = try fb.newBlock("sum_exit");
        const loop_i = try store_loop.addParam(i64_ty, "i");
        const si = try sum_loop.addParam(i64_ty, "si");
        const acc = try sum_loop.addParam(i64_ty, "acc");
        const result = try sum_exit.addParam(i64_ty, "result");
        _ = try fb.brArgs(store_loop, &.{zero});
        fb.at(store_loop);
        const store_cond = try fb.icmp(.slt, loop_i, n);
        _ = try fb.brifArgs(store_cond, store_body, &.{}, store_exit, &.{});
        fb.at(store_body);
        const off = try fb.binary(.shl, loop_i, three, .{});
        const p = try fb.ptradd(buf, off, false);
        _ = try fb.store(p, loop_i, .{ .alignment = 8 });
        const next_i = try fb.binary(.add, loop_i, one, .{});
        _ = try fb.brArgs(store_loop, &.{next_i});
        fb.at(store_exit);
        _ = try fb.brArgs(sum_loop, &.{ zero, zero });
        fb.at(sum_loop);
        const sum_cond = try fb.icmp(.slt, si, n);
        _ = try fb.brifArgs(sum_cond, sum_body, &.{}, sum_exit, &.{acc});
        fb.at(sum_body);
        const sum_off = try fb.binary(.shl, si, three, .{});
        const sp = try fb.ptradd(buf, sum_off, false);
        const loaded = try fb.load(i64_ty, sp, .{ .alignment = 8 });
        const next_acc = try fb.binary(.add, acc, loaded, .{});
        const next_si = try fb.binary(.add, si, one, .{});
        _ = try fb.brArgs(sum_loop, &.{ next_si, next_acc });
        fb.at(sum_exit);
        _ = try fb.ret(result);
        try fb.seal(store_loop);
        try fb.seal(store_body);
        try fb.seal(store_exit);
        try fb.seal(sum_loop);
        try fb.seal(sum_body);
        try fb.seal(sum_exit);
    }

    const spill_dyn = try mod.createFunction("spill_dyn", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(spill_dyn);
        const n = try fb.use(try fb.paramVar(0, "n"));
        const zero = try fb.constInt(i64_ty, 0);
        const one = try fb.constInt(i64_ty, 1);
        const count = try fb.constInt(i64_ty, 8);
        const three = try fb.constInt(i64_ty, 3);
        const buf = try fb.alloca(i64_ty, count, 8);
        const loop = try fb.newBlock("loop");
        const body = try fb.newBlock("body");
        const exit = try fb.newBlock("exit");
        const idx = try loop.addParam(i64_ty, "idx");
        var sums: [12]*ir.Value = undefined;
        for (0..12) |i| {
            sums[i] = try loop.addParam(i64_ty, "s");
        }
        var exits: [12]*ir.Value = undefined;
        for (0..12) |i| {
            exits[i] = try exit.addParam(i64_ty, "e");
        }
        var init_args: [13]*ir.Value = undefined;
        init_args[0] = zero;
        for (0..12) |i| {
            init_args[i + 1] = try fb.constInt(i64_ty, @intCast(i + 1));
        }
        _ = try fb.brArgs(loop, init_args[0..]);
        fb.at(loop);
        const cond = try fb.icmp(.slt, idx, n);
        _ = try fb.brifArgs(cond, body, &.{}, exit, sums[0..]);
        fb.at(body);
        const off = try fb.binary(.shl, idx, three, .{});
        const p = try fb.ptradd(buf, off, false);
        _ = try fb.store(p, idx, .{ .alignment = 8 });
        const loaded = try fb.load(i64_ty, p, .{ .alignment = 8 });
        var next_args: [13]*ir.Value = undefined;
        next_args[0] = try fb.binary(.add, idx, one, .{});
        for (0..12) |i| {
            next_args[i + 1] = try fb.binary(.add, sums[i], loaded, .{});
        }
        _ = try fb.brArgs(loop, next_args[0..]);
        fb.at(exit);
        var total = exits[0];
        for (exits[1..]) |value| {
            total = try fb.binary(.add, total, value, .{});
        }
        _ = try fb.ret(total);
        try fb.seal(loop);
        try fb.seal(body);
        try fb.seal(exit);
    }

    const lowered_int = try lowerOptimized(int_fields);
    defer lowered_int.arena.deinit();
    try std.testing.expectEqual(@as(usize, 0), countOp(lowered_int.mir_func, .ptradd));
    var int_store_load: usize = 0;
    var saw_neg_folded = false;
    for (lowered_int.mir_func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .load and inst.op != .store) continue;
            int_store_load += 1;
            try std.testing.expect(inst.addr_alloca != null);
            if (inst.addr_disp == 24) saw_neg_folded = true;
        }
    }
    try std.testing.expectEqual(@as(usize, 10), int_store_load);
    try std.testing.expect(saw_neg_folded);

    const lowered_float = try lowerOptimized(float_fields);
    defer lowered_float.arena.deinit();
    try std.testing.expectEqual(@as(usize, 0), countOp(lowered_float.mir_func, .ptradd));
    var float_store_load: usize = 0;
    for (lowered_float.mir_func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .load and inst.op != .store) continue;
            float_store_load += 1;
            try std.testing.expect(inst.addr_alloca != null);
            if (inst.addr_disp == 32) saw_neg_folded = true;
        }
    }
    try std.testing.expectEqual(@as(usize, 8), float_store_load);

    const lowered_base = try lowerOptimized(base_off);
    defer lowered_base.arena.deinit();
    try std.testing.expectEqual(@as(usize, 0), countOp(lowered_base.mir_func, .ptradd));
    var saw_base_disp = false;
    for (lowered_base.mir_func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .load and inst.op != .store) continue;
            try std.testing.expect(inst.addr_alloca == null);
            if (inst.addr_disp == 8 and inst.addr_index == null) saw_base_disp = true;
        }
    }
    try std.testing.expect(saw_base_disp);

    const lowered_dyn = try lowerOptimized(sum_dyn);
    defer lowered_dyn.arena.deinit();
    try std.testing.expectEqual(@as(usize, 0), countOp(lowered_dyn.mir_func, .ptradd));
    var dyn_mem: usize = 0;
    for (lowered_dyn.mir_func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .load and inst.op != .store) continue;
            dyn_mem += 1;
            try std.testing.expect(inst.addr_alloca != null);
            try std.testing.expect(inst.addr_index != null);
            try std.testing.expectEqual(@as(u8, 8), inst.addr_scale);
        }
    }
    try std.testing.expectEqual(@as(usize, 2), dyn_mem);

    const lowered_spill = try lowerOptimized(spill_dyn);
    defer lowered_spill.arena.deinit();
    try std.testing.expectEqual(@as(usize, 0), countOp(lowered_spill.mir_func, .ptradd));
    var spilled_any = false;
    for (lowered_spill.alloc.locations) |location| {
        switch (location) {
            .slot => spilled_any = true,
            else => {},
        }
    }
    try std.testing.expect(spilled_any);
    var spill_mem: usize = 0;
    var spilled_index = false;
    for (lowered_spill.mir_func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .load and inst.op != .store) continue;
            spill_mem += 1;
            try std.testing.expect(inst.addr_alloca != null);
            const index = inst.addr_index orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(@as(u8, 8), inst.addr_scale);
            switch (lowered_spill.alloc.locations[index]) {
                .slot => spilled_index = true,
                else => {},
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 2), spill_mem);
    try std.testing.expect(spilled_index);

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});

    const NullaryIntFn = *const fn () callconv(.c) i64;
    const int_fn = try lookupFunction(NullaryIntFn, &jit, "int_fields");
    const int_expected = try interp.evalFunction(std.testing.allocator, int_fields, &.{});
    try std.testing.expectEqual(@as(u64, @truncate(int_expected.bits)), @as(u64, @bitCast(int_fn())));

    const NullaryFloatFn = *const fn () callconv(.c) f64;
    const float_fn = try lookupFunction(NullaryFloatFn, &jit, "float_fields");
    try std.testing.expectApproxEqAbs(@as(f64, 16.5), float_fn(), 1e-9);

    const PtrFn = *const fn (*[2]u64) callconv(.c) u64;
    const base_fn = try lookupFunction(PtrFn, &jit, "base_off");
    var words = [_]u64{ 0, 0 };
    try std.testing.expectEqual(@as(u64, 0x77), base_fn(&words));
    try std.testing.expectEqual(@as(u64, 0x77), words[1]);

    const UnaryFn = *const fn (i64) callconv(.c) i64;
    const dyn_fn = try lookupFunction(UnaryFn, &jit, "sum_dyn");
    const spill_fn = try lookupFunction(UnaryFn, &jit, "spill_dyn");
    for ([_]i64{ 0, 1, 2, 5, 16 }) |n| {
        const expected = try interp.evalFunction(std.testing.allocator, sum_dyn, &.{
            .{ .ty = i64_ty, .bits = @as(u64, @bitCast(n)) },
        });
        try std.testing.expectEqual(@as(u64, @truncate(expected.bits)), @as(u64, @bitCast(dyn_fn(n))));
    }
    for ([_]i64{ 0, 1, 2, 5, 8 }) |n| {
        const expected = try interp.evalFunction(std.testing.allocator, spill_dyn, &.{
            .{ .ty = i64_ty, .bits = @as(u64, @bitCast(n)) },
        });
        try std.testing.expectEqual(@as(u64, @truncate(expected.bits)), @as(u64, @bitCast(spill_fn(n))));
    }
}

test "mir keeps an indexed base and folds the second index into the access" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("mir_two_index_mod");
    const i64_ty = try ctx.typeInt(64);
    const ptr_ty = try ctx.typePtr(0);

    const two = try mod.createFunction("two_index", .c, &.{ ptr_ty, i64_ty, i64_ty }, i64_ty);
    {
        var fb = try FunctionBuilder.init(two);
        const base = try fb.use(try fb.paramVar(0, "base"));
        const i = try fb.use(try fb.paramVar(1, "i"));
        const j = try fb.use(try fb.paramVar(2, "j"));
        const eight = try fb.constInt(i64_ty, 8);
        const row = try fb.ptradd(base, try fb.binary(.mul, i, eight, .{}), false);
        const cell = try fb.ptradd(row, try fb.binary(.mul, j, eight, .{}), false);
        _ = try fb.ret(try fb.load(i64_ty, cell, .{ .alignment = 8 }));
    }

    const lowered = try lowerOptimized(two);
    defer lowered.arena.deinit();
    try std.testing.expectEqual(@as(usize, 1), countOp(lowered.mir_func, .ptradd));
    for (lowered.mir_func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .load) continue;
            try std.testing.expect(inst.addr_index != null);
            try std.testing.expectEqual(@as(u8, 8), inst.addr_scale);
        }
    }

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});
    const TwoFn = *const fn (*const [6]u64, u64, u64) callconv(.c) u64;
    const two_fn = try lookupFunction(TwoFn, &jit, "two_index");
    const words = [_]u64{ 1, 2, 3, 4, 5, 6 };
    try std.testing.expectEqual(@as(u64, 6), two_fn(&words, 3, 2));
}

test "mir keeps the constant added to a scaled index behind an indexed base" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("mir_offset_sum_mod");
    const i64_ty = try ctx.typeInt(64);
    const ptr_ty = try ctx.typePtr(0);

    const neighbour = try mod.createFunction("neighbour", .c, &.{ ptr_ty, i64_ty, i64_ty }, i64_ty);
    {
        var fb = try FunctionBuilder.init(neighbour);
        const base = try fb.use(try fb.paramVar(0, "base"));
        const row_offset = try fb.use(try fb.paramVar(1, "row"));
        const i = try fb.use(try fb.paramVar(2, "i"));
        const eight = try fb.constInt(i64_ty, 8);
        const row = try fb.ptradd(base, row_offset, false);
        const scaled = try fb.binary(.mul, i, eight, .{});
        const next = try fb.binary(.add, scaled, eight, .{});
        const cell = try fb.ptradd(row, next, false);
        _ = try fb.ret(try fb.load(i64_ty, cell, .{ .alignment = 8 }));
    }

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});
    const NeighbourFn = *const fn (*const [6]u64, u64, u64) callconv(.c) u64;
    const neighbour_fn = try lookupFunction(NeighbourFn, &jit, "neighbour");
    const words = [_]u64{ 1, 2, 3, 4, 5, 6 };
    try std.testing.expectEqual(@as(u64, 5), neighbour_fn(&words, 8, 2));
}

test "mir simplifies select conditions fed by icmp against zero" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("mir_select_mod");
    const i32_ty = try ctx.typeInt(32);

    const ne_fn = try mod.createFunction("select_ne", .c, &.{i32_ty}, i32_ty);
    {
        var fb = try FunctionBuilder.init(ne_fn);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const one = try fb.constInt(i32_ty, 1);
        const zero = try fb.constInt(i32_ty, 0);
        const bit = try fb.binary(.and_, x, one, .{});
        const cond = try fb.icmp(.ne, bit, zero);
        const taken = try fb.newBlock("taken");
        const skipped = try fb.newBlock("skipped");
        const join = try fb.newBlock("join");
        const merged = try join.addParam(i32_ty, "merged");
        _ = try fb.brif(cond, taken, skipped);
        fb.at(taken);
        const plus = try fb.constInt(i32_ty, 10);
        const t_val = try fb.binary(.add, x, plus, .{});
        _ = try fb.brArgs(join, &.{t_val});
        fb.at(skipped);
        const minus = try fb.constInt(i32_ty, 5);
        const s_val = try fb.binary(.sub, x, minus, .{});
        _ = try fb.brArgs(join, &.{s_val});
        fb.at(join);
        _ = try fb.ret(merged);
        try fb.seal(taken);
        try fb.seal(skipped);
        try fb.seal(join);
    }

    const eq_fn = try mod.createFunction("select_eq", .c, &.{i32_ty}, i32_ty);
    {
        var fb = try FunctionBuilder.init(eq_fn);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const one = try fb.constInt(i32_ty, 1);
        const zero = try fb.constInt(i32_ty, 0);
        const bit = try fb.binary(.and_, x, one, .{});
        const cond = try fb.icmp(.eq, bit, zero);
        const taken = try fb.newBlock("taken");
        const skipped = try fb.newBlock("skipped");
        const join = try fb.newBlock("join");
        const merged = try join.addParam(i32_ty, "merged");
        _ = try fb.brif(cond, taken, skipped);
        fb.at(taken);
        const plus = try fb.constInt(i32_ty, 10);
        const t_val = try fb.binary(.add, x, plus, .{});
        _ = try fb.brArgs(join, &.{t_val});
        fb.at(skipped);
        const minus = try fb.constInt(i32_ty, 5);
        const s_val = try fb.binary(.sub, x, minus, .{});
        _ = try fb.brArgs(join, &.{s_val});
        fb.at(join);
        _ = try fb.ret(merged);
        try fb.seal(taken);
        try fb.seal(skipped);
        try fb.seal(join);
    }

    const lowered_ne = try lowerOptimized(ne_fn);
    defer lowered_ne.arena.deinit();
    try std.testing.expectEqual(@as(usize, 1), countOp(lowered_ne.mir_func, .select));
    try std.testing.expectEqual(@as(usize, 0), countOp(lowered_ne.mir_func, .icmp));

    const lowered_eq = try lowerOptimized(eq_fn);
    defer lowered_eq.arena.deinit();
    try std.testing.expectEqual(@as(usize, 1), countOp(lowered_eq.mir_func, .select));
    try std.testing.expectEqual(@as(usize, 0), countOp(lowered_eq.mir_func, .icmp));

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});
    const I32Fn = *const fn (i32) callconv(.c) i32;
    const ne_jit = try lookupFunction(I32Fn, &jit, "select_ne");
    const eq_jit = try lookupFunction(I32Fn, &jit, "select_eq");
    for ([_]i32{ 0, 1, 2, 3, -2 }) |x| {
        const ne_expected = try interp.evalFunction(std.testing.allocator, ne_fn, &.{
            .{ .ty = i32_ty, .bits = @as(u32, @bitCast(x)) },
        });
        try std.testing.expectEqual(@as(i32, @bitCast(@as(u32, @truncate(ne_expected.bits)))), ne_jit(x));
        const eq_expected = try interp.evalFunction(std.testing.allocator, eq_fn, &.{
            .{ .ty = i32_ty, .bits = @as(u32, @bitCast(x)) },
        });
        try std.testing.expectEqual(@as(i32, @bitCast(@as(u32, @truncate(eq_expected.bits)))), eq_jit(x));
    }
}
