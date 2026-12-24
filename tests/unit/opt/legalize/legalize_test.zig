const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const types = @import("../../../../src/ir/types.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const legalize = @import("../../../../src/opt/legalize/mod.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");
const object = @import("../../../../src/emit/mod.zig");

const alloc = std.testing.allocator;

fn evalInterp(source: []const u8, name: []const u8, arg: i64) !i64 {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    try verifier.verifyModule(alloc, module);
    const func = module.findFunction(name) orelse return error.MissingFunction;
    const i64_ty = try ctx.typeInt(64);
    const result = try interp.evalFunction(alloc, func, &.{
        .{ .ty = i64_ty, .bits = @as(u64, @bitCast(arg)) },
    });
    defer result.deinit(alloc);
    return @bitCast(@as(u64, @truncate(result.bits)));
}

fn evalJit(source: []const u8, name: []const u8, arg: i64, opt_level: u8) !i64 {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = opt_level });
    const addr = jit.lookup(name) orelse return error.MissingFunction;
    const compiled: *const fn (i64) callconv(.c) i64 = @ptrCast(@alignCast(addr));
    return compiled(arg);
}

fn expectMatches(source: []const u8, name: []const u8, arg: i64) !void {
    const expected = try evalInterp(source, name, arg);
    for ([_]u8{ 0, 2 }) |level| {
        const actual = try evalJit(source, name, arg, level);
        try std.testing.expectEqual(expected, actual);
    }
}

test "legalization handles promoted arithmetic and memory" {
    const source =
        \\func @promoted(%x: i64) -> i64 {
        \\entry:
        \\  %a = trunc.i24 %x
        \\  %seven = const.i24 7
        \\  %m = mul.i24 %a, %seven
        \\  %three = const.i24 3
        \\  %d = add.i24 %m, %three
        \\  %zero24 = const.i24 0
        \\  %cmp = icmp.slt.i24 %d, %zero24
        \\  %di = sext.i64 %d
        \\  %w = sext.i64 %cmp
        \\  %sum = add.i64 %di, %w
        \\  %slot = alloca.i24 2, align 4
        \\  store.i24 %slot, %d, align 4
        \\  %off = const.i64 4
        \\  %slot2 = ptradd %slot, %off
        \\  store.i24 %slot2, %m, align 4
        \\  %back = load.i24 %slot2, align 4
        \\  %bi = sext.i64 %back
        \\  %r = add.i64 %sum, %bi
        \\  ret %r
        \\}
    ;
    for ([_]i64{ -20, -1, 0, 5, 123456 }) |arg| {
        try expectMatches(source, "promoted", arg);
    }
}

test "legalization handles wide shifts, selects, and signed comparisons" {
    const source =
        \\func @wide_shift(%x: i64) -> i64 {
        \\entry:
        \\  %a = sext.i128 %x
        \\  %sh = const.i128 17
        \\  %l = shl.i128 %a, %sh
        \\  %lr = lshr.i128 %l, %sh
        \\  %ar = ashr.i128 %l, %sh
        \\  %zero = const.i128 0
        \\  %neg = icmp.slt.i128 %a, %zero
        \\  %sel = select %neg, %ar, %lr
        \\  %r = trunc.i64 %sel
        \\  ret %r
        \\}
    ;
    for ([_]i64{ -123456789, -1, 0, 1, 123456789 }) |arg| {
        try expectMatches(source, "wide_shift", arg);
    }
}

test "legalization handles wide arithmetic" {
    const source =
        \\func @wide_arith(%x: i64) -> i64 {
        \\entry:
        \\  %a = sext.i128 %x
        \\  %big = const.i128 340282366920938463463374607431768211
        \\  %sum = add.i128 %a, %big
        \\  %prod = mul.i128 %sum, %a
        \\  %bits = xor.i128 %prod, %a
        \\  %zero = const.i128 0
        \\  %lt = icmp.slt.i128 %bits, %zero
        \\  %eq = icmp.eq.i128 %bits, %prod
        \\  %flag = xor.i1 %lt, %eq
        \\  %one = const.i128 1
        \\  %chosen = select %flag, %bits, %one
        \\  %r = trunc.i64 %chosen
        \\  ret %r
        \\}
    ;
    for ([_]i64{ -7, -1, 0, 3, 999999 }) |arg| {
        try expectMatches(source, "wide_arith", arg);
    }
}

