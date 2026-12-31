const std = @import("std");
const encode = @import("x86_64_gen");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const optimize = @import("../../../../src/opt/mod.zig");
const Jit = @import("../../../../src/jit/mod.zig").Jit;

const alloc = std.testing.allocator;

fn countOp(func: *ir.Function, op: ir.Op) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |v| : (cur = v.next) {
            if (v.op == op) count += 1;
        }
    }
    return count;
}

const source =
    \\module @m {
    \\func @fields(%a: i64, %b: i32) -> i64 {
    \\entry:
    \\  %s = alloca.i64 2, align 8
    \\  %eight = const.i64 8
    \\  %twelve = const.i64 12
    \\  %p = ptradd %s, %eight
    \\  %q = ptradd %s, %twelve
    \\  store.i64 %s, %a, align 8
    \\  store.i32 %p, %b, align 4
    \\  store.i32 %q, 5, align 4
    \\  %x = load.i64 %s, align 8
    \\  %y = load.i32 %p, align 4
    \\  %z = load.i32 %q, align 4
    \\  %w = add.i32 %y, %z
    \\  %e = sext.i64 %w
    \\  %r = add.i64 %x, %e
    \\  ret %r
    \\}
    \\func @overlapping(%a: i64, %b: i32) -> i64 {
    \\entry:
    \\  %s = alloca.i64, align 8
    \\  %four = const.i64 4
    \\  %p = ptradd %s, %four
    \\  store.i64 %s, %a, align 8
    \\  store.i32 %p, %b, align 4
    \\  %x = load.i64 %s, align 8
    \\  ret %x
    \\}
    \\func @packed_fields(%a: i64, %b: i32) -> i64 {
    \\entry:
    \\  %s = alloca.i64 2, align 8
    \\  %out = alloca.i64, align 8
    \\  %one = const.i64 1
    \\  %two = const.i64 2
    \\  %four = const.i64 4
    \\  %eight = const.i64 8
    \\  store.i64 %s, %a, align 8
    \\  %p1 = ptradd %s, %one
    \\  %p2 = ptradd %s, %two
    \\  %p4 = ptradd %s, %four
    \\  %low = load.i8 %s, align 1
    \\  %half = load.i16 %p2, align 2
    \\  %float = load.f32 %p4, align 4
    \\  %byte = load.i8 %p1, align 1
    \\  %doubled = fadd.f32 %float, %float
    \\  %o4 = ptradd %out, %four
    \\  %o2 = ptradd %out, %two
    \\  store.f32 %o4, %doubled, align 4
    \\  store.i8 %out, %byte, align 1
    \\  store.i16 %o2, %half, align 2
    \\  %o1 = ptradd %out, %one
    \\  store.i8 %o1, %low, align 1
    \\  %x = load.i64 %out, align 8
    \\  ret %x
    \\}
    \\func @lanes(%a: i64, %b: i32) -> i64 {
    \\entry:
    \\  %s = alloca.i64, align 8
    \\  %t = alloca.i64, align 8
    \\  %four = const.i64 4
    \\  %p = ptradd %s, %four
    \\  %f = bitcast.f32 %b
    \\  store.f32 %s, %f, align 4
    \\  store.f32 %p, %f, align 4
    \\  %v = load.v2xf32 %s, align 8
    \\  store.v2xf32 %t, %v, align 8
    \\  %x = load.i64 %t, align 8
    \\  %r = xor.i64 %x, %a
    \\  ret %r
    \\}
    \\func @moves(%a: i64, %b: i32) -> i64 {
    \\entry:
    \\  %s = alloca.i64 4, align 8
    \\  %fill = const.i64 32
    \\  %seven = const.i64 7
    \\  %three = const.i64 3
    \\  %fifteen = const.i64 15
    \\  %sixteen = const.i64 16
    \\  %m = call.ptr @memset(%s, %b, %fill)
    \\  store.i64 %s, %a, align 8
    \\  %to = ptradd %s, %three
    \\  %n = call.ptr @memmove(%to, %s, %fifteen)
    \\  %high = ptradd %s, %sixteen
    \\  %c = call.ptr @memcpy(%high, %s, %seven)
    \\  %x = load.i64 %to, align 1
    \\  %y = load.i64 %high, align 8
    \\  %r = xor.i64 %x, %y
    \\  ret %r
    \\}
    \\}
