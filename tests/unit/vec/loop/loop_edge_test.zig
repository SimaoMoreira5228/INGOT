const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const interp = @import("../../../../src/interp/mod.zig");
const support = @import("loop_test_support.zig");
const vec_unit = @import("vec_unit");

const alloc = std.testing.allocator;
const parseValid = support.parseValid;
const optimizeCheckedWithUnit = support.optimizeCheckedWithUnit;
const replaceAll = support.replaceAll;
const countVectorValues = support.countVectorValues;
const countVectorOp = support.countVectorOp;
const evalArgs = support.evalArgs;
const expectSameResult = support.expectSameResult;

const widths_64 = [_]u16{64};

const narrow_unit = vec_unit.VecUnit{
    .name = "test-loop-narrow",
    .lanes = support.test_unit.lanes,
    .total_widths = &widths_64,
    .partial = false,
    .ops = support.test_unit.ops,
};

const empty_unit = vec_unit.VecUnit{
    .name = "test-loop-empty",
    .lanes = &.{},
    .total_widths = &.{},
    .partial = false,
    .ops = &.{},
};

fn expectNoVectors(module: *ir.Module) !void {
    const kernel = module.findFunction("kernel") orelse module.findFunction("alias_kernel") orelse return error.MissingFunction;
    try std.testing.expectEqual(@as(usize, 0), countVectorValues(kernel));
}

fn checkVariant(body_transform: []const support.Replacement, append: []const u8, unit: *const vec_unit.VecUnit) !void {
    const base = try support.buildI32ElementSource(alloc);
    defer alloc.free(base);
    const transformed = try replaceAll(alloc, base, body_transform);
    defer alloc.free(transformed);
    const source = if (append.len == 0) try alloc.dupe(u8, transformed) else try std.fmt.allocPrint(alloc, "{s}\n{s}\n", .{ transformed, append });
    defer alloc.free(source);

    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseValid(&ctx, source);
    try optimizeCheckedWithUnit(module, 3, unit);
    try expectNoVectors(module);
}

const call_helper =
    \\func @helper() -> void {
    \\entry:
    \\  ret
    \\}
;

test "loop vectorizer rejects calls multiple exits and noncontiguous accesses" {
    try checkVariant(&.{
        .{ .needle = "  store.i32 %pout, %res, align 4\n  br latch", .text = "  call @helper()\n  store.i32 %pout, %res, align 4\n  br latch" },
    }, call_helper, &support.test_unit);

    try checkVariant(&.{
        .{ .needle = "  br latch\nlatch:", .text = "  %one32 = const.i32 1\n  %cond2 = icmp.slt.i32 %k, %one32\n  brif %cond2, latch, extra_exit\nlatch:" },
        .{ .needle = "exit:\n  ret", .text = "extra_exit:\n  ret\nexit:\n  ret" },
    }, "", &support.test_unit);

    try checkVariant(&.{
        .{ .needle = "shl.i64 %i, 2", .text = "shl.i64 %i, 3" },
    }, "", &support.test_unit);
}

test "loop vectorizer rejects volatile and secret operations" {
    try checkVariant(&.{
        .{ .needle = "%v = load.i32 %pin, align 4", .text = "%v = load.i32 %pin, align 4, volatile" },
    }, "", &support.test_unit);

    try checkVariant(&.{
        .{ .needle = "%res = add.i32 %v, %k", .text = "secret %res = add.i32 %v, %k" },
    }, "", &support.test_unit);
}

test "loop vectorizer accepts wrap flags and drops them" {
    const base = try support.buildI32ElementSource(alloc);
    defer alloc.free(base);
    const source = try replaceAll(alloc, base, &.{
        .{ .needle = "%res = add.i32 %v, %k", .text = "%res = add.i32 %v, %k, nsw" },
        .{ .needle = "shl.i64 %i, 2", .text = "shl.i64 %i, 2, nuw" },
    });
    defer alloc.free(source);

    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseValid(&ctx, source);
    try optimizeCheckedWithUnit(module, 3, &support.test_unit);

    const kernel = module.findFunction("kernel").?;
    var vector_adds: usize = 0;
    for (kernel.blocks.items) |block| {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            if (value.op != .add or !value.ty.isVector()) continue;
            try std.testing.expect(!value.flags.nsw);
            vector_adds += 1;
        }
    }
    try std.testing.expect(vector_adds > 0);
}

