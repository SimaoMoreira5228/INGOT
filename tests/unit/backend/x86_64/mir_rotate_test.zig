const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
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
    return .{ .arena = arena, .mir_func = mir_func, .alloc = alloc };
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

test "mir recognizes rotate patterns and jit matches interpreter" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("mir_rotate_mod");
    const i64_ty = try ctx.typeInt(64);
    const i32_ty = try ctx.typeInt(32);

    const rot64_fn = try mod.createFunction("rot64", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(rot64_fn);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const left = try fb.constInt(i64_ty, 27);
        const right = try fb.constInt(i64_ty, 37);
        const lifted = try fb.binary(.shl, x, left, .{});
        const lowered = try fb.binary(.lshr, x, right, .{});
        const combined = try fb.binary(.or_, lifted, lowered, .{});
        _ = try fb.ret(combined);
    }

    const rot32_fn = try mod.createFunction("rot32", .c, &.{i32_ty}, i32_ty);
    {
        var fb = try FunctionBuilder.init(rot32_fn);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const left = try fb.constInt(i32_ty, 7);
        const right = try fb.constInt(i32_ty, 25);
        const lowered = try fb.binary(.lshr, x, right, .{});
        const lifted = try fb.binary(.shl, x, left, .{});
        const combined = try fb.binary(.or_, lowered, lifted, .{});
        _ = try fb.ret(combined);
    }

    const plain_or_fn = try mod.createFunction("plain_or", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(plain_or_fn);
        const x = try fb.use(try fb.paramVar(0, "x"));
        const left = try fb.constInt(i64_ty, 3);
        const right = try fb.constInt(i64_ty, 4);
        const lifted = try fb.binary(.shl, x, left, .{});
        const lowered = try fb.binary(.lshr, x, right, .{});
        const combined = try fb.binary(.or_, lifted, lowered, .{});
        _ = try fb.ret(combined);
    }

    const lowered64 = try lowerOptimized(rot64_fn);
    defer lowered64.arena.deinit();
    try std.testing.expectEqual(@as(usize, 1), countOp(lowered64.mir_func, .rotl));
    try std.testing.expectEqual(@as(usize, 0), countOp(lowered64.mir_func, .or_));
    try std.testing.expectEqual(@as(usize, 0), countOp(lowered64.mir_func, .shl));
    try std.testing.expectEqual(@as(usize, 0), countOp(lowered64.mir_func, .lshr));

    const lowered32 = try lowerOptimized(rot32_fn);
    defer lowered32.arena.deinit();
    try std.testing.expectEqual(@as(usize, 1), countOp(lowered32.mir_func, .rotl));
    try std.testing.expectEqual(@as(usize, 0), countOp(lowered32.mir_func, .or_));

    const lowered_plain = try lowerOptimized(plain_or_fn);
    defer lowered_plain.arena.deinit();
    try std.testing.expectEqual(@as(usize, 0), countOp(lowered_plain.mir_func, .rotl));
    try std.testing.expectEqual(@as(usize, 1), countOp(lowered_plain.mir_func, .or_));

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{});
    const I64Fn = *const fn (i64) callconv(.c) i64;
    const I32Fn = *const fn (i32) callconv(.c) i32;
    const rot64_jit = try lookupFunction(I64Fn, &jit, "rot64");
    const rot32_jit = try lookupFunction(I32Fn, &jit, "rot32");
    const plain_jit = try lookupFunction(I64Fn, &jit, "plain_or");
    for ([_]i64{ 0, 1, -1, 0x0123456789abcdef, std.math.minInt(i64) }) |x| {
        const expected = try interp.evalFunction(std.testing.allocator, rot64_fn, &.{
            .{ .ty = i64_ty, .bits = @as(u64, @bitCast(x)) },
        });
        try std.testing.expectEqual(@as(i64, @bitCast(@as(u64, @truncate(expected.bits)))), rot64_jit(x));

        const plain_expected = try interp.evalFunction(std.testing.allocator, plain_or_fn, &.{
            .{ .ty = i64_ty, .bits = @as(u64, @bitCast(x)) },
        });
        try std.testing.expectEqual(@as(i64, @bitCast(@as(u64, @truncate(plain_expected.bits)))), plain_jit(x));
    }
    for ([_]i32{ 0, 1, -1, 0x12345678, std.math.minInt(i32) }) |x| {
        const expected = try interp.evalFunction(std.testing.allocator, rot32_fn, &.{
            .{ .ty = i32_ty, .bits = @as(u32, @bitCast(x)) },
        });
        try std.testing.expectEqual(@as(i32, @bitCast(@as(u32, @truncate(expected.bits)))), rot32_jit(x));
    }
}
