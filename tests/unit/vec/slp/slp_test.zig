const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const support = @import("slp_test_support.zig");

const alloc = std.testing.allocator;
const parseValid = support.parseValid;
const optimizeChecked = support.optimizeChecked;
const countOp = support.countOp;
const countScalarOp = support.countScalarOp;
const countVectorOp = support.countVectorOp;
const countScalarStores = support.countScalarStores;
const countVectorStores = support.countVectorStores;
const countScalarLoads = support.countScalarLoads;
const countVectorLoads = support.countVectorLoads;
const findVectorValue = support.findVectorValue;
const expectSameScalar = support.expectSameScalar;
const buildSource = support.buildSource;
const intBytes = support.intBytes;

const i32_kernel_body =
    \\func @kernel() -> void {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %i0 = ptradd %in, 0
    \\  %i1 = ptradd %in, 4
    \\  %i2 = ptradd %in, 8
    \\  %i3 = ptradd %in, 12
    \\  %v0 = load.i32 %i0, align 4, loc 0:10:1
    \\  %v1 = load.i32 %i1, align 4, loc 0:10:2
    \\  %v2 = load.i32 %i2, align 4, loc 0:10:3
    \\  %v3 = load.i32 %i3, align 4, loc 0:10:4
    \\  %a0 = add.i32 %v0, 3, loc 0:20:1
    \\  %a1 = add.i32 %v1, 3, loc 0:20:2
    \\  %a2 = add.i32 %v2, 3, loc 0:20:3
    \\  %a3 = add.i32 %v3, 3, loc 0:20:4
    \\  %b0 = mul.i32 %a0, 3, loc 0:30:1
    \\  %b1 = mul.i32 %a1, 3, loc 0:30:2
    \\  %b2 = mul.i32 %a2, 3, loc 0:30:3
    \\  %b3 = mul.i32 %a3, 3, loc 0:30:4
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 4
    \\  %o2 = ptradd %out, 8
    \\  %o3 = ptradd %out, 12
    \\  store.i32 %o0, %b0, align 4, loc 0:40:1
    \\  store.i32 %o1, %b1, align 4, loc 0:40:2
    \\  store.i32 %o2, %b2, align 4, loc 0:40:3
    \\  store.i32 %o3, %b3, align 4, loc 0:40:4
    \\  ret
    \\}
    \\
    \\func @wrapper() -> i32 {
    \\entry:
    \\  call @kernel()
    \\  %out = global.addr @out
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 4
    \\  %o2 = ptradd %out, 8
    \\  %o3 = ptradd %out, 12
    \\  %r0 = load.i32 %o0, align 4
    \\  %r1 = load.i32 %o1, align 4
    \\  %r2 = load.i32 %o2, align 4
    \\  %r3 = load.i32 %o3, align 4
    \\  %m1 = mul.i32 %r1, 10
    \\  %m2 = mul.i32 %r2, 100
    \\  %m3 = mul.i32 %r3, 1000
    \\  %s0 = add.i32 %r0, %m1
    \\  %s1 = add.i32 %s0, %m2
    \\  %s2 = add.i32 %s1, %m3
    \\  ret %s2
    \\}
    \\
;

