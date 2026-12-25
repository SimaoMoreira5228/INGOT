const std = @import("std");
const ir = @import("../../src/ir/mod.zig");
const types = @import("../../src/ir/types.zig");
const interp = @import("../../src/interp/mod.zig");
const qbe = @import("../../src/frontend/qbe/mod.zig");

const Result = interp.Result;
const gpa = std.testing.allocator;

fn load(source: []const u8) !*ir.Context {
    const ctx = try gpa.create(ir.Context);
    ctx.* = try ir.Context.init(gpa);
    errdefer {
        ctx.deinit();
        gpa.destroy(ctx);
    }
    _ = try qbe.importModule(gpa, ctx, source);
    return ctx;
}

fn unload(ctx: *ir.Context) void {
    ctx.deinit();
    gpa.destroy(ctx);
}

fn moduleOf(ctx: *ir.Context) *ir.Module {
    return ctx.modules.items[0];
}

fn findFunc(ctx: *ir.Context, name: []const u8) !*ir.Function {
    return moduleOf(ctx).findFunction(name) orelse error.MissingFunction;
}

fn expectInt(func: *ir.Function, args: []const Result, ty: *const types.Type, expected: i128) !void {
    const result = try interp.evalFunction(gpa, func, args);
    try std.testing.expect(!result.poison);
    try std.testing.expect(result.ty.eql(ty));
    const raw: u128 = @bitCast(expected);
    const mask: u128 = if (ty.bits >= 128) raw else raw & ((@as(u128, 1) << @intCast(ty.bits)) - 1);
    try std.testing.expectEqual(mask, result.bits);
}

fn expectFloat32(func: *ir.Function, args: []const Result, ty: *const types.Type, expected: f32) !void {
    const result = try interp.evalFunction(gpa, func, args);
    try std.testing.expect(!result.poison);
    try std.testing.expect(result.ty.eql(ty));
    try std.testing.expectEqual(@as(u32, @bitCast(expected)), @as(u32, @truncate(result.bits)));
}

fn expectFloat64(func: *ir.Function, args: []const Result, ty: *const types.Type, expected: f64) !void {
    const result = try interp.evalFunction(gpa, func, args);
    try std.testing.expect(!result.poison);
    try std.testing.expect(result.ty.eql(ty));
    try std.testing.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @truncate(result.bits)));
}

fn float32Arg(ty: *const types.Type, value: f32) Result {
    return Result.fromFloat(ty, @as(u32, @bitCast(value)));
}

fn float64Arg(ty: *const types.Type, value: f64) Result {
    return Result.fromFloat(ty, @as(u64, @bitCast(value)));
}