test "legalization expands wide memory and globals" {
    const source =
        \\global @slot: i128 = 0
        \\func @wide_mem(%x: i64) -> i64 {
        \\entry:
        \\  %a = sext.i128 %x
        \\  %big = const.i128 12345678901234567890
        \\  %v = add.i128 %a, %big
        \\  %p = global.addr @slot
        \\  store.i128 %p, %v, align 16
        \\  %loaded = load.i128 %p, align 16
        \\  %buf = alloca.i128 1, align 16
        \\  store.i128 %buf, %loaded, align 16
        \\  %again = load.i128 %buf, align 16
        \\  %r = trunc.i64 %again
        \\  ret %r
        \\}
    ;
    for ([_]i64{ -9, 0, 77 }) |arg| {
        try expectMatches(source, "wide_mem", arg);
    }
}

test "legalization expands wide parameters returns and calls" {
    const source =
        \\func @sub(%a: i128, %b: i128) -> i128 {
        \\entry:
        \\  %r = sub.i128 %a, %b
        \\  ret %r
        \\}
        \\func @wide_call(%x: i64) -> i64 {
        \\entry:
        \\  %a = sext.i128 %x
        \\  %big = const.i128 12345678901234567890
        \\  %v = call.i128 @sub(%a, %big)
        \\  %prod = mul.i128 %v, %a
        \\  %r = trunc.i64 %prod
        \\  ret %r
        \\}
    ;
    for ([_]i64{ -5, 0, 42 }) |arg| {
        try expectMatches(source, "wide_call", arg);
    }
}

test "legalization module passes verifier and removes unsupported value widths" {
    const source =
        \\func @f(%x: i24) -> i24 {
        \\entry:
        \\  %one = const.i24 1
        \\  %r = add.i24 %x, %one
        \\  ret %r
        \\}
    ;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    try verifier.verifyModule(alloc, module);
    const changed = try legalize.legalizeModule(alloc, module, .{});
    try std.testing.expect(changed);
    try verifier.verifyModule(alloc, module);
    const func = module.findFunction("f").?;
    try std.testing.expectEqual(@as(u16, 32), func.ret_type.bits);
    for (func.params.items) |param| {
        try std.testing.expectEqual(@as(u16, 32), param.ty.bits);
    }
}

test "legalization handles promoted division shifts and conversions" {
    const source =
        \\func @promoted_ops(%x: i64) -> i64 {
        \\entry:
        \\  %a = trunc.i33 %x
        \\  %b = const.i33 17
        \\  %q = sdiv.i33 %a, %b
        \\  %r = srem.i33 %a, %b
        \\  %u = urem.i33 %a, %b
        \\  %shift = const.i33 7
        \\  %sh = ashr.i33 %a, %shift
        \\  %q64 = sext.i64 %q
        \\  %r64 = sext.i64 %r
        \\  %u64 = zext.i64 %u
        \\  %sh64 = sext.i64 %sh
        \\  %t1 = add.i64 %q64, %r64
        \\  %t2 = add.i64 %t1, %u64
        \\  %res = add.i64 %t2, %sh64
        \\  ret %res
        \\}
    ;
    for ([_]i64{ -100000, -1, 0, 123456, 9999999999 }) |arg| {
        try expectMatches(source, "promoted_ops", arg);
    }
}

test "legalization handles promoted signed and unsigned float conversions" {
    const source =
        \\func @promoted_float(%x: i64) -> i64 {
        \\entry:
        \\  %a = trunc.i24 %x
        \\  %half = const.f64 0.5
        \\  %f = sitofp.f64 %a
        \\  %g = fadd.f64 %f, %half
        \\  %back = fptosi.i24 %g
        \\  %r = sext.i64 %back
        \\  ret %r
        \\}
    ;
    for ([_]i64{ -1000, -1, 0, 77, 12345 }) |arg| {
        try expectMatches(source, "promoted_float", arg);
    }
}

test "legalization expands wide division and remainder" {
    const source =
        \\func @wide_div(%x: i64) -> i64 {
        \\entry:
        \\  %a = sext.i128 %x
        \\  %b = const.i128 1000000000000000003
        \\  %q = sdiv.i128 %a, %b
        \\  %r = srem.i128 %a, %b
        \\  %u = udiv.i128 %a, %b
        \\  %ur = urem.i128 %a, %b
        \\  %sum1 = add.i128 %q, %r
        \\  %sum2 = add.i128 %u, %ur
        \\  %sum = add.i128 %sum1, %sum2
        \\  %out = trunc.i64 %sum
        \\  ret %out
        \\}
    ;
    for ([_]i64{ -1000000007, -1, 0, 123456789, 999999999999 }) |arg| {
        try expectMatches(source, "wide_div", arg);
    }
}