;

test "aggregates are split and small memory calls expanded without changing results" {
    const Fn = *const fn (u64, u32) callconv(.c) u64;
    const names = [_][:0]const u8{ "fields", "overlapping", "moves", "packed_fields", "lanes" };
    const inputs = [_]struct { u64, u32 }{ .{ 1, 2 }, .{ 0x1122334455667788, 0xffffffff }, .{ std.math.maxInt(u64), 0x1a5 } };
    var expected: [names.len][inputs.len]u64 = undefined;
    for ([_]u8{ 0, 2 }) |level| {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const module = try text.parseModule(alloc, &ctx, source);
        try verifier.verifyModule(alloc, module);
        var jit = Jit.init(alloc);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = level });
        for (names, 0..) |name, i| {
            const function: Fn = @ptrCast(@alignCast(jit.lookup(name).?));
            for (inputs, 0..) |input, j| {
                if (level == 0) {
                    expected[i][j] = function(input[0], input[1]);
                } else {
                    try std.testing.expectEqual(expected[i][j], function(input[0], input[1]));
                }
            }
        }
    }

    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    try optimize.optimizeModuleWithOptions(alloc, module, 2, .{ .unaligned_memory = true });
    try verifier.verifyModule(alloc, module);
    try std.testing.expectEqual(@as(usize, 0), countOp(module.findFunction("fields").?, .alloca));
    for ([_][]const u8{ "overlapping", "packed_fields", "lanes" }) |name| {
        try std.testing.expectEqual(@as(usize, 0), countOp(module.findFunction(name).?, .alloca));
    }
    try std.testing.expectEqual(@as(usize, 0), countOp(module.findFunction("moves").?, .call));
}

test "comparing a truth value with zero folds into the comparison" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx,
        \\module @m {
        \\func @f(%a: i32, %b: i32) -> i1 {
        \\entry:
        \\  %c = icmp.slt.i32 %a, %b
        \\  %w = zext.i32 %c
        \\  %zero = const.i32 0
        \\  %t = icmp.ne.i32 %w, %zero
        \\  %f = const.i1 0
        \\  %n = icmp.eq.i1 %t, %f
        \\  ret %n
        \\}
        \\}
    );
    try optimize.optimizeModule(alloc, module, 2);
    try verifier.verifyModule(alloc, module);
    const func = module.findFunction("f").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(func, .icmp));
    try std.testing.expectEqual(@as(usize, 0), countOp(func, .zext));
}

const indexed_source =
    \\module @m {
    \\func @indexed(%a: i64, %b: i64) -> i64 {
    \\entry:
    \\  %s = alloca.i64 4, align 8
    \\  %zero = const.i64 0
    \\  %o8 = const.i64 8
    \\  %o16 = const.i64 16
    \\  %o24 = const.i64 24
    \\  %tag = ptradd %s, %o8
    \\  %history = ptradd %s, %o16
    \\  %second = ptradd %s, %o24
    \\  store.i64 %s, %zero, align 8
    \\  store.i64 %tag, %zero, align 8
    \\  store.i64 %history, %a, align 8
    \\  store.i64 %second, %b, align 8
    \\  %one = const.i64 1
    \\  %i = and.i64 %a, %one
    \\  %eight = const.i64 8
    \\  %off = mul.i64 %i, %eight
    \\  %at = ptradd %history, %off, inrange(end)
    \\  %picked = load.i64 %at, align 8
    \\  store.i64 %s, %picked, align 8
    \\  %low = load.i32 %tag, align 4
    \\  %wide = zext.i64 %low
    \\  %sum = load.i64 %s, align 8
    \\  %first = load.i64 %history, align 8
    \\  %t = add.i64 %sum, %wide
    \\  %r = add.i64 %t, %first
    \\  ret %r
    \\}
    \\}
;

test "a variable index inside a bounded array leaves the other fields to be split" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, indexed_source);
    try optimize.optimizeModule(alloc, module, 2);
    try verifier.verifyModule(alloc, module);
    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);
    const func = module.findFunction("indexed").?;
    errdefer std.debug.print("{s}\n", .{printed});
    try std.testing.expectEqual(@as(usize, 1), countOp(func, .alloca));
    try std.testing.expect(countOp(func, .load) <= 2);
    try std.testing.expect(countOp(func, .store) <= 2);

    var jit_ctx = try ir.Context.init(alloc);
    defer jit_ctx.deinit();
    var jit = Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(try text.parseModule(alloc, &jit_ctx, indexed_source), .{ .opt_level = 2 });
    const run: *const fn (i64, i64) callconv(.c) i64 = @ptrCast(@alignCast(jit.lookup("indexed").?));
    try std.testing.expectEqual(@as(i64, 20), run(10, 20));
    try std.testing.expectEqual(@as(i64, 33), run(11, 22));
}