test "arithmetic and comparisons" {
    const cases = [_]struct { op: []const u8, a: i128, b: i128, expected: i128 }{
        .{ .op = "add", .a = 13, .b = 5, .expected = 18 },
        .{ .op = "sub", .a = 13, .b = 5, .expected = 8 },
        .{ .op = "mul", .a = 13, .b = 5, .expected = 65 },
        .{ .op = "div", .a = -13, .b = 5, .expected = -2 },
        .{ .op = "rem", .a = -13, .b = 5, .expected = -3 },
        .{ .op = "udiv", .a = 0xfffffff5, .b = 0x10, .expected = 0x0fffffff },
        .{ .op = "urem", .a = 0xfffffff5, .b = 0x10, .expected = 5 },
        .{ .op = "and", .a = 0xf0, .b = 0x3c, .expected = 0x30 },
        .{ .op = "or", .a = 0xf0, .b = 0x0c, .expected = 0xfc },
        .{ .op = "xor", .a = 0xf0, .b = 0x3c, .expected = 0xcc },
        .{ .op = "shl", .a = 16, .b = 2, .expected = 64 },
        .{ .op = "shr", .a = 0x80000000, .b = 4, .expected = 0x08000000 },
        .{ .op = "sar", .a = -16, .b = 2, .expected = -4 },
    };

    for (cases) |case| {
        const source = try std.fmt.allocPrint(
            gpa,
            "function w $f(w %a, w %b) {{\n@start\n%r =w {s} %a, %b\nret %r\n}}\n",
            .{case.op},
        );
        defer gpa.free(source);

        const ctx = try load(source);
        defer unload(ctx);
        const func = try findFunc(ctx, "f");
        const i32_ty = try ctx.typeInt(32);
        try expectInt(func, &.{ Result.fromInt(i32_ty, case.a), Result.fromInt(i32_ty, case.b) }, i32_ty, case.expected);
    }

    const cmp_cases = [_]struct { op: []const u8, a: i128, b: i128, expected: i128 }{
        .{ .op = "ceqw", .a = 7, .b = 7, .expected = 1 },
        .{ .op = "cnew", .a = 7, .b = 8, .expected = 1 },
        .{ .op = "csltw", .a = -1, .b = 0, .expected = 1 },
        .{ .op = "cslew", .a = -1, .b = -1, .expected = 1 },
        .{ .op = "csgtw", .a = 1, .b = -1, .expected = 1 },
        .{ .op = "csgew", .a = 2, .b = 3, .expected = 0 },
        .{ .op = "cultw", .a = -1, .b = 1, .expected = 0 },
        .{ .op = "culew", .a = 5, .b = 5, .expected = 1 },
        .{ .op = "cugtw", .a = -1, .b = 0, .expected = 1 },
        .{ .op = "cugew", .a = 0, .b = 1, .expected = 0 },
    };

    for (cmp_cases) |case| {
        const source = try std.fmt.allocPrint(
            gpa,
            "function w $f(w %a, w %b) {{\n@start\n%r =w {s} %a, %b\nret %r\n}}\n",
            .{case.op},
        );
        defer gpa.free(source);

        const ctx = try load(source);
        defer unload(ctx);
        const func = try findFunc(ctx, "f");
        const i32_ty = try ctx.typeInt(32);
        try expectInt(func, &.{ Result.fromInt(i32_ty, case.a), Result.fromInt(i32_ty, case.b) }, i32_ty, case.expected);
    }

    const lsource =
        \\function l $neg(l %a) {
        \\@start
        \\  %r =l neg %a
        \\  ret %r
        \\}
        \\function w $andl(l %a, l %b) {
        \\@start
        \\  %c =w ceql %a, %b
        \\  %r =w cultl %a, %b
        \\  %s =w add %c, %r
        \\  ret %s
        \\}
        \\function l $shll(l %a, w %b) {
        \\@start
        \\  %r =l shl %a, %b
        \\  ret %r
        \\}
        \\function s $fadd(s %a, s %b) {
        \\@start
        \\  %r =s add %a, %b
        \\  ret %r
        \\}
        \\function d $fneg(d %a) {
        \\@start
        \\  %r =d neg %a
        \\  ret %r
        \\}
        \\function w $fcmps(s %a, s %b) {
        \\@start
        \\  %c =w cgts %a, %b
        \\  %u =w ceqs %a, %a
        \\  %r =w add %c, %u
        \\  ret %r
        \\}
        \\
    ;
    const ctx = try load(lsource);
    defer unload(ctx);
    const i32_ty = try ctx.typeInt(32);
    const i64_ty = try ctx.typeInt(64);
    const f32_ty = try ctx.typeFloat(32);
    const f64_ty = try ctx.typeFloat(64);

    try expectInt(try findFunc(ctx, "neg"), &.{Result.fromInt(i64_ty, 5)}, i64_ty, -5);
    try expectInt(try findFunc(ctx, "andl"), &.{ Result.fromInt(i64_ty, 3), Result.fromInt(i64_ty, 7) }, i32_ty, 1);
    try expectInt(try findFunc(ctx, "shll"), &.{ Result.fromInt(i64_ty, 1), Result.fromInt(i32_ty, 40) }, i64_ty, 1 << 40);
    try expectFloat32(
        try findFunc(ctx, "fadd"),
        &.{ float32Arg(f32_ty, 1.5), float32Arg(f32_ty, 2.25) },
        f32_ty,
        3.75,
    );
    try expectFloat64(
        try findFunc(ctx, "fneg"),
        &.{float64Arg(f64_ty, 2.5)},
        f64_ty,
        -2.5,
    );
    try expectInt(
        try findFunc(ctx, "fcmps"),
        &.{ float32Arg(f32_ty, 3.0), float32Arg(f32_ty, 2.0) },
        i32_ty,
        2,
    );
}