test "slp vectorizes int32x4 add and mul with source locations" {
    const inputs = [_][4]i32{
        .{ 1, 2, 3, 4 },
        .{ -7, 0, 15, -3 },
        .{ 100000, -200000, 3, 42 },
    };

    for (inputs) |values| {
        var bytes: [16]u8 = undefined;
        intBytes(i32, values[0..], &bytes);
        const source = try buildSource("v4xi32", &bytes, i32_kernel_body);
        defer alloc.free(source);

        var orig_ctx = try ir.Context.init(alloc);
        defer orig_ctx.deinit();
        var opt_ctx = try ir.Context.init(alloc);
        defer opt_ctx.deinit();

        const orig = try parseValid(&orig_ctx, source);
        const opt = try parseValid(&opt_ctx, source);
        try optimizeChecked(opt, 3);

        const kernel = opt.findFunction("kernel").?;
        try std.testing.expectEqual(@as(usize, 0), countScalarStores(kernel));
        try std.testing.expectEqual(@as(usize, 0), countScalarLoads(kernel));
        try std.testing.expectEqual(@as(usize, 0), countScalarOp(kernel, .add));
        try std.testing.expectEqual(@as(usize, 0), countScalarOp(kernel, .mul));
        try std.testing.expectEqual(@as(usize, 1), countVectorLoads(kernel));
        try std.testing.expectEqual(@as(usize, 1), countVectorStores(kernel));
        try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .add));
        try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .mul));
        try std.testing.expectEqual(@as(usize, 1), countOp(kernel, .splat));

        const vec_load = findVectorValue(kernel, .load, 4).?;
        try std.testing.expectEqual(@as(u32, 128), vec_load.ty.totalBits());
        try std.testing.expect(vec_load.ty.elem.?.isInt());
        try std.testing.expectEqual(@as(u32, 32), vec_load.ty.elem.?.bits);

        const vec_store = findVectorValue(kernel, .store, 4).?;
        try std.testing.expectEqual(@as(u32, 128), vec_store.operands[1].ty.totalBits());

        const loc_load = vec_load.source_loc.?;
        try std.testing.expectEqual(@as(u32, 10), loc_load.line);
        try std.testing.expectEqual(@as(u32, 1), loc_load.column);
        const vec_add = findVectorValue(kernel, .add, 4).?;
        try std.testing.expectEqual(@as(u32, 20), vec_add.source_loc.?.line);
        const vec_mul = findVectorValue(kernel, .mul, 4).?;
        try std.testing.expectEqual(@as(u32, 30), vec_mul.source_loc.?.line);
        try std.testing.expectEqual(@as(u32, 40), vec_store.source_loc.?.line);
        try std.testing.expectEqual(@as(u32, 1), vec_store.source_loc.?.column);

        try expectSameScalar(orig.findFunction("wrapper").?, opt.findFunction("wrapper").?);

        const stores_before = countVectorStores(kernel);
        const loads_before = countVectorLoads(kernel);
        const ops_before = countOp(kernel, .add) + countOp(kernel, .mul);
        try optimizeChecked(opt, 3);
        try std.testing.expectEqual(stores_before, countVectorStores(kernel));
        try std.testing.expectEqual(loads_before, countVectorLoads(kernel));
        try std.testing.expectEqual(ops_before, countOp(kernel, .add) + countOp(kernel, .mul));
        try expectSameScalar(orig.findFunction("wrapper").?, opt.findFunction("wrapper").?);

        const gate_levels = [_]u8{ 1, 2 };
        for (gate_levels) |level| {
            var gate_ctx = try ir.Context.init(alloc);
            defer gate_ctx.deinit();
            const gated = try parseValid(&gate_ctx, source);
            try optimizeChecked(gated, level);
            const gated_kernel = gated.findFunction("kernel").?;
            try std.testing.expectEqual(@as(usize, 0), countVectorStores(gated_kernel));
            try std.testing.expectEqual(@as(usize, 4), countScalarStores(gated_kernel));
        }
    }
}

