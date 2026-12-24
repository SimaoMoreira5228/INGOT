const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const types = @import("../../../../src/ir/types.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const debug_info = @import("../../../../src/emit/dwarf/debug_info.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");
const codegen = @import("../../../../src/backend/x86_64/mod.zig");
const mir_codegen = @import("../../../../src/backend/x86_64/mir/codegen.zig");
const mir_lower = @import("../../../../src/mir/lower/mod.zig");
const mir_config = @import("../../../../src/backend/x86_64/mir/config.zig");
const encode = @import("x86_64_gen");

const gpa = std.testing.allocator;
const Jit = jit_mod.Jit;
const Type = types.Type;
const Result = interp.Result;

fn parseValid(ctx: *ir.Context, source: []const u8) !*ir.Module {
    const module = try text.parseModule(gpa, ctx, source);
    try verifier.verifyModule(gpa, module);
    return module;
}

fn lookupFunction(comptime Fn: type, jit: *Jit, name: []const u8) !Fn {
    const raw = jit.lookup(name) orelse return error.TestUnexpectedResult;
    return @ptrCast(@alignCast(raw));
}

fn expectCompileUnsupported(source: []const u8) !void {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try parseValid(&ctx, source);
    try std.testing.expectError(error.Unsupported, codegen.compileModule(gpa, module, .{}));
}

fn intArg(ty: *const Type, value: i128) Result {
    return Result.fromInt(ty, value);
}

fn floatArg(ty: *const Type, value: u64) Result {
    return Result.fromFloat(ty, value);
}

const vector_support_source =
    \\func @vec_int_local(%x: i32) -> i32 {
    \\  entry:
    \\    %a = splat.v4xi32 %x
    \\    %one = const.i32 1
    \\    %s = splat.v4xi32 %one
    \\    %sum = add.v4xi32 %a, %s
    \\    %lane = extract.2 %sum
    \\    ret %lane
    \\}
    \\func @vec_float_local(%x: f32) -> f32 {
    \\  entry:
    \\    %a = splat.v4xf32 %x
    \\    %b = fadd.v4xf32 %a, %a
    \\    %c = fneg.v4xf32 %b
    \\    %d = fabs.v4xf32 %c
    \\    %lane = extract.1 %d
    \\    ret %lane
    \\}
    \\func @vec_mem_local(%x: i32) -> i32 {
    \\  entry:
    \\    %slot = alloca.v4xi32, align 4
    \\    %a = splat.v4xi32 %x
    \\    store.v4xi32 %slot, %a, align 4
    \\    %b = load.v4xi32 %slot, align 4
    \\    %lane = extract.0 %b
    \\    ret %lane
    \\}
    \\func @vec_v2_local(%x: i64) -> i64 {
    \\  entry:
    \\    %a = splat.v2xi64 %x
    \\    %sum = add.v2xi64 %a, %a
    \\    %lane = extract.1 %sum
    \\    ret %lane
    \\}
    \\func @vec_param(%a: v4xi32) -> i32 {
    \\  entry:
    \\    %lane = extract.0 %a
    \\    ret %lane
    \\}
    \\func @vec_ret(%x: i32) -> v4xi32 {
    \\  entry:
    \\    %a = splat.v4xi32 %x
    \\    ret %a
    \\}
    \\func @vec_callee(%a: v4xi32) -> i32 {
    \\  entry:
    \\    %lane = extract.0 %a
    \\    ret %lane
    \\}
    \\func @vec_caller(%p: ptr) -> i32 {
    \\  entry:
    \\    %a = load.v4xi32 %p, align 4
    \\    %r = call.i32 @vec_callee(%a)
    \\    ret %r
    \\}
    \\func @vec_udiv(%a: v4xi32, %b: v4xi32) -> v4xi32 {
    \\  entry:
    \\    %r = udiv.v4xi32 %a, %b
    \\    ret %r
    \\}
    \\func @vec_icmp(%a: v4xi32, %b: v4xi32) -> v4xi1 {
    \\  entry:
    \\    %r = icmp.slt.v4xi32 %a, %b
    \\    ret %r
    \\}
    \\func @vec_select(%a: v4xi32, %b: v4xi32, %c: v4xi1) -> v4xi32 {
    \\  entry:
    \\    %r = select %c, %a, %b
    \\    ret %r
    \\}
    \\func @vec_wide(%x: i32) -> i32 {
    \\  entry:
    \\    %a = splat.v8xi32 %x
    \\    %lane = extract.0 %a
    \\    ret %lane
    \\}
    \\
;

test "x86 mir supports local fixed vectors and rejects unsupported vector forms" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try parseValid(&ctx, vector_support_source);

    try std.testing.expect(mir_codegen.supports(module.findFunction("vec_int_local").?));
    try std.testing.expect(mir_codegen.supports(module.findFunction("vec_float_local").?));
    try std.testing.expect(mir_codegen.supports(module.findFunction("vec_mem_local").?));
    try std.testing.expect(mir_codegen.supports(module.findFunction("vec_v2_local").?));

    try std.testing.expect(!mir_codegen.supports(module.findFunction("vec_param").?));
    try std.testing.expect(!mir_codegen.supports(module.findFunction("vec_ret").?));
    try std.testing.expect(!mir_codegen.supports(module.findFunction("vec_caller").?));
    try std.testing.expect(!mir_codegen.supports(module.findFunction("vec_udiv").?));
    try std.testing.expect(!mir_codegen.supports(module.findFunction("vec_icmp").?));
    try std.testing.expect(!mir_codegen.supports(module.findFunction("vec_select").?));
    try std.testing.expect(!mir_codegen.supports(module.findFunction("vec_wide").?));

    const local_fn = module.findFunction("vec_int_local").?;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const lowered = try mir_lower.lower(arena_state.allocator(), local_fn, &mir_config.lower_config);
    try std.testing.expect(lowered.blocks.len > 0);
}