const nested_body =
    \\func @kernel(%n: i64) -> void {
    \\entry:
    \\  %out = global.addr @out
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  %value = const.i32 1
    \\  br outer(%zero)
    \\outer(%i: i64):
    \\  %outer_cond = icmp.slt.i64 %i, %n
    \\  brif %outer_cond, outer_body, outer_exit
    \\outer_body:
    \\  br inner(%zero)
    \\inner(%j: i64):
    \\  %inner_cond = icmp.slt.i64 %j, %n
    \\  brif %inner_cond, inner_body, inner_done
    \\inner_body:
    \\  %off = shl.i64 %j, 2
    \\  %p = ptradd %out, %off
    \\  store.i32 %p, %value, align 4
    \\  %next_j = add.i64 %j, %one
    \\  br inner(%next_j)
    \\inner_done:
    \\  %next_i = add.i64 %i, %one
    \\  br outer(%next_i)
    \\outer_exit:
    \\  ret
    \\}
    \\
;

const iv_data_body =
    \\func @kernel(%n: i64) -> i64 {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%zero, %zero)
    \\loop(%i: i64, %acc: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, exit(%acc)
    \\body:
    \\  %off = shl.i64 %i, 3
    \\  %pin = ptradd %in, %off
    \\  %v = load.i64 %pin, align 8
    \\  %bias = add.i64 %v, %i
    \\  %next_acc = add.i64 %acc, %bias
    \\  %pout = ptradd %out, %off
    \\  store.i64 %pout, %next_acc, align 8
    \\  br latch
    \\latch:
    \\  %next_i = add.i64 %i, %one
    \\  br loop(%next_i, %next_acc)
    \\exit(%r: i64):
    \\  ret %r
    \\}
    \\
;

test "loop vectorizer takes inner loops and rejects induction data uses" {
    const zeroes = try alloc.alloc(u8, 32);
    defer alloc.free(zeroes);
    @memset(zeroes, 0);

    const nested_source = try support.buildSource(alloc, "v8xi32", zeroes, "v8xi32", zeroes, nested_body);
    defer alloc.free(nested_source);
    var nested_ctx = try ir.Context.init(alloc);
    defer nested_ctx.deinit();
    const nested = try parseValid(&nested_ctx, nested_source);
    try optimizeCheckedWithUnit(nested, 3, &support.test_unit);
    try std.testing.expect(countVectorOp(nested.findFunction("kernel").?, .store) > 0);

    const in_bytes = try support.i64Bytes(alloc, &.{ 1, 2, 3, 4 });
    defer alloc.free(in_bytes);
    const out_bytes = try alloc.alloc(u8, 32);
    defer alloc.free(out_bytes);
    @memset(out_bytes, 0);
    const iv_source = try support.buildSource(alloc, "v4xi64", in_bytes, "v4xi64", out_bytes, iv_data_body);
    defer alloc.free(iv_source);
    var iv_ctx = try ir.Context.init(alloc);
    defer iv_ctx.deinit();
    const iv = try parseValid(&iv_ctx, iv_source);
    try optimizeCheckedWithUnit(iv, 3, &support.test_unit);
    try expectNoVectors(iv);
}