const f32_kernel_body =
    \\func @kernel() -> void {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %i0 = ptradd %in, 0
    \\  %i1 = ptradd %in, 4
    \\  %i2 = ptradd %in, 8
    \\  %i3 = ptradd %in, 12
    \\  %v0 = load.f32 %i0, align 4
    \\  %v1 = load.f32 %i1, align 4
    \\  %v2 = load.f32 %i2, align 4
    \\  %v3 = load.f32 %i3, align 4
    \\  %k = const.f32 2.5
    \\  %a0 = fadd.f32 %v0, %k
    \\  %a1 = fadd.f32 %v1, %k
    \\  %a2 = fadd.f32 %v2, %k
    \\  %a3 = fadd.f32 %v3, %k
    \\  %n0 = fneg.f32 %a0
    \\  %n1 = fneg.f32 %a1
    \\  %n2 = fneg.f32 %a2
    \\  %n3 = fneg.f32 %a3
    \\  %b0 = fmul.f32 %n0, %k
    \\  %b1 = fmul.f32 %n1, %k
    \\  %b2 = fmul.f32 %n2, %k
    \\  %b3 = fmul.f32 %n3, %k
    \\  %f0 = fabs.f32 %b0
    \\  %f1 = fabs.f32 %b1
    \\  %f2 = fabs.f32 %b2
    \\  %f3 = fabs.f32 %b3
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 4
    \\  %o2 = ptradd %out, 8
    \\  %o3 = ptradd %out, 12
    \\  store.f32 %o0, %f0, align 4
    \\  store.f32 %o1, %f1, align 4
    \\  store.f32 %o2, %f2, align 4
    \\  store.f32 %o3, %f3, align 4
    \\  ret
    \\}
    \\
    \\func @wrapper() -> f32 {
    \\entry:
    \\  call @kernel()
    \\  %out = global.addr @out
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 4
    \\  %o2 = ptradd %out, 8
    \\  %o3 = ptradd %out, 12
    \\  %r0 = load.f32 %o0, align 4
    \\  %r1 = load.f32 %o1, align 4
    \\  %r2 = load.f32 %o2, align 4
    \\  %r3 = load.f32 %o3, align 4
    \\  %m1 = fmul.f32 %r1, 10.0
    \\  %m2 = fmul.f32 %r2, 100.0
    \\  %m3 = fmul.f32 %r3, 1000.0
    \\  %s0 = fadd.f32 %r0, %m1
    \\  %s1 = fadd.f32 %s0, %m2
    \\  %s2 = fadd.f32 %s1, %m3
    \\  ret %s2
    \\}
    \\
;

test "slp vectorizes float32x4 with unary ops" {
    const inputs = [_][4]f32{
        .{ 1.5, -2.25, 0.0, 4.0 },
        .{ -3.5, 7.25, 1.0, -0.5 },
    };

    for (inputs) |values| {
        var bytes: [16]u8 = undefined;
        intBytes(f32, values[0..], &bytes);
        const source = try buildSource("v4xf32", &bytes, f32_kernel_body);
        defer alloc.free(source);

        var orig_ctx = try ir.Context.init(alloc);
        defer orig_ctx.deinit();
        var opt_ctx = try ir.Context.init(alloc);
        defer opt_ctx.deinit();

        const orig = try parseValid(&orig_ctx, source);
        const opt = try parseValid(&opt_ctx, source);
        try optimizeChecked(opt, 3);

        const kernel = opt.findFunction("kernel").?;
        try std.testing.expectEqual(@as(usize, 0), countScalarStores(kernel));
        try std.testing.expectEqual(@as(usize, 0), countScalarLoads(kernel));
        try std.testing.expectEqual(@as(usize, 0), countScalarOp(kernel, .fadd));
        try std.testing.expectEqual(@as(usize, 0), countScalarOp(kernel, .fneg));
        try std.testing.expectEqual(@as(usize, 0), countScalarOp(kernel, .fmul));
        try std.testing.expectEqual(@as(usize, 0), countScalarOp(kernel, .fabs));
        try std.testing.expectEqual(@as(usize, 1), countVectorLoads(kernel));
        try std.testing.expectEqual(@as(usize, 1), countVectorStores(kernel));
        try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .fadd));
        try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .fneg));
        try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .fmul));
        try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .fabs));

        const vec_load = findVectorValue(kernel, .load, 4).?;
        try std.testing.expectEqual(@as(u32, 128), vec_load.ty.totalBits());
        try std.testing.expect(vec_load.ty.elem.?.kind == .float);
        try std.testing.expectEqual(@as(u16, 32), vec_load.ty.elem.?.bits);
        try expectSameScalar(orig.findFunction("wrapper").?, opt.findFunction("wrapper").?);
    }
}