test "branches, fallthrough and phis" {
    const source =
        \\function w $select(w %c) {
        \\@start
        \\  jnz %c, @a, @b
        \\@a
        \\  jmp @end
        \\@b
        \\  jmp @end
        \\@end
        \\  %r =w phi @a 10, @b 20
        \\  ret %r
        \\}
        \\function w $fall(w %x) {
        \\@start
        \\  %y =w add %x, 2
        \\@mid
        \\  %z =w mul %y, 3
        \\  ret %z
        \\}
        \\function w $implicit() {
        \\  %x =w copy 7
        \\  ret %x
        \\}
        \\function w $dead() {
        \\@start
        \\  hlt
        \\}
        \\function w $same(w %c) {
        \\@start
        \\  jnz %c, @join, @join
        \\@join
        \\  %r =w phi @start 33
        \\  ret %r
        \\}
        \\
    ;
    const ctx = try load(source);
    defer unload(ctx);
    const i32_ty = try ctx.typeInt(32);

    const select = try findFunc(ctx, "select");
    try expectInt(select, &.{Result.fromInt(i32_ty, 1)}, i32_ty, 10);
    try expectInt(select, &.{Result.fromInt(i32_ty, 0)}, i32_ty, 20);
    try expectInt(try findFunc(ctx, "fall"), &.{Result.fromInt(i32_ty, 5)}, i32_ty, 21);
    try expectInt(try findFunc(ctx, "implicit"), &.{}, i32_ty, 7);
    try std.testing.expectError(error.Unreachable, interp.evalFunction(gpa, try findFunc(ctx, "dead"), &.{}));
    const same = try findFunc(ctx, "same");
    try expectInt(same, &.{Result.fromInt(i32_ty, 0)}, i32_ty, 33);
    try expectInt(same, &.{Result.fromInt(i32_ty, 1)}, i32_ty, 33);
}

test "loop with forward phi operands" {
    const source =
        \\export function l $fact(l %n) {
        \\@start
        \\  %cond =w csgtl %n, 0
        \\  jnz %cond, @loop, @done
        \\@loop
        \\  %i =l phi @start 1, @loop %inext
        \\  %acc =l phi @start 1, @loop %accnext
        \\  %inext =l add %i, 1
        \\  %accnext =l mul %acc, %i
        \\  %more =w cslel %inext, %n
        \\  jnz %more, @loop, @done
        \\@done
        \\  %res =l phi @start %n, @loop %accnext
        \\  ret %res
        \\}
        \\
    ;
    const ctx = try load(source);
    defer unload(ctx);
    const func = try findFunc(ctx, "fact");
    const i64_ty = try ctx.typeInt(64);
    try expectInt(func, &.{Result.fromInt(i64_ty, 0)}, i64_ty, 0);
    try expectInt(func, &.{Result.fromInt(i64_ty, 1)}, i64_ty, 1);
    try expectInt(func, &.{Result.fromInt(i64_ty, 5)}, i64_ty, 120);
    try expectInt(func, &.{Result.fromInt(i64_ty, 10)}, i64_ty, 3628800);
}