test "loop vectorizer uses 64-bit fallback and rejects empty VecUnit" {
    const source = try support.buildI32ElementSource(alloc);
    defer alloc.free(source);

    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseValid(&orig_ctx, source);
    const opt = try parseValid(&opt_ctx, source);
    try optimizeCheckedWithUnit(opt, 3, &narrow_unit);

    const kernel = opt.findFunction("kernel").?;
    try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .load));
    try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .store));
    try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .add));
    var vector_load: ?*ir.Value = null;
    for (kernel.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op == .load and value.ty.isVector()) vector_load = value;
        }
    }
    const loaded = vector_load orelse return error.MissingVectorLoad;
    try std.testing.expectEqual(@as(u32, 64), loaded.ty.totalBits());
    try std.testing.expectEqual(@as(u32, 2), loaded.ty.lanes);

    const ns = [_]i64{ 0, 1, 2, 3, 4, 5, 7, 8 };
    for (ns) |n| {
        const orig_args = [_]interp.Result{
            support.intArg(try orig_ctx.typeInt(64), n),
            support.intArg(try orig_ctx.typeInt(32), 3),
        };
        const opt_args = [_]interp.Result{
            support.intArg(try opt_ctx.typeInt(64), n),
            support.intArg(try opt_ctx.typeInt(32), 3),
        };
        const before = try evalArgs(orig, "wrapper", &orig_args);
        defer before.deinit(alloc);
        const after = try evalArgs(opt, "wrapper", &opt_args);
        defer after.deinit(alloc);
        try expectSameResult(before, after);
    }

    var empty_ctx = try ir.Context.init(alloc);
    defer empty_ctx.deinit();
    const empty_module = try parseValid(&empty_ctx, source);
    try optimizeCheckedWithUnit(empty_module, 3, &empty_unit);
    try expectNoVectors(empty_module);
}

const i32_iv_body =
    \\func @kernel(%n: i32, %k: i32) -> void {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %zero = const.i32 0
    \\  %one = const.i32 1
    \\  br loop(%zero)
    \\loop(%i: i32):
    \\  %cond = icmp.slt.i32 %i, %n
    \\  brif %cond, body, exit
    \\body:
    \\  %idx = sext.i64 %i
    \\  %off = shl.i64 %idx, 2
    \\  %pin = ptradd %in, %off
    \\  %v = load.i32 %pin, align 4
    \\  %res = add.i32 %v, %k
    \\  %pout = ptradd %out, %off
    \\  store.i32 %pout, %res, align 4
    \\  br latch
    \\latch:
    \\  %next = add.i32 %i, %one
    \\  br loop(%next)
    \\exit:
    \\  ret
    \\}
    \\func @wrapper(%n: i32, %k: i32) -> i32 {
    \\entry:
    \\  call @kernel(%n, %k)
    \\  %out = global.addr @out
    \\  %zero = const.i32 0
    \\  %one = const.i32 1
    \\  %eight = const.i32 8
    \\  %init = const.i32 0
    \\  br loop(%zero, %init)
    \\loop(%i: i32, %acc: i32):
    \\  %cond = icmp.slt.i32 %i, %eight
    \\  brif %cond, body, exit(%acc)
    \\body:
    \\  %idx = sext.i64 %i
    \\  %off = shl.i64 %idx, 2
    \\  %p = ptradd %out, %off
    \\  %v = load.i32 %p, align 4
    \\  %next_acc = add.i32 %acc, %v
    \\  br latch
    \\latch:
    \\  %next = add.i32 %i, %one
    \\  br loop(%next, %next_acc)
    \\exit(%r: i32):
    \\  ret %r
    \\}
    \\
;

test "loop vectorizer handles narrow induction with sign extension" {
    const in_bytes = try support.i32Bytes(alloc, &.{ 3, -5, 7, 11, -13, 17, 19, 23 });
    defer alloc.free(in_bytes);
    const out_bytes = try alloc.alloc(u8, in_bytes.len);
    defer alloc.free(out_bytes);
    @memset(out_bytes, 0);
    const source = try support.buildSource(alloc, "v8xi32", in_bytes, "v8xi32", out_bytes, i32_iv_body);
    defer alloc.free(source);

    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseValid(&orig_ctx, source);
    const opt = try parseValid(&opt_ctx, source);
    try optimizeCheckedWithUnit(opt, 3, &support.test_unit);

    const kernel = opt.findFunction("kernel").?;
    try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .load));
    try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .store));

    const ns = [_]i32{ 0, 1, 2, 3, 4, 5, 7, 8 };
    for (ns) |n| {
        const orig_args = [_]interp.Result{
            support.intArg(try orig_ctx.typeInt(32), n),
            support.intArg(try orig_ctx.typeInt(32), 3),
        };
        const opt_args = [_]interp.Result{
            support.intArg(try opt_ctx.typeInt(32), n),
            support.intArg(try opt_ctx.typeInt(32), 3),
        };
        const before = try evalArgs(orig, "wrapper", &orig_args);
        defer before.deinit(alloc);
        const after = try evalArgs(opt, "wrapper", &opt_args);
        defer after.deinit(alloc);
        try expectSameResult(before, after);
    }
}

