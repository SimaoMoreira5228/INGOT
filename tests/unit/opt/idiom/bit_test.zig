const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");
const optimize = @import("../../../../src/opt/mod.zig");

const alloc = std.testing.allocator;

fn parseValid(ctx: *ir.Context, source: []const u8) !*ir.Module {
    const module = try text.parseModule(alloc, ctx, source);
    try verifier.verifyModule(alloc, module);
    return module;
}

fn optimizeChecked(module: *ir.Module, level: u8) !void {
    try verifier.verifyModule(alloc, module);
    try optimize.optimizeModule(alloc, module, level);
    try verifier.verifyModule(alloc, module);
}

fn evalInt(ctx: *ir.Context, module: *ir.Module, name: []const u8, args: []const i64) !interp.Result {
    const func = module.findFunction(name) orelse return error.MissingFunction;
    const i64_ty = try ctx.typeInt(64);
    var inputs: [8]interp.Result = undefined;
    if (args.len > inputs.len) return error.TooManyArguments;
    for (args, 0..) |arg, index| {
        inputs[index] = .{ .ty = i64_ty, .bits = @as(u128, @as(u64, @bitCast(arg))) };
    }
    return interp.evalFunction(alloc, func, inputs[0..args.len]);
}

fn evalInt32(ctx: *ir.Context, module: *ir.Module, name: []const u8, args: []const i32) !interp.Result {
    const func = module.findFunction(name) orelse return error.MissingFunction;
    const i32_ty = try ctx.typeInt(32);
    var inputs: [8]interp.Result = undefined;
    if (args.len > inputs.len) return error.TooManyArguments;
    for (args, 0..) |arg, index| {
        inputs[index] = .{ .ty = i32_ty, .bits = @as(u128, @as(u32, @bitCast(arg))) };
    }
    return interp.evalFunction(alloc, func, inputs[0..args.len]);
}

fn expectSameResult(before: interp.Result, after: interp.Result) !void {
    try std.testing.expectEqual(before.poison, after.poison);
    try std.testing.expectEqual(before.bits, after.bits);
}

const popcount_source =
    \\func @popcount(%x: i64) -> i64 {
    \\entry:
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%x, %zero)
    \\loop(%v: i64, %acc: i64):
    \\  %cond = icmp.ne.i64 %v, %zero
    \\  brif %cond, body, exit(%acc)
    \\body:
    \\  %bit = and.i64 %v, %one
    \\  %next_acc = add.i64 %acc, %bit
    \\  %next_v = lshr.i64 %v, %one
    \\  br latch
    \\latch:
    \\  br loop(%next_v, %next_acc)
    \\exit(%res: i64):
    \\  ret %res
    \\}
;

test "recognizes popcount loop and preserves results" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseValid(&orig_ctx, popcount_source);
    const opt = try parseValid(&opt_ctx, popcount_source);
    try optimizeChecked(opt, 2);

    const printed = try text.printModule(alloc, opt);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "popcount.i64") != null);

    const cases = [_]i64{ 0, 1, 7, -1, 0x0123456789abcdef, std.math.minInt(i64) };
    for (cases) |value| {
        const before = try evalInt(&orig_ctx, orig, "popcount", &.{value});
        defer before.deinit(alloc);
        const after = try evalInt(&opt_ctx, opt, "popcount", &.{value});
        defer after.deinit(alloc);
        try expectSameResult(before, after);
    }

    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(opt, .{ .opt_level = 2 });
    const raw = jit.lookup("popcount") orelse return error.MissingFunction;
    const compiled: *const fn (i64) callconv(.c) i64 = @ptrCast(@alignCast(raw));
    for (cases) |value| {
        try std.testing.expectEqual(@as(i64, @popCount(@as(u64, @bitCast(value)))), compiled(value));
    }
}

const bswap32_source =
    \\func @bswap32(%x: i32) -> i32 {
    \\entry:
    \\  %m0 = const.i32 255
    \\  %m1 = const.i32 65280
    \\  %m3 = const.i32 -16777216
    \\  %a = and.i32 %x, %m0
    \\  %a2 = shl.i32 %a, 24
    \\  %b = and.i32 %x, %m1
    \\  %b2 = shl.i32 %b, 8
    \\  %c = lshr.i32 %x, 8
    \\  %c2 = and.i32 %c, %m1
    \\  %d = lshr.i32 %x, 24
    \\  %o1 = or.i32 %a2, %b2
    \\  %o2 = or.i32 %o1, %c2
    \\  %o3 = or.i32 %o2, %d
    \\  ret %o3
    \\}