test "x86 vector signatures and unsupported ops fail compilation cleanly" {
    try expectCompileUnsupported(
        \\func @f(%a: v4xi32) -> i32 {
        \\  entry:
        \\    %x = extract.0 %a
        \\    ret %x
        \\}
    );
    try expectCompileUnsupported(
        \\func @f(%x: i32) -> v4xi32 {
        \\  entry:
        \\    %a = splat.v4xi32 %x
        \\    ret %a
        \\}
    );
    try expectCompileUnsupported(
        \\func @callee(%a: v4xi32) -> i32 {
        \\  entry:
        \\    %x = extract.0 %a
        \\    ret %x
        \\}
        \\func @caller(%p: ptr) -> i32 {
        \\  entry:
        \\    %a = load.v4xi32 %p, align 4
        \\    %r = call.i32 @callee(%a)
        \\    ret %r
        \\}
    );
    try expectCompileUnsupported(
        \\func @f(%x: i32) -> i32 {
        \\  entry:
        \\    %a = splat.v4xi32 %x
        \\    %b = splat.v4xi32 %x
        \\    %r = udiv.v4xi32 %a, %b
        \\    %lane = extract.0 %r
        \\    ret %lane
        \\}
    );
    try expectCompileUnsupported(
        \\func @f(%x: i32) -> i32 {
        \\  entry:
        \\    %a = splat.v4xi32 %x
        \\    %b = splat.v4xi32 %x
        \\    %c = icmp.slt.v4xi32 %a, %b
        \\    %r = select %c, %a, %b
        \\    %lane = extract.0 %r
        \\    ret %lane
        \\}
    );
    try expectCompileUnsupported(
        \\func @f(%x: i32) -> i32 {
        \\  entry:
        \\    %a = splat.v8xi32 %x
        \\    %lane = extract.0 %a
        \\    ret %lane
        \\}
    );
}