test "memory operations" {
    const source =
        \\data $negw = { w -1 }
        \\function w $word() {
        \\@start
        \\  %p =l alloc8 16
        \\  storew 305419896, %p
        \\  %r =w loadw %p
        \\  ret %r
        \\}
        \\function l $ldsw() {
        \\@start
        \\  %r =l loadsw $negw
        \\  ret %r
        \\}
        \\function l $lduw() {
        \\@start
        \\  %r =l loaduw $negw
        \\  ret %r
        \\}
        \\function l $ldwl() {
        \\@start
        \\  %r =l loadw $negw
        \\  ret %r
        \\}
        \\function w $loadsb() {
        \\@start
        \\  %p =l alloc4 4
        \\  storeb 128, %p
        \\  %r =w loadsb %p
        \\  ret %r
        \\}
        \\function w $loadub() {
        \\@start
        \\  %p =l alloc4 4
        \\  storeb 128, %p
        \\  %r =w loadub %p
        \\  ret %r
        \\}
        \\function w $half() {
        \\@start
        \\  %p =l alloc16 8
        \\  storeh 32769, %p
        \\  %s =w loadsh %p
        \\  %u =w loaduh %p
        \\  %r =w add %s, %u
        \\  ret %r
        \\}
        \\function l $longs() {
        \\@start
        \\  %p =l alloc8 32
        \\  storel 1234605616436508552, %p
        \\  %r =l loadl %p
        \\  ret %r
        \\}
        \\function w $stackarg(l %n) {
        \\@start
        \\  %p =l alloc4 %n
        \\  storew 77, %p
        \\  %r =w loadw %p
        \\  ret %r
        \\}
        \\function s $single(s %x) {
        \\@start
        \\  %p =l alloc4 4
        \\  stores %x, %p
        \\  %r =s loads %p
        \\  ret %r
        \\}
        \\function d $double(d %x) {
        \\@start
        \\  %p =l alloc8 8
        \\  stored %x, %p
        \\  %r =d loadd %p
        \\  ret %r
        \\}
        \\
    ;
    const ctx = try load(source);
    defer unload(ctx);
    const i32_ty = try ctx.typeInt(32);
    const i64_ty = try ctx.typeInt(64);
    const f32_ty = try ctx.typeFloat(32);
    const f64_ty = try ctx.typeFloat(64);

    try expectInt(try findFunc(ctx, "word"), &.{}, i32_ty, 305419896);
    try expectInt(try findFunc(ctx, "ldsw"), &.{}, i64_ty, -1);
    try expectInt(try findFunc(ctx, "lduw"), &.{}, i64_ty, 0xffffffff);
    try expectInt(try findFunc(ctx, "ldwl"), &.{}, i64_ty, -1);
    try expectInt(try findFunc(ctx, "loadsb"), &.{}, i32_ty, -128);
    try expectInt(try findFunc(ctx, "loadub"), &.{}, i32_ty, 128);
    try expectInt(try findFunc(ctx, "half"), &.{}, i32_ty, 2);
    try expectInt(try findFunc(ctx, "longs"), &.{}, i64_ty, 1234605616436508552);
    try expectInt(try findFunc(ctx, "stackarg"), &.{Result.fromInt(i64_ty, 4)}, i32_ty, 77);
    try expectFloat32(try findFunc(ctx, "single"), &.{float32Arg(f32_ty, 1.5)}, f32_ty, 1.5);
    try expectFloat64(try findFunc(ctx, "double"), &.{float64Arg(f64_ty, -2.25)}, f64_ty, -2.25);
}