;

test "recognizes byte swap expression and preserves results" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseValid(&orig_ctx, bswap32_source);
    const opt = try parseValid(&opt_ctx, bswap32_source);
    try optimizeChecked(opt, 2);

    const printed = try text.printModule(alloc, opt);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "byteswap.i32") != null);

    const cases = [_]i32{ 0, 1, -1, 0x12345678, std.math.minInt(i32) };
    for (cases) |value| {
        const before = try evalInt32(&orig_ctx, orig, "bswap32", &.{value});
        defer before.deinit(alloc);
        const after = try evalInt32(&opt_ctx, opt, "bswap32", &.{value});
        defer after.deinit(alloc);
        try expectSameResult(before, after);
    }

    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(opt, .{ .opt_level = 2 });
    const raw = jit.lookup("bswap32") orelse return error.MissingFunction;
    const compiled: *const fn (i32) callconv(.c) i32 = @ptrCast(@alignCast(raw));
    for (cases) |value| {
        const bytes = @as(u32, @bitCast(value));
        const expected = @byteSwap(bytes);
        try std.testing.expectEqual(expected, @as(u32, @bitCast(compiled(value))));
    }
}

const crc_source =
    \\func @crc_byte(%state: i32, %byte: i32) -> i32 {
    \\entry:
    \\  %zero = const.i32 0
    \\  %one = const.i32 1
    \\  %eight = const.i32 8
    \\  %poly = const.i32 -306674912
    \\  %start = xor.i32 %state, %byte
    \\  br loop(%zero, %start)
    \\loop(%k: i32, %s: i32):
    \\  %cond = icmp.ult.i32 %k, %eight
    \\  brif %cond, body, exit(%s)
    \\body:
    \\  %masked = and.i32 %s, %one
    \\  %is_set = icmp.ne.i32 %masked, %zero
    \\  %shifted = lshr.i32 %s, %one
    \\  %xored = xor.i32 %shifted, %poly
    \\  %next = select %is_set, %xored, %shifted
    \\  br latch
    \\latch:
    \\  %nextk = add.i32 %k, %one
    \\  br loop(%nextk, %next)
    \\exit(%r: i32):
    \\  ret %r
    \\}
;

const crc_boolean_source =
    \\func @crc_byte(%state: i32, %byte: i32) -> i32 {
    \\entry:
    \\  %zero = const.i32 0
    \\  %one = const.i32 1
    \\  %eight = const.i32 8
    \\  %poly = const.i32 -306674912
    \\  %start = xor.i32 %state, %byte
    \\  br loop(%zero, %start)
    \\loop(%k: i32, %s: i32):
    \\  %less = icmp.ult.i32 %k, %eight
    \\  %wide = zext.i32 %less
    \\  %cond = icmp.ne.i32 %wide, %zero
    \\  brif %cond, body, exit(%s)
    \\body:
    \\  %masked = and.i32 %s, %one
    \\  %is_set = icmp.ne.i32 %masked, %zero
    \\  %shifted = lshr.i32 %s, %one
    \\  %xored = xor.i32 %shifted, %poly
    \\  %next = select %is_set, %xored, %shifted
    \\  br latch
    \\latch:
    \\  %nextk = add.i32 %k, %one
    \\  br loop(%nextk, %next)
    \\exit(%r: i32):
    \\  ret %r
    \\}
;

test "recognizes a CRC loop with a widened condition and keeps its table local" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseValid(&ctx, crc_boolean_source);
    try optimizeChecked(module, 2);

    const table = module.global_map.get("__ingot_crc_32_edb88320_r") orelse return error.MissingTable;
    try std.testing.expectEqual(ir.Linkage.local, table.linkage);
}

fn referenceCrcByte(state: u32, byte: u32) u32 {
    var crc = state ^ byte;
    var round: usize = 0;
    while (round < 8) : (round += 1) {
        crc = (crc >> 1) ^ (if ((crc & 1) != 0) @as(u32, 0xedb88320) else 0);
    }
    return crc;
}