test "legalization handles wide 256-bit values in registers" {
    const source =
        \\func @wide256(%x: i64) -> i64 {
        \\entry:
        \\  %a = sext.i256 %x
        \\  %big = const.i256 123456789012345678901234567890123456789
        \\  %sum = add.i256 %a, %big
        \\  %prod = mul.i256 %sum, %a
        \\  %sh = const.i256 65
        \\  %shifted = xor.i256 %prod, %sh
        \\  %shr = lshr.i256 %shifted, %sh
        \\  %out = trunc.i64 %shr
        \\  ret %out
        \\}
    ;
    for ([_]i64{ -3, 0, 7, 1000003 }) |arg| {
        try expectMatches(source, "wide256", arg);
    }
}

test "legalization expands wide division across full limbs" {
    const source =
        \\func @wide_div_full(%x: i64) -> i64 {
        \\entry:
        \\  %seed = sext.i128 %x
        \\  %sixty4 = const.i128 64
        \\  %hi = shl.i128 %seed, %sixty4
        \\  %low = zext.i128 %x
        \\  %a = or.i128 %hi, %low
        \\  %b = const.i128 1000000000000000003
        \\  %q = sdiv.i128 %a, %b
        \\  %r = srem.i128 %a, %b
        \\  %out = xor.i128 %q, %r
        \\  %res = trunc.i64 %out
        \\  ret %res
        \\}
    ;
    for ([_]i64{ -1000000007, -1, 0, 123456789, 999999999999 }) |arg| {
        try expectMatches(source, "wide_div_full", arg);
    }
}

test "legalization rewrites block parameters and backedges for wide and promoted loops" {
    const source =
        \\func @loop_wide(%n: i64) -> i64 {
        \\entry:
        \\  %zero = const.i64 0
        \\  %pos = icmp.sgt.i64 %n, %zero
        \\  %z128 = sext.i128 %zero
        \\  brif %pos, head(%zero, %z128), done(%zero, %z128)
        \\head(%i: i64, %acc: i128):
        \\  %one = const.i64 1
        \\  %iwide = sext.i128 %i
        \\  %acc2 = add.i128 %acc, %iwide
        \\  %i2 = add.i64 %i, %one
        \\  %more = icmp.slt.i64 %i2, %n
        \\  brif %more, head(%i2, %acc2), done(%i2, %acc2)
        \\done(%d: i64, %final: i128):
        \\  %small = trunc.i24 %final
        \\  %out = sext.i64 %small
        \\  %sum = add.i64 %out, %d
        \\  ret %sum
        \\}
    ;
    for ([_]i64{ 0, 1, 10, 100 }) |arg| {
        try expectMatches(source, "loop_wide", arg);
    }
}

test "legalization compiles promoted and wide code for every target" {
    const source =
        \\func @helper(%a: i128, %b: i128) -> i128 {
        \\entry:
        \\  %r = add.i128 %a, %b
        \\  ret %r
        \\}
        \\func @entry(%x: i24) -> i128 {
        \\entry:
        \\  %wide = sext.i128 %x
        \\  %big = const.i128 12345678901234567890
        \\  %r = call.i128 @helper(%wide, %big)
        \\  ret %r
        \\}
    ;
    for ([_]object.Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const module = try text.parseModule(alloc, &ctx, source);
        const bytes = try object.emitObjectBytesForArch(alloc, module, .{ .opt_level = 2 }, arch);
        defer alloc.free(bytes);
        try std.testing.expect(bytes.len > 0);
    }
}