test "data definitions and globals" {
    const source =
        \\type :pair = { w, w }
        \\type :opaque = align 8 { 16 }
        \\section ".data"
        \\export data $bytes = { b 0x41, h 0x1234 }
        \\data $pad = { b 7, z 3, b 9 }
        \\data $aligned = align 4 { b 1, align 4, b 2 }
        \\data $floats = { s 1.5, d d_2.5 }
        \\data $str = { b "a\n\t\\\"\x41\101", b 0 }
        \\data $big = { b "0123456789abcdefghijklmnopqrstuvwxyz" }
        \\function w $big30() {
        \\@start
        \\  %p =l copy $big
        \\  %q =l add %p, 30
        \\  %r =w loadub %q
        \\  ret %r
        \\}
        \\function w $byte0() {
        \\@start
        \\  %p =l copy $bytes
        \\  %r =w loadub %p
        \\  ret %r
        \\}
        \\function w $pad4() {
        \\@start
        \\  %p =l copy $pad
        \\  %q =l add %p, 4
        \\  %r =w loadub %q
        \\  ret %r
        \\}
        \\function w $align4() {
        \\@start
        \\  %p =l copy $aligned
        \\  %q =l add %p, 4
        \\  %r =w loadub %q
        \\  ret %r
        \\}
        \\function s $f0() {
        \\@start
        \\  %p =l copy $floats
        \\  %r =s loads %p
        \\  ret %r
        \\}
        \\function d $f1() {
        \\@start
        \\  %p =l copy $floats
        \\  %q =l add %p, 4
        \\  %r =d loadd %q
        \\  ret %r
        \\}
        \\function w $stroff(w %i) {
        \\@start
        \\  %p =l copy $str
        \\  %i64 =l extuw %i
        \\  %q =l add %p, %i64
        \\  %r =w loadub %q
        \\  ret %r
        \\}
        \\
    ;
    const ctx = try load(source);
    defer unload(ctx);
    const mod = moduleOf(ctx);
    const i32_ty = try ctx.typeInt(32);
    const f32_ty = try ctx.typeFloat(32);
    const f64_ty = try ctx.typeFloat(64);

    const bytes = mod.global_map.get("bytes") orelse return error.MissingGlobal;
    try std.testing.expectEqual(@as(usize, 3), bytes.init.?.len);
    try std.testing.expectEqualSlices(u8, &.{ 0x41, 0x34, 0x12 }, bytes.init.?[0..3]);
    const aligned = mod.global_map.get("aligned") orelse return error.MissingGlobal;
    try std.testing.expect(aligned.alignment == 4);

    try expectInt(try findFunc(ctx, "byte0"), &.{}, i32_ty, 0x41);
    try expectInt(try findFunc(ctx, "big30"), &.{}, i32_ty, 'u');
    try expectInt(try findFunc(ctx, "pad4"), &.{}, i32_ty, 9);
    try expectInt(try findFunc(ctx, "align4"), &.{}, i32_ty, 2);
    try expectFloat32(try findFunc(ctx, "f0"), &.{}, f32_ty, 1.5);
    try expectFloat64(try findFunc(ctx, "f1"), &.{}, f64_ty, 2.5);

    const str = try findFunc(ctx, "stroff");
    const expected = [_]i128{ 'a', '\n', '\t', '\\', '"', 'A', 'A', 0 };
    for (expected, 0..) |byte, i| {
        try expectInt(str, &.{Result.fromInt(i32_ty, @intCast(i))}, i32_ty, byte);
    }
}