const int_vector_source =
    \\func @helper(%x: i32) -> i32 {
    \\  entry:
    \\    %one = const.i32 1
    \\    %r = add.i32 %x, %one
    \\    ret %r
    \\}
    \\func @int_ops(%x: i32, %y: i32) -> i32 {
    \\  entry:
    \\    %a = splat.v4xi32 %x
    \\    %b = splat.v4xi32 %y
    \\    %sum = add.v4xi32 %a, %b
    \\    %diff = sub.v4xi32 %sum, %b
    \\    %prod = mul.v4xi32 %diff, %b
    \\    %bits = xor.v4xi32 %prod, %a
    \\    %andv = and.v4xi32 %bits, %b
    \\    %orv = or.v4xi32 %andv, %a
    \\    %one = const.i32 1
    \\    %sh1 = splat.v4xi32 %one
    \\    %shl = shl.v4xi32 %orv, %sh1
    \\    %lshr = lshr.v4xi32 %shl, %sh1
    \\    %ashr = ashr.v4xi32 %lshr, %sh1
    \\    %inserted = insert.2.v4xi32 %ashr, %y
    \\    %shuffled = shuffle.v4xi32 %inserted, %sum, [0, 4, 2, 6]
    \\    %lane = extract.3 %shuffled
    \\    ret %lane
    \\}
    \\func @int_shift_var(%x: i32, %y: i32) -> i32 {
    \\  entry:
    \\    %a = splat.v4xi32 %x
    \\    %b = splat.v4xi32 %y
    \\    %shl = shl.v4xi32 %a, %b
    \\    %lshr = lshr.v4xi32 %shl, %b
    \\    %ashr = ashr.v4xi32 %a, %b
    \\    %mix = xor.v4xi32 %lshr, %ashr
    \\    %lane = extract.1 %mix
    \\    ret %lane
    \\}
    \\func @int_v2_32(%x: i32, %y: i32) -> i32 {
    \\  entry:
    \\    %a = splat.v2xi32 %x
    \\    %b = splat.v2xi32 %y
    \\    %sum = add.v2xi32 %a, %b
    \\    %prod = mul.v2xi32 %sum, %b
    \\    %one = const.i32 1
    \\    %sh = splat.v2xi32 %one
    \\    %shifted = shl.v2xi32 %prod, %sh
    \\    %lane = extract.1 %shifted
    \\    ret %lane
    \\}
    \\func @int_v2_64(%x: i64, %y: i64) -> i64 {
    \\  entry:
    \\    %a = splat.v2xi64 %x
    \\    %b = splat.v2xi64 %y
    \\    %sum = add.v2xi64 %a, %b
    \\    %diff = sub.v2xi64 %sum, %b
    \\    %prod = mul.v2xi64 %diff, %b
    \\    %bits = xor.v2xi64 %prod, %a
    \\    %andv = and.v2xi64 %bits, %b
    \\    %orv = or.v2xi64 %andv, %a
    \\    %one = const.i64 3
    \\    %sh = splat.v2xi64 %one
    \\    %shifted = shl.v2xi64 %orv, %sh
    \\    %logical = lshr.v2xi64 %shifted, %sh
    \\    %arith = ashr.v2xi64 %orv, %sh
    \\    %mix = xor.v2xi64 %logical, %arith
    \\    %lane = extract.1 %mix
    \\    ret %lane
    \\}
    \\func @int_mem(%x: i32, %y: i32) -> i32 {
    \\  entry:
    \\    %slot = alloca.v4xi32, align 4
    \\    %a = splat.v4xi32 %x
    \\    %b = splat.v4xi32 %y
    \\    %sum = add.v4xi32 %a, %b
    \\    store.v4xi32 %slot, %sum, align 4
    \\    %loaded = load.v4xi32 %slot, align 4
    \\    %inserted = insert.3.v4xi32 %loaded, %y
    \\    store.v4xi32 %slot, %inserted, align 4
    \\    %again = load.v4xi32 %slot, align 4
    \\    %shuffled = shuffle.v4xi32 %again, %sum, [7, 1, 5, 0]
    \\    %lane = extract.2 %shuffled
    \\    ret %lane
    \\}
    \\func @int_mem_v2(%x: i32, %y: i32) -> i32 {
    \\  entry:
    \\    %slot = alloca.v2xi32, align 4
    \\    %a = splat.v2xi32 %x
    \\    %b = splat.v2xi32 %y
    \\    %diff = sub.v2xi32 %a, %b
    \\    store.v2xi32 %slot, %diff, align 4
    \\    %loaded = load.v2xi32 %slot, align 4
    \\    %lane = extract.1 %loaded
    \\    ret %lane
    \\}
    \\func @int_loop(%n: i64) -> i32 {
    \\  entry:
    \\    %zero = const.i64 0
    \\    %one = const.i32 1
    \\    %start = splat.v4xi32 %one
    \\    br loop(%zero, %start)
    \\  loop(%i: i64, %acc: v4xi32):
    \\    %more = icmp.slt.i64 %i, %n
    \\    brif %more, body, exit(%acc)
    \\  body:
    \\    %next_acc = add.v4xi32 %acc, %acc
    \\    %step = const.i64 1
    \\    %next_i = add.i64 %i, %step
    \\    br loop(%next_i, %next_acc)
    \\  exit(%r: v4xi32):
    \\    %lane = extract.0 %r
    \\    ret %lane
    \\}
    \\func @int_branch(%x: i32, %y: i32, %c: i64) -> i32 {
    \\  entry:
    \\    %a = splat.v4xi32 %x
    \\    %b = splat.v4xi32 %y
    \\    %zero = const.i64 0
    \\    %cond = icmp.sgt.i64 %c, %zero
    \\    brif %cond, left, right
    \\  left:
    \\    br join(%a)
    \\  right:
    \\    br join(%b)
    \\  join(%v: v4xi32):
    \\    %lane = extract.2 %v
    \\    ret %lane
    \\}
    \\func @int_across_call(%x: i32) -> i32 {
    \\  entry:
    \\    %v = splat.v4xi32 %x
    \\    %lane = extract.0 %v
    \\    %called = call.i32 @helper(%lane)
    \\    %doubled = add.v4xi32 %v, %v
    \\    %other = extract.1 %doubled
    \\    %total = add.i32 %called, %other
    \\    ret %total
    \\}
    \\func @int_pressure(%x: i32) -> i32 {
    \\  entry:
    \\    %a0 = splat.v4xi32 %x
    \\    %a1 = add.v4xi32 %a0, %a0
    \\    %a2 = add.v4xi32 %a1, %a0
    \\    %a3 = add.v4xi32 %a2, %a1
    \\    %a4 = add.v4xi32 %a3, %a2
    \\    %a5 = add.v4xi32 %a4, %a3
    \\    %a6 = add.v4xi32 %a5, %a4
    \\    %a7 = add.v4xi32 %a6, %a5
    \\    %a8 = add.v4xi32 %a7, %a6
    \\    %a9 = add.v4xi32 %a8, %a7
    \\    %s0 = add.v4xi32 %a0, %a9
    \\    %s1 = add.v4xi32 %a1, %a8
    \\    %s2 = add.v4xi32 %a2, %a7
    \\    %s3 = add.v4xi32 %a3, %a6
    \\    %s4 = add.v4xi32 %a4, %a5
    \\    %t0 = add.v4xi32 %s0, %s1
    \\    %t1 = add.v4xi32 %s2, %s3
    \\    %t2 = add.v4xi32 %t0, %t1
    \\    %all = add.v4xi32 %t2, %s4
    \\    %lane = extract.3 %all
    \\    ret %lane
    \\}
    \\