test "legalization handles checked arithmetic at promoted legal and wide widths" {
    const source =
        \\func @checked_mix(%x: i64) -> i64 {
        \\entry:
        \\  %a = sext.i128 %x
        \\  %b = const.i128 340282366920938463463374607431768211
        \\  %t1 = add.ovf.s.i128 %a, %b
        \\  %r1 = extract.0 %t1
        \\  %f1 = extract.1 %t1
        \\  %t2 = sub.ovf.u.i128 %r1, %a
        \\  %r2 = extract.0 %t2
        \\  %f2 = extract.1 %t2
        \\  %t3 = mul.ovf.s.i128 %r2, %b
        \\  %r3 = extract.0 %t3
        \\  %f3 = extract.1 %t3
        \\  %lo = trunc.i64 %r3
        \\  %fz1 = zext.i64 %f1
        \\  %fz2 = zext.i64 %f2
        \\  %fz3 = zext.i64 %f3
        \\  %s1 = add.i64 %lo, %fz1
        \\  %s2 = add.i64 %s1, %fz2
        \\  %s3 = add.i64 %s2, %fz3
        \\  %x24 = trunc.i24 %x
        \\  %t4 = add.ovf.s.i24 %x24, %x24
        \\  %r4 = extract.0 %t4
        \\  %f4 = extract.1 %t4
        \\  %r4i = sext.i64 %r4
        \\  %f4i = zext.i64 %f4
        \\  %s4 = add.i64 %s3, %r4i
        \\  %s5 = add.i64 %s4, %f4i
        \\  %t5 = mul.ovf.u.i24 %r4, %r4
        \\  %r5 = extract.0 %t5
        \\  %f5 = extract.1 %t5
        \\  %r5i = zext.i64 %r5
        \\  %f5i = zext.i64 %f5
        \\  %s6 = xor.i64 %s5, %r5i
        \\  %res = add.i64 %s6, %f5i
        \\  ret %res
        \\}
    ;
    for ([_]i64{ -1000000007, -1, 0, 3, 999999999999, 123456789012 }) |arg| {
        try expectMatches(source, "checked_mix", arg);
    }
}

test "legalization handles wide float conversions" {
    const source =
        \\func @wide_float(%x: i64) -> i64 {
        \\entry:
        \\  %a = sext.i128 %x
        \\  %big = const.i128 123456789012345678901234567890
        \\  %v = add.i128 %a, %big
        \\  %f = sitofp.f64 %v
        \\  %g = fadd.f64 %f, %f
        \\  %back = fptosi.i128 %g
        \\  %fb = sitofp.f32 %v
        \\  %backf = fptosi.i128 %fb
        \\  %sum = add.i128 %back, %backf
        \\  %uconst = const.i128 170141183460469231731687303715884105728
        \\  %uf = uitofp.f64 %uconst
        \\  %uback = fptoui.i128 %uf
        \\  %ucmp = icmp.eq.i128 %uback, %uconst
        \\  %ucmpi = zext.i64 %ucmp
        \\  %r = trunc.i64 %sum
        \\  %res = xor.i64 %r, %ucmpi
        \\  ret %res
        \\}
    ;
    for ([_]i64{ -1000, -1, 0, 77, 12345 }) |arg| {
        try expectMatches(source, "wide_float", arg);
    }
}

test "legalization lowers returns wider than two limbs and multi-element tuples" {
    const source =
        \\func @ret256(%x: i64) -> i256 {
        \\entry:
        \\  %a = sext.i256 %x
        \\  %big = const.i256 123456789012345678901234567890123456789
        \\  %r = add.i256 %a, %big
        \\  ret %r
        \\}
        \\func @call256(%x: i64) -> i64 {
        \\entry:
        \\  %v = call.i256 @ret256(%x)
        \\  %lo = trunc.i64 %v
        \\  %sh = const.i256 64
        \\  %hi = lshr.i256 %v, %sh
        \\  %hi64 = trunc.i64 %hi
        \\  %res = xor.i64 %lo, %hi64
        \\  ret %res
        \\}
        \\func @triple(%x: i64) -> (i64, i64, i64) {
        \\entry:
        \\  %one = const.i64 1
        \\  %two = const.i64 2
        \\  %a = add.i64 %x, %one
        \\  %b = add.i64 %x, %two
        \\  %c = mul.i64 %x, %two
        \\  ret %a, %b, %c
        \\}
        \\func @call_triple(%x: i64) -> i64 {
        \\entry:
        \\  %a, %b, %c = call @triple(%x)
        \\  %ab = add.i64 %a, %b
        \\  %res = add.i64 %ab, %c
        \\  ret %res
        \\}
        \\func @mixed(%x: i64) -> (i64, i128, i64) {
        \\entry:
        \\  %w = sext.i128 %x
        \\  %one = const.i64 1
        \\  %y = add.i64 %x, %one
        \\  ret %x, %w, %y
        \\}
        \\func @call_mixed(%x: i64) -> i64 {
        \\entry:
        \\  %a, %w, %c = call @mixed(%x)
        \\  %lo = trunc.i64 %w
        \\  %ab = add.i64 %a, %lo
        \\  %res = add.i64 %ab, %c
        \\  ret %res
        \\}
    ;
    for ([_]i64{ -1000, -1, 0, 7, 123456789 }) |arg| {
        try expectMatches(source, "call256", arg);
        try expectMatches(source, "call_triple", arg);
        try expectMatches(source, "call_mixed", arg);
    }
}