test "conversions" {
    const source =
        \\function l $extsw(w %x) {
        \\@start
        \\  %r =l extsw %x
        \\  ret %r
        \\}
        \\function l $extuw(w %x) {
        \\@start
        \\  %r =l extuw %x
        \\  ret %r
        \\}
        \\function l $exts_l(w %x) {
        \\@start
        \\  %r =l exts %x
        \\  ret %r
        \\}
        \\function l $extu_l(w %x) {
        \\@start
        \\  %r =l extu %x
        \\  ret %r
        \\}
        \\function w $extsb(w %x) {
        \\@start
        \\  %r =w extsb %x
        \\  ret %r
        \\}
        \\function l $extub(w %x) {
        \\@start
        \\  %r =l extub %x
        \\  ret %r
        \\}
        \\function w $extsh(w %x) {
        \\@start
        \\  %r =w extsh %x
        \\  ret %r
        \\}
        \\function w $extuh(w %x) {
        \\@start
        \\  %r =w extuh %x
        \\  ret %r
        \\}
        \\function d $fext(s %x) {
        \\@start
        \\  %r =d exts %x
        \\  ret %r
        \\}
        \\function s $ftrunc(d %x) {
        \\@start
        \\  %r =s truncd %x
        \\  ret %r
        \\}
        \\function w $stosi(s %x) {
        \\@start
        \\  %r =w stosi %x
        \\  ret %r
        \\}
        \\function w $stoui(s %x) {
        \\@start
        \\  %r =w stoui %x
        \\  ret %r
        \\}
        \\function l $dtosi(d %x) {
        \\@start
        \\  %r =l dtosi %x
        \\  ret %r
        \\}
        \\function l $dtoui(d %x) {
        \\@start
        \\  %r =l dtoui %x
        \\  ret %r
        \\}
        \\function d $swtof(w %x) {
        \\@start
        \\  %r =d swtof %x
        \\  ret %r
        \\}
        \\function d $uwtof(w %x) {
        \\@start
        \\  %r =d uwtof %x
        \\  ret %r
        \\}
        \\function s $sltof(l %x) {
        \\@start
        \\  %r =s sltof %x
        \\  ret %r
        \\}
        \\function d $ultof(l %x) {
        \\@start
        \\  %r =d ultof %x
        \\  ret %r
        \\}
        \\function w $castsw(s %x) {
        \\@start
        \\  %r =w cast %x
        \\  ret %r
        \\}
        \\function s $castws(w %x) {
        \\@start
        \\  %r =s cast %x
        \\  ret %r
        \\}
        \\
    ;
    const ctx = try load(source);
    defer unload(ctx);
    const i32_ty = try ctx.typeInt(32);
    const i64_ty = try ctx.typeInt(64);
    const f32_ty = try ctx.typeFloat(32);
    const f64_ty = try ctx.typeFloat(64);

    try expectInt(try findFunc(ctx, "extsw"), &.{Result.fromInt(i32_ty, -1)}, i64_ty, -1);
    try expectInt(try findFunc(ctx, "extuw"), &.{Result.fromInt(i32_ty, -1)}, i64_ty, 0xffffffff);
    try expectInt(try findFunc(ctx, "exts_l"), &.{Result.fromInt(i32_ty, -1)}, i64_ty, -1);
    try expectInt(try findFunc(ctx, "extu_l"), &.{Result.fromInt(i32_ty, -1)}, i64_ty, 0xffffffff);
    try expectInt(try findFunc(ctx, "extsb"), &.{Result.fromInt(i32_ty, 0x80)}, i32_ty, -128);
    try expectInt(try findFunc(ctx, "extub"), &.{Result.fromInt(i32_ty, 0x80)}, i64_ty, 128);
    try expectInt(try findFunc(ctx, "extsh"), &.{Result.fromInt(i32_ty, 0x8001)}, i32_ty, -32767);
    try expectInt(try findFunc(ctx, "extuh"), &.{Result.fromInt(i32_ty, 0x8001)}, i32_ty, 32769);
    try expectFloat64(try findFunc(ctx, "fext"), &.{float32Arg(f32_ty, 1.5)}, f64_ty, 1.5);
    try expectFloat32(try findFunc(ctx, "ftrunc"), &.{float64Arg(f64_ty, 2.5)}, f32_ty, 2.5);
    try expectInt(try findFunc(ctx, "stosi"), &.{float32Arg(f32_ty, -7.9)}, i32_ty, -7);
    try expectInt(try findFunc(ctx, "stoui"), &.{float32Arg(f32_ty, 7.9)}, i32_ty, 7);
    try expectInt(try findFunc(ctx, "dtosi"), &.{float64Arg(f64_ty, -12.9)}, i64_ty, -12);
    try expectInt(try findFunc(ctx, "dtoui"), &.{float64Arg(f64_ty, 12.9)}, i64_ty, 12);
    try expectFloat64(try findFunc(ctx, "swtof"), &.{Result.fromInt(i32_ty, -3)}, f64_ty, -3.0);
    try expectFloat64(try findFunc(ctx, "uwtof"), &.{Result.fromInt(i32_ty, -1)}, f64_ty, 4294967295.0);
    try expectFloat32(try findFunc(ctx, "sltof"), &.{Result.fromInt(i64_ty, 42)}, f32_ty, 42.0);
    try expectFloat64(try findFunc(ctx, "ultof"), &.{Result.fromInt(i64_ty, 100)}, f64_ty, 100.0);
    try expectInt(try findFunc(ctx, "castsw"), &.{float32Arg(f32_ty, 1.0)}, i32_ty, 0x3f800000);
    try expectFloat32(try findFunc(ctx, "castws"), &.{Result.fromInt(i32_ty, 0x3f800000)}, f32_ty, 1.0);
}