;

test "x86 vector integer jit matches interpreter" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try parseValid(&ctx, int_vector_source);

    var jit = Jit.init(gpa);
    defer jit.deinit();
    try jit.addModule(module, .{});

    const i32_ty = try ctx.typeInt(32);
    const i64_ty = try ctx.typeInt(64);

    const Bin32Fn = *const fn (i32, i32) callconv(.c) i32;
    const int_ops = try lookupFunction(Bin32Fn, &jit, "int_ops");
    const shift_var = try lookupFunction(Bin32Fn, &jit, "int_shift_var");
    const v2_32 = try lookupFunction(Bin32Fn, &jit, "int_v2_32");
    const int_mem = try lookupFunction(Bin32Fn, &jit, "int_mem");
    const int_mem_v2 = try lookupFunction(Bin32Fn, &jit, "int_mem_v2");

    const pairs32 = [_][2]i32{
        .{ 3, 5 },
        .{ -7, 11 },
        .{ 0x12345678, 0x01020304 },
        .{ -1, 2 },
    };
    for (pairs32) |pair| {
        const raw_args = [_]Result{ intArg(i32_ty, pair[0]), intArg(i32_ty, pair[1]) };
        inline for (.{ "int_ops", "int_mem", "int_mem_v2" }) |name| {
            const func = module.findFunction(name).?;
            const interpreted = try interp.evalFunction(gpa, func, &raw_args);
            defer interpreted.deinit(gpa);
            const jit_fn = switch (comptime std.mem.eql(u8, name, "int_ops")) {
                true => int_ops,
                false => if (comptime std.mem.eql(u8, name, "int_mem")) int_mem else int_mem_v2,
            };
            const got = jit_fn(pair[0], pair[1]);
            const want: i32 = @bitCast(@as(u32, @truncate(interpreted.bits)));
            try std.testing.expectEqual(want, got);
        }
        const shift_func = module.findFunction("int_shift_var").?;
        const shift_bit = [_]Result{ intArg(i32_ty, pair[0]), intArg(i32_ty, pair[1] & 31) };
        const shift_interp = try interp.evalFunction(gpa, shift_func, &shift_bit);
        defer shift_interp.deinit(gpa);
        const shift_got = shift_var(pair[0], pair[1] & 31);
        const shift_want: i32 = @bitCast(@as(u32, @truncate(shift_interp.bits)));
        try std.testing.expectEqual(shift_want, shift_got);

        const v2_bit = [_]Result{ intArg(i32_ty, pair[0]), intArg(i32_ty, pair[1]) };
        const v2_interp = try interp.evalFunction(gpa, module.findFunction("int_v2_32").?, &v2_bit);
        defer v2_interp.deinit(gpa);
        const v2_got = v2_32(pair[0], pair[1]);
        const v2_want: i32 = @bitCast(@as(u32, @truncate(v2_interp.bits)));
        try std.testing.expectEqual(v2_want, v2_got);
    }

    const Bin64Fn = *const fn (i64, i64) callconv(.c) i64;
    const v2_64 = try lookupFunction(Bin64Fn, &jit, "int_v2_64");
    const pairs64 = [_][2]i64{
        .{ 7, 5 },
        .{ -9, 3 },
        .{ 0x123456789ABCDEF0, 0x0FEDCBA987654321 },
        .{ 1, 0 },
    };
    for (pairs64) |pair| {
        const args = [_]Result{ intArg(i64_ty, pair[0]), intArg(i64_ty, pair[1]) };
        const interpreted = try interp.evalFunction(gpa, module.findFunction("int_v2_64").?, &args);
        defer interpreted.deinit(gpa);
        const got = v2_64(pair[0], pair[1]);
        const want: i64 = @bitCast(@as(u64, @truncate(interpreted.bits)));
        try std.testing.expectEqual(want, got);
    }

    const Unary64Fn = *const fn (i64) callconv(.c) i32;
    const loop_fn = try lookupFunction(Unary64Fn, &jit, "int_loop");
    for ([_]i64{ 0, 1, 3, 7, 10 }) |n| {
        const args = [_]Result{intArg(i64_ty, n)};
        const interpreted = try interp.evalFunction(gpa, module.findFunction("int_loop").?, &args);
        defer interpreted.deinit(gpa);
        const got = loop_fn(n);
        const want: i32 = @bitCast(@as(u32, @truncate(interpreted.bits)));
        try std.testing.expectEqual(want, got);
    }

    const BranchFn = *const fn (i32, i32, i64) callconv(.c) i32;
    const branch_fn = try lookupFunction(BranchFn, &jit, "int_branch");
    for ([_][3]i64{ .{ 9, 4, 1 }, .{ 9, 4, 0 }, .{ -3, 8, 2 } }) |values| {
        const x: i32 = @intCast(values[0]);
        const y: i32 = @intCast(values[1]);
        const args = [_]Result{ intArg(i32_ty, x), intArg(i32_ty, y), intArg(i64_ty, values[2]) };
        const interpreted = try interp.evalFunction(gpa, module.findFunction("int_branch").?, &args);
        defer interpreted.deinit(gpa);
        const got = branch_fn(x, y, values[2]);
        const want: i32 = @bitCast(@as(u32, @truncate(interpreted.bits)));
        try std.testing.expectEqual(want, got);
    }

    const Unary32Fn = *const fn (i32) callconv(.c) i32;
    const across_fn = try lookupFunction(Unary32Fn, &jit, "int_across_call");
    const pressure_fn = try lookupFunction(Unary32Fn, &jit, "int_pressure");
    for ([_]i32{ 0, 5, -17, 0x1234 }) |x| {
        const args = [_]Result{intArg(i32_ty, x)};
        const across = try interp.evalFunction(gpa, module.findFunction("int_across_call").?, &args);
        defer across.deinit(gpa);
        const across_got = across_fn(x);
        const across_want: i32 = @bitCast(@as(u32, @truncate(across.bits)));
        try std.testing.expectEqual(across_want, across_got);

        const pressure = try interp.evalFunction(gpa, module.findFunction("int_pressure").?, &args);
        defer pressure.deinit(gpa);
        const pressure_got = pressure_fn(x);
        const pressure_want: i32 = @bitCast(@as(u32, @truncate(pressure.bits)));
        try std.testing.expectEqual(pressure_want, pressure_got);
    }
}