test "recognizes CRC byte loop and preserves results" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseValid(&orig_ctx, crc_source);
    const opt = try parseValid(&opt_ctx, crc_source);
    try optimizeChecked(opt, 2);

    const printed = try text.printModule(alloc, opt);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "__ingot_crc_32_edb88320_r") != null);

    const cases = [_][2]i32{
        .{ 0, 0 },
        .{ -1, 0 },
        .{ 0, 1 },
        .{ 0x12345678, 0x9a },
        .{ -559038737, 255 },
    };
    for (cases) |args| {
        const before = try evalInt32(&orig_ctx, orig, "crc_byte", &args);
        defer before.deinit(alloc);
        const after = try evalInt32(&opt_ctx, opt, "crc_byte", &args);
        defer after.deinit(alloc);
        try expectSameResult(before, after);
        try std.testing.expectEqual(referenceCrcByte(@bitCast(args[0]), @bitCast(args[1])), @as(u32, @truncate(after.bits)));
    }

    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(opt, .{ .opt_level = 2 });
    const raw = jit.lookup("crc_byte") orelse return error.MissingFunction;
    const compiled: *const fn (i32, i32) callconv(.c) i32 = @ptrCast(@alignCast(raw));
    for (cases) |args| {
        const expected = referenceCrcByte(@bitCast(args[0]), @bitCast(args[1]));
        try std.testing.expectEqual(expected, @as(u32, @bitCast(compiled(args[0], args[1]))));
    }
}

test "bit idioms stay unrewritten at O1" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseValid(&ctx, popcount_source);
    try optimizeChecked(module, 1);
    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "popcount.") == null);
}

const crc_left_source =
    \\func @crc_left(%state: i32, %byte: i32) -> i32 {
    \\entry:
    \\  %zero = const.i32 0
    \\  %one = const.i32 1
    \\  %eight = const.i32 8
    \\  %poly = const.i32 79764919
    \\  %start = xor.i32 %state, %byte
    \\  br loop(%zero, %start)
    \\loop(%k: i32, %s: i32):
    \\  %cond = icmp.ult.i32 %k, %eight
    \\  brif %cond, body, exit(%s)
    \\body:
    \\  %masked = and.i32 %s, -2147483648
    \\  %is_set = icmp.ne.i32 %masked, %zero
    \\  %shifted = shl.i32 %s, %one
    \\  %xored = xor.i32 %shifted, %poly
    \\  %next = select %is_set, %xored, %shifted
    \\  br latch
    \\latch:
    \\  %nextk = add.i32 %k, %one
    \\  br loop(%nextk, %next)
    \\exit(%r: i32):
    \\  ret %r
    \\}
;

fn referenceCrcLeft(state: u32, byte: u32) u32 {
    var crc = state ^ byte;
    var round: usize = 0;
    while (round < 8) : (round += 1) {
        crc = (crc << 1) ^ (if ((crc & 0x80000000) != 0) @as(u32, 0x04c11db7) else 0);
    }
    return crc;
}

test "recognizes reflected and non-reflected CRC loops" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseValid(&orig_ctx, crc_left_source);
    const opt = try parseValid(&opt_ctx, crc_left_source);
    try optimizeChecked(opt, 2);

    const printed = try text.printModule(alloc, opt);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "__ingot_crc_32_4c11db7_l") != null);

    const cases = [_][2]i32{
        .{ 0, 0 },
        .{ -1, 0 },
        .{ 0, 1 },
        .{ 0x12345678, 0x9a },
    };
    for (cases) |args| {
        const before = try evalInt32(&orig_ctx, orig, "crc_left", &args);
        defer before.deinit(alloc);
        const after = try evalInt32(&opt_ctx, opt, "crc_left", &args);
        defer after.deinit(alloc);
        try expectSameResult(before, after);
        try std.testing.expectEqual(referenceCrcLeft(@bitCast(args[0]), @bitCast(args[1])), @as(u32, @truncate(after.bits)));
    }
}