test "calls, recursion, externs and indirect" {
    const source =
        \\function w $getlater() {
        \\@start
        \\  %p =l copy $later
        \\  %r =w loadub %p
        \\  ret %r
        \\}
        \\function w $calllater(w %x) {
        \\@start
        \\  %r =w call $laterfn(w %x)
        \\  ret %r
        \\}
        \\function w $laterfn(w %x) {
        \\@start
        \\  %r =w add %x, 5
        \\  ret %r
        \\}
        \\function l $fact(l %n) {
        \\@start
        \\  %c =w cslel %n, 1
        \\  jnz %c, @base, @rec
        \\@base
        \\  ret 1
        \\@rec
        \\  %n1 =l sub %n, 1
        \\  %sub =l call $fact(l %n1)
        \\  %r =l mul %n, %sub
        \\  ret %r
        \\}
        \\function w $inc(w %x) {
        \\@start
        \\  %r =w add %x, 1
        \\  ret %r
        \\}
        \\function w $twice(w %x) {
        \\@start
        \\  %a =w call $inc(w %x)
        \\  %b =w call $inc(%a)
        \\  ret %b
        \\}
        \\function w $call_ext(w %x) {
        \\@start
        \\  %r =w call $ext_symbol(w %x)
        \\  ret %r
        \\}
        \\function w $variadic(l %fmt, w %x) {
        \\@start
        \\  %r =w call $printf(l %fmt, ..., w %x)
        \\  ret %r
        \\}
        \\function w $forward_call(w %x) {
        \\@start
        \\  %r =w call $inc(%x)
        \\  ret %r
        \\}
        \\function w $indirect(w %x, l %fp) {
        \\@start
        \\  %r =w call %fp(w %x)
        \\  ret %r
        \\}
        \\function void $set(w %x, l %p) {
        \\@start
        \\  storew %x, %p
        \\  ret
        \\}
        \\function w $use_set() {
        \\@start
        \\  %p =l alloc4 4
        \\  call $set(w 7, l %p)
        \\  %r =w loadw %p
        \\  ret %r
        \\}
        \\function $extvoid() {
        \\@start
        \\  call $zero_arg_void()
        \\  call $one_arg_void(w 1)
        \\  ret
        \\}
        \\data $later = { b 65 }
        \\
    ;
    const ctx = try load(source);
    defer unload(ctx);
    const i32_ty = try ctx.typeInt(32);
    const i64_ty = try ctx.typeInt(64);

    try expectInt(try findFunc(ctx, "getlater"), &.{}, i32_ty, 65);
    try expectInt(try findFunc(ctx, "calllater"), &.{Result.fromInt(i32_ty, 10)}, i32_ty, 15);
    try expectInt(try findFunc(ctx, "use_set"), &.{}, i32_ty, 7);
    try expectInt(try findFunc(ctx, "fact"), &.{Result.fromInt(i64_ty, 6)}, i64_ty, 720);
    try expectInt(try findFunc(ctx, "twice"), &.{Result.fromInt(i32_ty, 10)}, i32_ty, 12);
    try expectInt(try findFunc(ctx, "forward_call"), &.{Result.fromInt(i32_ty, 10)}, i32_ty, 11);
    try std.testing.expectError(
        error.UnsupportedExternalCall,
        interp.evalFunction(gpa, try findFunc(ctx, "call_ext"), &.{Result.fromInt(i32_ty, 1)}),
    );
    try std.testing.expectError(
        error.UnsupportedExternalCall,
        interp.evalFunction(gpa, try findFunc(ctx, "variadic"), &.{ Result.fromInt(i64_ty, 0), Result.fromInt(i32_ty, 1) }),
    );
    try std.testing.expectError(
        error.UnsupportedIndirectCall,
        interp.evalFunction(gpa, try findFunc(ctx, "indirect"), &.{ Result.fromInt(i32_ty, 1), Result.fromInt(i64_ty, 0) }),
    );

    const call_ext = try findFunc(ctx, "call_ext");
    const call_inst = call_ext.entry.?.first.?;
    switch (call_inst.extra.call.callee) {
        .symbol => |name| try std.testing.expectEqualStrings("ext_symbol", name),
        else => return error.ExpectedSymbolCall,
    }
}