test "legalization handles trapping arithmetic and bounds at wide and promoted widths" {
    const source =
        \\func @trap_safe(%x: i64) -> i64 {
        \\entry:
        \\  %a = sext.i128 %x
        \\  %one = const.i128 1
        \\  %r = add.trap.s.i128 %a, %one, trap 42
        \\  %x24 = trunc.i24 %x
        \\  %two24 = const.i24 2
        \\  %m = mul.trap.s.i24 %x24, %two24, trap 7
        \\  %mi = sext.i128 %m
        \\  %sum = add.i128 %r, %mi
        \\  %out = trunc.i64 %sum
        \\  ret %out
        \\}
        \\func @bounds_wide(%x: i64) -> i64 {
        \\entry:
        \\  %a = sext.i128 %x
        \\  %len = const.i128 1000000000000
        \\  check.bounds %a, %len, trap 9
        \\  %x24 = trunc.i24 %x
        \\  %len24 = const.i24 50
        \\  check.bounds %x24, %len24, trap 11
        \\  %r = trunc.i64 %a
        \\  ret %r
        \\}
    ;
    for ([_]i64{ 0, 1, 7, 40 }) |arg| {
        try expectMatches(source, "trap_safe", arg);
        try expectMatches(source, "bounds_wide", arg);
    }
    for ([_]i64{ -1000, -1 }) |arg| {
        try expectMatches(source, "trap_safe", arg);
    }

    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    try verifier.verifyModule(alloc, module);
    _ = try legalize.legalizeModule(alloc, module, .{});
    try verifier.verifyModule(alloc, module);
    var saw_check = false;
    for (module.findFunction("trap_safe").?.values.items) |value| {
        if (value.op == .check_bounds and value.trap_code == 42) saw_check = true;
    }
    try std.testing.expect(saw_check);
}

test "legalization handles wide 256-bit float conversions" {
    const source =
        \\func @wide_float256(%x: i64) -> i64 {
        \\entry:
        \\  %a = sext.i256 %x
        \\  %big = const.i256 123456789012345678901234567890
        \\  %v = add.i256 %a, %big
        \\  %f = sitofp.f64 %v
        \\  %g = fadd.f64 %f, %f
        \\  %back = fptosi.i256 %g
        \\  %fb = sitofp.f32 %v
        \\  %backf = fptosi.i256 %fb
        \\  %sum = add.i256 %back, %backf
        \\  %sh = const.i256 65
        \\  %hi = lshr.i256 %sum, %sh
        \\  %lo = trunc.i64 %sum
        \\  %hi64 = trunc.i64 %hi
        \\  %res = xor.i64 %lo, %hi64
        \\  %uconst = const.i256 340282366920938463463374607431768211456
        \\  %uf = uitofp.f64 %uconst
        \\  %uback = fptoui.i256 %uf
        \\  %ucmp = icmp.eq.i256 %uback, %uconst
        \\  %ucmpi = zext.i64 %ucmp
        \\  %out = add.i64 %res, %ucmpi
        \\  ret %out
        \\}
    ;
    for ([_]i64{ -1000, -1, 0, 77, 12345 }) |arg| {
        try expectMatches(source, "wide_float256", arg);
    }
}