const f64_kernel_body =
    \\func @kernel() -> void {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %i0 = ptradd %in, 0
    \\  %i1 = ptradd %in, 8
    \\  %v0 = load.f64 %i0, align 8
    \\  %v1 = load.f64 %i1, align 8
    \\  %k = const.f64 1.5
    \\  %a0 = fsub.f64 %v0, %k
    \\  %a1 = fsub.f64 %v1, %k
    \\  %b0 = fmul.f64 %a0, %k
    \\  %b1 = fmul.f64 %a1, %k
    \\  %d0 = fdiv.f64 %b0, %k
    \\  %d1 = fdiv.f64 %b1, %k
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 8
    \\  store.f64 %o0, %d0, align 8
    \\  store.f64 %o1, %d1, align 8
    \\  ret
    \\}
    \\
    \\func @wrapper() -> f64 {
    \\entry:
    \\  call @kernel()
    \\  %out = global.addr @out
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 8
    \\  %r0 = load.f64 %o0, align 8
    \\  %r1 = load.f64 %o1, align 8
    \\  %m1 = fmul.f64 %r1, 10.0
    \\  %s = fadd.f64 %r0, %m1
    \\  ret %s
    \\}
    \\
;

test "slp vectorizes float64x2" {
    const inputs = [_][2]f64{
        .{ 2.5, -4.75 },
        .{ 10.0, 0.125 },
    };

    for (inputs) |values| {
        var bytes: [16]u8 = undefined;
        intBytes(f64, values[0..], &bytes);
        const source = try buildSource("v2xf64", &bytes, f64_kernel_body);
        defer alloc.free(source);

        var orig_ctx = try ir.Context.init(alloc);
        defer orig_ctx.deinit();
        var opt_ctx = try ir.Context.init(alloc);
        defer opt_ctx.deinit();

        const orig = try parseValid(&orig_ctx, source);
        const opt = try parseValid(&opt_ctx, source);
        try optimizeChecked(opt, 3);

        const kernel = opt.findFunction("kernel").?;
        try std.testing.expectEqual(@as(usize, 0), countScalarStores(kernel));
        try std.testing.expectEqual(@as(usize, 0), countScalarLoads(kernel));
        try std.testing.expectEqual(@as(usize, 0), countScalarOp(kernel, .fsub));
        try std.testing.expectEqual(@as(usize, 0), countScalarOp(kernel, .fmul));
        try std.testing.expectEqual(@as(usize, 0), countScalarOp(kernel, .fdiv));
        try std.testing.expectEqual(@as(usize, 1), countVectorLoads(kernel));
        try std.testing.expectEqual(@as(usize, 1), countVectorStores(kernel));
        try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .fsub));
        try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .fmul));
        try std.testing.expectEqual(@as(usize, 1), countVectorOp(kernel, .fdiv));

        const vec_load = findVectorValue(kernel, .load, 2).?;
        try std.testing.expectEqual(@as(u32, 128), vec_load.ty.totalBits());
        try std.testing.expectEqual(@as(u16, 64), vec_load.ty.elem.?.bits);
        try expectSameScalar(orig.findFunction("wrapper").?, opt.findFunction("wrapper").?);
    }
}