const range_guard_template =
    \\func @kernel(%n: i64, %init: i32) -> i32 {
    \\entry:
    \\  %base = global.addr @in
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%zero, %init)
    \\loop(%i: i64, %acc: i32):
    \\  %cond = icmp.@PRED@.i64 %i, %n
    \\  brif %cond, body, exit(%acc)
    \\body:
    \\  %off = shl.i64 %i, 2
    \\  %p = ptradd %base, %off
    \\  %v = load.i32 %p, align 4
    \\  %next_acc = add.i32 %acc, %v
    \\  br latch
    \\latch:
    \\  %next_i = add.i64 %i, %one
    \\  br loop(%next_i, %next_acc)
    \\exit(%r: i32):
    \\  ret %r
    \\}
    \\
;

test "loop vectorizer range guard preserves signed and unsigned boundaries" {
    const values = try support.i32Bytes(alloc, &.{
        3, -5, 7, 11, -13, 17, 19, 23, 29, -31, 37, 41, -43, 47, 53, 59,
    });
    defer alloc.free(values);
    const out_bytes = try alloc.alloc(u8, values.len);
    defer alloc.free(out_bytes);
    @memset(out_bytes, 0);

    const cases = [_]struct {
        pred: []const u8,
        ns: []const i64,
    }{
        .{ .pred = "slt", .ns = &.{ 0, 1, 2, 3, 4, 5, 7, 8, 15, -1, std.math.minInt(i64) } },
        .{ .pred = "sle", .ns = &.{ 0, 1, 2, 3, 4, 5, 7, 8, 15, -1, std.math.minInt(i64) } },
        .{ .pred = "ult", .ns = &.{ 0, 1, 2, 3, 4, 5, 7, 8, 15 } },
        .{ .pred = "ule", .ns = &.{ 0, 1, 2, 3, 4, 5, 7, 8, 15 } },
    };

    for (cases) |case| {
        const body = try support.replaceAll(alloc, range_guard_template, &.{
            .{ .needle = "@PRED@", .text = case.pred },
        });
        defer alloc.free(body);
        const source = try support.buildSource(alloc, "v16xi32", values, "v16xi32", out_bytes, body);
        defer alloc.free(source);

        var orig_ctx = try ir.Context.init(alloc);
        defer orig_ctx.deinit();
        var opt_ctx = try ir.Context.init(alloc);
        defer opt_ctx.deinit();
        const orig = try parseValid(&orig_ctx, source);
        const opt = try parseValid(&opt_ctx, source);
        try optimizeCheckedWithUnit(opt, 3, &support.test_unit);

        const kernel = opt.findFunction("kernel").?;
        try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .load));
        try std.testing.expect(countVectorOp(kernel, .add) >= 1);

        for (case.ns) |n| {
            for ([_]i32{ 0, 5, -7 }) |init| {
                const orig_args = [_]interp.Result{
                    support.intArg(try orig_ctx.typeInt(64), n),
                    support.intArg(try orig_ctx.typeInt(32), init),
                };
                const opt_args = [_]interp.Result{
                    support.intArg(try opt_ctx.typeInt(64), n),
                    support.intArg(try opt_ctx.typeInt(32), init),
                };
                const before = try evalArgs(orig, "kernel", &orig_args);
                defer before.deinit(alloc);
                const after = try evalArgs(opt, "kernel", &opt_args);
                defer after.deinit(alloc);
                try expectSameResult(before, after);
            }
        }
    }
}