test "legalization lowers mixed float tuple returns and compiles all targets" {
    const source =
        \\func @mixed_float(%x: i64) -> (i64, f64, i64) {
        \\entry:
        \\  %f = sitofp.f64 %x
        \\  %one = const.i64 1
        \\  %y = add.i64 %x, %one
        \\  ret %x, %f, %y
        \\}
        \\func @call_mixed_float(%x: i64) -> i64 {
        \\entry:
        \\  %a, %f, %c = call @mixed_float(%x)
        \\  %fi = fptosi.i64 %f
        \\  %ab = add.i64 %a, %fi
        \\  %res = add.i64 %ab, %c
        \\  ret %res
        \\}
        \\func @ret256(%x: i64) -> i256 {
        \\entry:
        \\  %a = sext.i256 %x
        \\  %big = const.i256 123456789012345678901234567890123456789
        \\  %r = add.i256 %a, %big
        \\  ret %r
        \\}
        \\func @call256(%x: i64) -> i64 {
        \\entry:
        \\  %v = call.i256 @ret256(%x)
        \\  %lo = trunc.i64 %v
        \\  ret %lo
        \\}
    ;
    for ([_]i64{ -1000, -1, 0, 7, 123456789 }) |arg| {
        try expectMatches(source, "call_mixed_float", arg);
    }
    for ([_]object.Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const module = try text.parseModule(alloc, &ctx, source);
        const bytes = try object.emitObjectBytesForArch(alloc, module, .{ .opt_level = 2 }, arch);
        defer alloc.free(bytes);
        try std.testing.expect(bytes.len > 0);
    }
}

test "legalization handles odd wide widths with multi-limb returns checked ops and floats" {
    const source =
        \\func @odd129(%x: i64) -> i129 {
        \\entry:
        \\  %a = sext.i129 %x
        \\  %big = const.i129 123456789012345678901234567890
        \\  %r = add.i129 %a, %big
        \\  ret %r
        \\}
        \\func @call_odd129(%x: i64) -> i64 {
        \\entry:
        \\  %v = call.i129 @odd129(%x)
        \\  %lo = trunc.i64 %v
        \\  %sh = const.i129 64
        \\  %hi = lshr.i129 %v, %sh
        \\  %hi64 = trunc.i64 %hi
        \\  %res = xor.i64 %lo, %hi64
        \\  ret %res
        \\}
        \\func @odd_float(%x: i64) -> i64 {
        \\entry:
        \\  %a = sext.i129 %x
        \\  %big = const.i129 123456789012345678901234567890
        \\  %v = add.i129 %a, %big
        \\  %f = sitofp.f64 %v
        \\  %back = fptosi.i129 %f
        \\  %r = trunc.i64 %back
        \\  ret %r
        \\}
        \\func @odd_ovf(%x: i64) -> i64 {
        \\entry:
        \\  %a = sext.i129 %x
        \\  %big = const.i129 123456789012345678901234567890
        \\  %t = mul.ovf.s.i129 %a, %big
        \\  %r = extract.0 %t
        \\  %f = extract.1 %t
        \\  %lo = trunc.i64 %r
        \\  %fz = zext.i64 %f
        \\  %res = add.i64 %lo, %fz
        \\  ret %res
        \\}
    ;
    for ([_]i64{ -1000, -1, 0, 7, 12345 }) |arg| {
        try expectMatches(source, "call_odd129", arg);
        try expectMatches(source, "odd_float", arg);
        try expectMatches(source, "odd_ovf", arg);
    }
}

test "legalization handles checked arithmetic at legal 64-bit width" {
    const source =
        \\func @checked64(%x: i64) -> i64 {
        \\entry:
        \\  %c = const.i64 3
        \\  %tm = mul.ovf.s.i64 %x, %c
        \\  %rm = extract.0 %tm
        \\  %fm = extract.1 %tm
        \\  %ta = add.ovf.u.i64 %x, %c
        \\  %ra = extract.0 %ta
        \\  %fa = extract.1 %ta
        \\  %ts = sub.ovf.s.i64 %x, %c
        \\  %rs = extract.0 %ts
        \\  %fs = extract.1 %ts
        \\  %c1 = xor.i64 %rm, %ra
        \\  %c2 = xor.i64 %rs, %c1
        \\  %fmi = zext.i64 %fm
        \\  %fai = zext.i64 %fa
        \\  %fsi = zext.i64 %fs
        \\  %s1 = add.i64 %fmi, %fai
        \\  %s2 = add.i64 %s1, %fsi
        \\  %res = add.i64 %c2, %s2
        \\  ret %res
        \\}
    ;
    for ([_]i64{
        std.math.minInt(i64),
        -1000,
        -1,
        0,
        1,
        7,
        123456789012345,
        std.math.maxInt(i64),
    }) |arg| {
        try expectMatches(source, "checked64", arg);
    }
}