const float_vector_source =
    \\func @f32_ops(%x: f32, %y: f32) -> f32 {
    \\  entry:
    \\    %base = splat.v4xf32 %x
    \\    %a1 = insert.1.v4xf32 %base, %y
    \\    %a2 = insert.2.v4xf32 %a1, %x
    \\    %half = const.f32 0.5
    \\    %hs = splat.v4xf32 %half
    \\    %scaled = fmul.v4xf32 %a2, %hs
    \\    %sum = fadd.v4xf32 %scaled, %a1
    \\    %diff = fsub.v4xf32 %sum, %base
    \\    %quot = fdiv.v4xf32 %diff, %a1
    \\    %neg = fneg.v4xf32 %quot
    \\    %mag = fabs.v4xf32 %neg
    \\    %res = fadd.v4xf32 %mag, %sum
    \\    %lane = extract.3 %res
    \\    ret %lane
    \\}
    \\func @f64_ops(%x: f64, %y: f64) -> f64 {
    \\  entry:
    \\    %base = splat.v2xf64 %x
    \\    %a1 = insert.1.v2xf64 %base, %y
    \\    %two = const.f64 2.0
    \\    %ts = splat.v2xf64 %two
    \\    %scaled = fmul.v2xf64 %a1, %ts
    \\    %sum = fadd.v2xf64 %scaled, %base
    \\    %diff = fsub.v2xf64 %sum, %a1
    \\    %quot = fdiv.v2xf64 %diff, %a1
    \\    %neg = fneg.v2xf64 %quot
    \\    %mag = fabs.v2xf64 %neg
    \\    %res = fadd.v2xf64 %mag, %sum
    \\    %lane = extract.1 %res
    \\    ret %lane
    \\}
    \\func @f32_v2_ops(%x: f32, %y: f32) -> f32 {
    \\  entry:
    \\    %base = splat.v2xf32 %x
    \\    %a1 = insert.1.v2xf32 %base, %y
    \\    %sum = fadd.v2xf32 %a1, %base
    \\    %prod = fmul.v2xf32 %sum, %a1
    \\    %lane = extract.0 %prod
    \\    ret %lane
    \\}
    \\func @f32_mem(%x: f32, %y: f32) -> f32 {
    \\  entry:
    \\    %slot = alloca.v4xf32, align 4
    \\    %a = splat.v4xf32 %x
    \\    %b = insert.1.v4xf32 %a, %y
    \\    store.v4xf32 %slot, %b, align 4
    \\    %loaded = load.v4xf32 %slot, align 4
    \\    %sum = fadd.v4xf32 %loaded, %loaded
    \\    %lane = extract.1 %sum
    \\    ret %lane
    \\}
    \\