const crc_branch_source =
    \\func @crc_branch(%state: i32, %byte: i32) -> i32 {
    \\entry:
    \\  %zero = const.i32 0
    \\  %one = const.i32 1
    \\  %eight = const.i32 8
    \\  %poly = const.i32 -306674912
    \\  %start = xor.i32 %state, %byte
    \\  br loop(%zero, %start)
    \\loop(%k: i32, %s: i32):
    \\  %cond = icmp.ult.i32 %k, %eight
    \\  brif %cond, body, exit(%s)
    \\body:
    \\  %masked = and.i32 %s, %one
    \\  %is_set = icmp.ne.i32 %masked, %zero
    \\  brif %is_set, if_true, if_false
    \\if_true:
    \\  %shifted_t = lshr.i32 %s, %one
    \\  %xored = xor.i32 %shifted_t, %poly
    \\  br if_join(%xored)
    \\if_false:
    \\  %shifted_f = lshr.i32 %s, %one
    \\  br if_join(%shifted_f)
    \\if_join(%next: i32):
    \\  br latch
    \\latch:
    \\  %nextk = add.i32 %k, %one
    \\  br loop(%nextk, %next)
    \\exit(%r: i32):
    \\  ret %r
    \\}
;

test "recognizes CRC loop with conditional diamond arms" {
    var orig_ctx = try ir.Context.init(alloc);
    defer orig_ctx.deinit();
    var opt_ctx = try ir.Context.init(alloc);
    defer opt_ctx.deinit();
    const orig = try parseValid(&orig_ctx, crc_branch_source);
    const opt = try parseValid(&opt_ctx, crc_branch_source);
    try optimizeChecked(opt, 2);

    const printed = try text.printModule(alloc, opt);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "__ingot_crc_32_edb88320_r") != null);

    const cases = [_][2]i32{ .{ -1, 0x61 }, .{ 0x12345678, 0x9a } };
    for (cases) |args| {
        const before = try evalInt32(&orig_ctx, orig, "crc_branch", &args);
        defer before.deinit(alloc);
        const after = try evalInt32(&opt_ctx, opt, "crc_branch", &args);
        defer after.deinit(alloc);
        try expectSameResult(before, after);
    }
}

const idiom_fixture = @embedFile("../../../fixtures/idioms/idiom.ig");

test "x86 jit executes narrow and wide bit idioms" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseValid(&ctx, idiom_fixture);
    try optimizeChecked(module, 2);

    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = 2 });
    const lookup = struct {
        fn get(j: *jit_mod.Jit, comptime T: type, name: []const u8) !T {
            const raw = j.lookup(name) orelse return error.MissingFunction;
            return @ptrCast(@alignCast(raw));
        }
    };

    const popcount8 = try lookup.get(&jit, *const fn (u8) callconv(.c) u8, "popcount8");
    const popcount16 = try lookup.get(&jit, *const fn (u16) callconv(.c) u16, "popcount16");
    const popcount32 = try lookup.get(&jit, *const fn (u32) callconv(.c) u32, "popcount32");
    const popcount64 = try lookup.get(&jit, *const fn (u64) callconv(.c) u64, "popcount64");
    const bswap16 = try lookup.get(&jit, *const fn (u16) callconv(.c) u16, "bswap16");
    const bswap32 = try lookup.get(&jit, *const fn (u32) callconv(.c) u32, "bswap32");
    const bswap64 = try lookup.get(&jit, *const fn (u64) callconv(.c) u64, "bswap64");
    const crc_byte = try lookup.get(&jit, *const fn (u32, u32) callconv(.c) u32, "crc_byte");

    try std.testing.expectEqual(@as(u8, 4), popcount8(0xa5));
    try std.testing.expectEqual(@as(u16, 8), popcount16(0xf0f0));
    try std.testing.expectEqual(@as(u32, 13), popcount32(0x12345678));
    try std.testing.expectEqual(@as(u64, 32), popcount64(0xf0f0f0f0f0f0f0f0));
    try std.testing.expectEqual(@as(u16, 0x3412), bswap16(0x1234));
    try std.testing.expectEqual(@as(u32, 0x78563412), bswap32(0x12345678));
    try std.testing.expectEqual(@as(u64, 0xefcdab8967452301), bswap64(0x0123456789abcdef));
    try std.testing.expectEqual(@as(u32, 0x174841bc), crc_byte(0xffffffff, 0x61));
}