const split_kernel_body =
    \\func @kernel() -> void {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %i0 = ptradd %in, 0
    \\  %i1 = ptradd %in, 4
    \\  %i2 = ptradd %in, 8
    \\  %i3 = ptradd %in, 12
    \\  %i4 = ptradd %in, 16
    \\  %i5 = ptradd %in, 20
    \\  %v0 = load.i32 %i0, align 4
    \\  %v1 = load.i32 %i1, align 4
    \\  %v2 = load.i32 %i2, align 4
    \\  %v3 = load.i32 %i3, align 4
    \\  %v4 = load.i32 %i4, align 4
    \\  %v5 = load.i32 %i5, align 4
    \\  %a0 = add.i32 %v0, 1
    \\  %a1 = add.i32 %v1, 1
    \\  %a2 = add.i32 %v2, 1
    \\  %a3 = add.i32 %v3, 1
    \\  %a4 = add.i32 %v4, 1
    \\  %a5 = add.i32 %v5, 1
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 4
    \\  %o2 = ptradd %out, 8
    \\  %o3 = ptradd %out, 12
    \\  %o4 = ptradd %out, 16
    \\  %o5 = ptradd %out, 20
    \\  store.i32 %o0, %a0, align 4
    \\  store.i32 %o1, %a1, align 4
    \\  store.i32 %o2, %a2, align 4
    \\  store.i32 %o3, %a3, align 4
    \\  store.i32 %o4, %a4, align 4
    \\  store.i32 %o5, %a5, align 4
    \\  ret
    \\}
    \\
    \\func @wrapper() -> i32 {
    \\entry:
    \\  call @kernel()
    \\  %out = global.addr @out
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 4
    \\  %o2 = ptradd %out, 8
    \\  %o3 = ptradd %out, 12
    \\  %o4 = ptradd %out, 16
    \\  %o5 = ptradd %out, 20
    \\  %r0 = load.i32 %o0, align 4
    \\  %r1 = load.i32 %o1, align 4
    \\  %r2 = load.i32 %o2, align 4
    \\  %r3 = load.i32 %o3, align 4
    \\  %r4 = load.i32 %o4, align 4
    \\  %r5 = load.i32 %o5, align 4
    \\  %m1 = mul.i32 %r1, 10
    \\  %m2 = mul.i32 %r2, 100
    \\  %m3 = mul.i32 %r3, 1000
    \\  %m4 = mul.i32 %r4, 10000
    \\  %m5 = mul.i32 %r5, 100000
    \\  %s0 = add.i32 %r0, %m1
    \\  %s1 = add.i32 %s0, %m2
    \\  %s2 = add.i32 %s1, %m3
    \\  %s3 = add.i32 %s2, %m4
    \\  %s4 = add.i32 %s3, %m5
    \\  ret %s4
    \\}
    \\
;

test "slp splits long runs and uses 64-bit fallback vectors" {
    const inputs = [_][6]i32{
        .{ 1, 2, 3, 4, 5, 6 },
        .{ -10, 20, -30, 40, -50, 60 },
    };

    for (inputs) |values| {
        var bytes: [24]u8 = undefined;
        intBytes(i32, values[0..], &bytes);
        const source = try buildSource("v8xi32", &bytes, split_kernel_body);
        defer alloc.free(source);

        var orig_ctx = try ir.Context.init(alloc);
        defer orig_ctx.deinit();
        var opt_ctx = try ir.Context.init(alloc);
        defer opt_ctx.deinit();

        const orig = try parseValid(&orig_ctx, source);
        const opt = try parseValid(&opt_ctx, source);
        try optimizeChecked(opt, 3);

        const kernel = opt.findFunction("kernel").?;
        try std.testing.expectEqual(@as(usize, 0), countScalarStores(kernel));
        try std.testing.expectEqual(@as(usize, 0), countScalarLoads(kernel));
        try std.testing.expectEqual(@as(usize, 2), countVectorLoads(kernel));
        try std.testing.expectEqual(@as(usize, 2), countVectorStores(kernel));
        try std.testing.expectEqual(@as(usize, 2), countVectorOp(kernel, .add));

        const wide_load = findVectorValue(kernel, .load, 4).?;
        const narrow_load = findVectorValue(kernel, .load, 2).?;
        try std.testing.expectEqual(@as(u32, 128), wide_load.ty.totalBits());
        try std.testing.expectEqual(@as(u32, 64), narrow_load.ty.totalBits());

        const wide_store = findVectorValue(kernel, .store, 4).?;
        const narrow_store = findVectorValue(kernel, .store, 2).?;
        try std.testing.expectEqual(@as(u32, 128), wide_store.operands[1].ty.totalBits());
        try std.testing.expectEqual(@as(u32, 64), narrow_store.operands[1].ty.totalBits());
        try expectSameScalar(orig.findFunction("wrapper").?, opt.findFunction("wrapper").?);
    }
}