;

test "x86 vector float jit matches interpreter" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try parseValid(&ctx, float_vector_source);

    var jit = Jit.init(gpa);
    defer jit.deinit();
    try jit.addModule(module, .{});

    const f32_ty = try ctx.typeFloat(32);
    const f64_ty = try ctx.typeFloat(64);

    const BinF32Fn = *const fn (f32, f32) callconv(.c) f32;
    const f32_ops = try lookupFunction(BinF32Fn, &jit, "f32_ops");
    const f32_v2_ops = try lookupFunction(BinF32Fn, &jit, "f32_v2_ops");
    const f32_mem = try lookupFunction(BinF32Fn, &jit, "f32_mem");

    const pairs32 = [_][2]f32{
        .{ 2.0, 3.5 },
        .{ -1.25, 4.0 },
        .{ 0.5, -2.0 },
    };
    for (pairs32) |pair| {
        const args = [_]Result{
            floatArg(f32_ty, @as(u64, @as(u32, @bitCast(pair[0])))),
            floatArg(f32_ty, @as(u64, @as(u32, @bitCast(pair[1])))),
        };
        inline for (.{ "f32_ops", "f32_v2_ops", "f32_mem" }) |name| {
            const interpreted = try interp.evalFunction(gpa, module.findFunction(name).?, &args);
            defer interpreted.deinit(gpa);
            const jit_fn = switch (comptime std.mem.eql(u8, name, "f32_ops")) {
                true => f32_ops,
                false => if (comptime std.mem.eql(u8, name, "f32_v2_ops")) f32_v2_ops else f32_mem,
            };
            const got = jit_fn(pair[0], pair[1]);
            const want: u32 = @truncate(interpreted.bits);
            try std.testing.expectEqual(want, @as(u32, @bitCast(got)));
        }
    }

    const BinF64Fn = *const fn (f64, f64) callconv(.c) f64;
    const f64_ops = try lookupFunction(BinF64Fn, &jit, "f64_ops");
    const pairs64 = [_][2]f64{
        .{ 2.5, -3.25 },
        .{ -7.0, 1.5 },
        .{ 0.125, 8.0 },
    };
    for (pairs64) |pair| {
        const args = [_]Result{
            floatArg(f64_ty, @bitCast(pair[0])),
            floatArg(f64_ty, @bitCast(pair[1])),
        };
        const interpreted = try interp.evalFunction(gpa, module.findFunction("f64_ops").?, &args);
        defer interpreted.deinit(gpa);
        const got = f64_ops(pair[0], pair[1]);
        const want: u64 = @truncate(interpreted.bits);
        try std.testing.expectEqual(want, @as(u64, @bitCast(got)));
    }
}