test "an indexed address that leaves the function keeps the object whole" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx,
        \\module @m {
        \\func @f(%i: i64) -> i64 {
        \\entry:
        \\  %s = alloca.i64 4, align 8
        \\  %o16 = const.i64 16
        \\  %history = ptradd %s, %o16
        \\  store.i64 %s, %i, align 8
        \\  %at = ptradd %history, %i, inrange(end)
        \\  call.void @use(%at)
        \\  %r = load.i64 %s, align 8
        \\  ret %r
        \\}
        \\}
    );
    try optimize.optimizeModule(alloc, module, 2);
    try verifier.verifyModule(alloc, module);
    const func = module.findFunction("f").?;
    try std.testing.expectEqual(@as(usize, 1), countOp(func, .load));
}

test "an array updated as vectors and read as its elements leaves memory" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx,
        \\module @m {
        \\func @f(%a: i64, %b: i64) -> i64 {
        \\entry:
        \\  %s = alloca.i64 4, align 16
        \\  %eight = const.i64 8
        \\  %high = const.i64 16
        \\  %last = const.i64 24
        \\  %p1 = ptradd %s, %eight
        \\  %p2 = ptradd %s, %high
        \\  %p3 = ptradd %s, %last
        \\  store.i64 %s, %a, align 8
        \\  store.i64 %p1, %b, align 8
        \\  store.i64 %p2, 3, align 8
        \\  store.i64 %p3, 4, align 8
        \\  %low = load.v2xi64 %s, align 16
        \\  %top = load.v2xi64 %p2, align 16
        \\  %twice = add.v2xi64 %low, %low
        \\  store.v2xi64 %s, %twice, align 16
        \\  store.v2xi64 %p2, %top, align 16
        \\  %view = load.v4xi32 %p2, align 16
        \\  store.v4xi32 %p2, %view, align 16
        \\  %w = load.i64 %s, align 8
        \\  %x = load.i64 %p1, align 8
        \\  %y = load.i64 %p2, align 8
        \\  %z = load.i64 %p3, align 8
        \\  %ten = const.i64 10
        \\  %r0 = mul.i64 %w, %ten
        \\  %r1 = add.i64 %r0, %x
        \\  %r2 = mul.i64 %r1, %ten
        \\  %r3 = add.i64 %r2, %y
        \\  %r4 = mul.i64 %r3, %ten
        \\  %r5 = add.i64 %r4, %z
        \\  ret %r5
        \\}
        \\}
    );
    try verifier.verifyModule(alloc, module);
    try optimize.optimizeModule(alloc, module, 2);
    try verifier.verifyModule(alloc, module);
    const func = module.findFunction("f").?;
    try std.testing.expectEqual(0, countOp(func, .alloca));
    try std.testing.expectEqual(0, countOp(func, .load));

    var jit = Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = 2 });
    const run: *const fn (i64, i64) callconv(.c) i64 = @ptrCast(@alignCast(jit.lookup("f").?));
    try std.testing.expectEqual(2434, run(1, 2));
}

test "a copy between pointers moves sixteen bytes at a time" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx,
        \\func @copy(%to: ptr, %from: ptr) -> void {
        \\entry:
        \\  %n = const.i64 40
        \\  call.void @memcpy(%to, %from, %n)
        \\  ret
        \\}
    );
    const options = optimize.Options{ .unaligned_memory = true, .unit = encode.findVecUnit("sse") };
    try optimize.optimizeModuleWithOptions(alloc, module, 2, options);
    try verifier.verifyModule(alloc, module);

    var wide: usize = 0;
    const func = module.findFunction("copy").?;
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            wide += @intFromBool(value.op == .load and value.ty.kind == .vector);
        }
    }
    try std.testing.expectEqual(@as(usize, 2), wide);
    try std.testing.expectEqual(@as(usize, 3), countOp(func, .load));
}