test "malformed input errors" {
    try std.testing.expectError(error.InvalidToken, importErr("%"));
    try std.testing.expectError(error.UnterminatedString, importErr("data $x = { b \"abc }"));
    try std.testing.expectError(error.UnexpectedEof, importErr("function w $f() { @start ret 1"));
    try std.testing.expectError(error.UnknownOp, importErr("function w $f() {\n@start\n%x =w frobnicate 1\nret 1\n}"));
    try std.testing.expectError(error.UndefinedValue, importErr("function w $f() {\n@start\nret %nope\n}"));
    try std.testing.expectError(error.UndefinedBlock, importErr("function w $f() {\n@start\njmp @missing\n}"));
    try std.testing.expectError(error.DuplicateBlock, importErr("function w $f() {\n@a\nret 1\n@a\nret 2\n}"));
    try std.testing.expectError(error.DuplicateValue, importErr("function w $f() {\n@start\n%x =w copy 1\n%x =w copy 2\nret %x\n}"));
    try std.testing.expectError(error.MissingTerminator, importErr("function w $f() {\n@start\n%x =w copy 1\n}"));
    try std.testing.expectError(error.MissingPhiIncoming, importErr(
        "function w $f(w %c) {\n@start\njnz %c, @a, @b\n@a\njmp @end\n@b\njmp @end\n@end\n%x =w phi @a 1\nret %x\n}",
    ));
    try std.testing.expectError(error.DuplicatePhiPredecessor, importErr(
        "function w $f() {\n@start\njmp @end\n@end\n%x =w phi @start 1, @start 2\nret %x\n}",
    ));
    try std.testing.expectError(error.InvalidReturn, importErr("function w $f() {\n@start\nret\n}"));
    try std.testing.expectError(error.InvalidReturn, importErr("function $f() {\n@start\nret 1\n}"));
    try std.testing.expectError(error.UnsupportedAggregateType, importErr("function :t $f() {\n@start\nret\n}"));
    try std.testing.expectError(error.UnsupportedEnvParameter, importErr("function w $f(env %e) {\n@start\nret 0\n}"));
    try std.testing.expectError(error.UnsupportedDataRelocation, importErr("data $a = { l 0 }\ndata $b = { w $a }"));
    try std.testing.expectError(error.InvalidAlignment, importErr("data $x = align 3 { b 1 }"));
    try std.testing.expectError(error.InvalidAlignment, importErr("data $x = { align 6, b 1 }"));
    try std.testing.expectError(error.InvalidNumber, importErr("function w $f() {\n@start\n%x =w copy 0xzz\nret %x\n}"));
    try std.testing.expectError(error.InvalidEscape, importErr("data $x = { b \"\\q\" }"));
    try std.testing.expectError(error.EmptyData, importErr("data $x = {}"));
    try std.testing.expectError(error.BlockTerminated, importErr(
        "function w $f() {\n@start\nret 1\njmp @start\n}",
    ));
}

fn importErr(source: []const u8) !void {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    _ = try qbe.importModule(gpa, &ctx, source);
}

test "data references to symbols become global relocations" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const module = try qbe.importModule(std.testing.allocator, &ctx,
        \\data $text = { b "hi", b 0 }
        \\data $table = { l $text, l $text + 1, w 7 }
    );
    const table = module.global_map.get("table").?;
    try std.testing.expectEqual(@as(usize, 2), table.relocs.len);
    try std.testing.expectEqual(@as(u32, 8), table.relocs[1].offset);
    try std.testing.expectEqual(@as(i64, 1), table.relocs[1].addend);
    try std.testing.expectEqualStrings("text", table.relocs[1].symbol);
}