test "x86 vector codegen records debug lines and encodes new instructions" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const source =
        \\func @vec_debug(%x: i32) -> i32 {
        \\  entry:
        \\    %a = splat.v4xi32 %x
        \\    %sum = add.v4xi32 %a, %a
        \\    %lane = extract.1 %sum
        \\    ret %lane
        \\}
    ;
    const module = try text.parseModuleWithSource(gpa, &ctx, source, "vector.ig");
    try verifier.verifyModule(gpa, module);
    const compiled = try codegen.compileModule(gpa, module, .{ .debug_info = true });
    defer {
        gpa.free(compiled.text);
        gpa.free(compiled.functions);
        gpa.free(compiled.relocs);
        gpa.free(compiled.data);
        gpa.free(compiled.globals);
        gpa.free(compiled.traps);
        if (compiled.debug_lines.len > 0) gpa.free(compiled.debug_lines);
        if (compiled.source_files.len > 0) {
            for (compiled.source_files) |path| gpa.free(path);
            gpa.free(compiled.source_files);
        }
        debug_info.freeDebug(gpa, &compiled.debug);
    }
    try std.testing.expect(compiled.debug_lines.len > 0);

    var enc = encode.Encoder.init(gpa);
    defer enc.deinit();
    try encode.encode_PADDD(&enc, 9, 10);
    try std.testing.expectEqualSlices(u8, &.{ 0x66, 0x45, 0x0F, 0xFE, 0xCA }, enc.code.items);
    enc.code.clearRetainingCapacity();
    try encode.encode_PMULLD(&enc, 9, 10);
    try std.testing.expectEqualSlices(u8, &.{ 0x66, 0x45, 0x0F, 0x38, 0x40, 0xCA }, enc.code.items);
    enc.code.clearRetainingCapacity();
    try encode.encode_PSHUFD(&enc, 9, 10, 0);
    try std.testing.expectEqualSlices(u8, &.{ 0x66, 0x45, 0x0F, 0x70, 0xCA, 0x00 }, enc.code.items);
    enc.code.clearRetainingCapacity();
    try encode.encode_PSLLDimm(&enc, 9, 1);
    try std.testing.expectEqualSlices(u8, &.{ 0x66, 0x41, 0x0F, 0x72, 0xF1, 0x01 }, enc.code.items);
    enc.code.clearRetainingCapacity();
    try encode.encode_ADDPDrr(&enc, 9, 10);
    try std.testing.expectEqualSlices(u8, &.{ 0x66, 0x45, 0x0F, 0x58, 0xCA }, enc.code.items);
}

const pointer_vector_source =
    \\func @ptr_round(%in: ptr, %out: ptr, %x: i32) -> i32 {
    \\  entry:
    \\    %loaded = load.v4xi32 %in, align 4
    \\    %s = splat.v4xi32 %x
    \\    %sum = add.v4xi32 %loaded, %s
    \\    store.v4xi32 %out, %sum, align 4
    \\    %lane = extract.2 %sum
    \\    ret %lane
    \\}
    \\func @ptr_v2_float(%in: ptr, %out: ptr, %x: f32) -> f32 {
    \\  entry:
    \\    %loaded = load.v2xf32 %in, align 4
    \\    %s = splat.v2xf32 %x
    \\    %sum = fadd.v2xf32 %loaded, %s
    \\    store.v2xf32 %out, %sum, align 4
    \\    %lane = extract.1 %sum
    \\    ret %lane
    \\}
    \\func @ptr_v2_int(%in: ptr, %out: ptr, %x: i32) -> i32 {
    \\  entry:
    \\    %loaded = load.v2xi32 %in, align 4
    \\    %s = splat.v2xi32 %x
    \\    %diff = sub.v2xi32 %loaded, %s
    \\    store.v2xi32 %out, %diff, align 4
    \\    %lane = extract.0 %diff
    \\    ret %lane
    \\}
    \\
;

test "x86 vector pointer load store widths" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try parseValid(&ctx, pointer_vector_source);

    var jit = Jit.init(gpa);
    defer jit.deinit();
    try jit.addModule(module, .{});

    const Ptr32Fn = *const fn ([*]i32, [*]i32, i32) callconv(.c) i32;
    const ptr_round = try lookupFunction(Ptr32Fn, &jit, "ptr_round");
    var input32 = [_]i32{ 10, 20, 30, 40 };
    var output32 = [_]i32{ -1, -1, -1, -1 };
    const got_round = ptr_round(&input32, &output32, 5);
    try std.testing.expectEqual(@as(i32, 35), got_round);
    try std.testing.expectEqualSlices(i32, &[_]i32{ 15, 25, 35, 45 }, &output32);

    const ptr_v2_int = try lookupFunction(Ptr32Fn, &jit, "ptr_v2_int");
    var input_v2 = [_]i32{ 100, 200, 77 };
    var output_v2 = [_]i32{ -1, -1, 12345 };
    const got_v2 = ptr_v2_int(&input_v2, &output_v2, 7);
    try std.testing.expectEqual(@as(i32, 93), got_v2);
    try std.testing.expectEqualSlices(i32, &[_]i32{ 93, 193, 12345 }, &output_v2);

    const PtrF32Fn = *const fn ([*]f32, [*]f32, f32) callconv(.c) f32;
    const ptr_v2_float = try lookupFunction(PtrF32Fn, &jit, "ptr_v2_float");
    var input_f = [_]f32{ 1.5, -2.25, 99.0 };
    var output_f = [_]f32{ -1.0, -1.0, 42.0 };
    const got_f = ptr_v2_float(&input_f, &output_f, 0.5);
    try std.testing.expectEqual(@as(f32, -1.75), got_f);
    try std.testing.expectEqualSlices(f32, &[_]f32{ 2.0, -1.75, 42.0 }, &output_f);
}

test "x86 SLP vectorization uses generated VecUnit and executes through SSE codegen" {
    const source =
        \\func @slp_kernel(%in: ptr, %out: ptr, %x: i32) -> i32 {
        \\  entry:
        \\    %i0 = ptradd %in, 0
        \\    %i1 = ptradd %in, 4
        \\    %i2 = ptradd %in, 8
        \\    %i3 = ptradd %in, 12
        \\    %v0 = load.i32 %i0, align 4
        \\    %v1 = load.i32 %i1, align 4
        \\    %v2 = load.i32 %i2, align 4
        \\    %v3 = load.i32 %i3, align 4
        \\    %a0 = add.i32 %v0, %x
        \\    %a1 = add.i32 %v1, %x
        \\    %a2 = add.i32 %v2, %x
        \\    %a3 = add.i32 %v3, %x
        \\    %o0 = ptradd %out, 0
        \\    %o1 = ptradd %out, 4
        \\    %o2 = ptradd %out, 8
        \\    %o3 = ptradd %out, 12
        \\    store.i32 %o0, %a0, align 4
        \\    store.i32 %o1, %a1, align 4
        \\    store.i32 %o2, %a2, align 4
        \\    store.i32 %o3, %a3, align 4
        \\    %r = load.i32 %o0, align 4
        \\    ret %r
        \\}
        \\
    ;
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try parseValid(&ctx, source);

    var jit = Jit.init(gpa);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = 3 });

    const kernel = module.findFunction("slp_kernel").?;
    var saw_vector_store = false;
    for (kernel.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op == .store and value.operands[1].ty.isVector()) saw_vector_store = true;
        }
    }
    try std.testing.expect(saw_vector_store);

    const KernelFn = *const fn ([*]i32, [*]i32, i32) callconv(.c) i32;
    const kernel_fn = try lookupFunction(KernelFn, &jit, "slp_kernel");
    var input = [_]i32{ 1, 2, 3, 4 };
    var output = [_]i32{ 0, 0, 0, 0 };
    const result = kernel_fn(&input, &output, 10);
    try std.testing.expectEqual(@as(i32, 11), result);
    try std.testing.expectEqualSlices(i32, &[_]i32{ 11, 12, 13, 14 }, &output);
}
