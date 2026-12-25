const std = @import("std");
const builtin = @import("builtin");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const binary = @import("../../../src/ir/binary/mod.zig");
const jit_mod = @import("../../../src/jit/mod.zig");

const Jit = jit_mod.Jit;
const gpa = std.testing.allocator;

const source =
    \\struct @mixed size 16 align 8 { i64 0, f64 8 }
    \\struct @bytes size 3 align 1 { i8 0, i8 1, i8 2 }
    \\struct @large size 24 align 8 { i64 0, i64 8, i64 16 }
    \\func @keep_mixed(%s: ptr byval @mixed) -> ptr byval @mixed {
    \\entry:
    \\  ret %s
    \\}
    \\func @keep_bytes(%s: ptr byval @bytes) -> ptr byval @bytes {
    \\entry:
    \\  ret %s
    \\}
    \\func @keep_large(%x: i64, %s: ptr byval @large) -> ptr byval @large {
    \\entry:
    \\  ret %s
    \\}
    \\func @through(%s: ptr byval @large) -> ptr byval @large {
    \\entry:
    \\  %zero = const.i64 0
    \\  %r = call.ptr byval @large @keep_large(%zero, %s byval @large)
    \\  ret %r
    \\}
;

const Mixed = extern struct { a: i64, b: f64 };
const Bytes = extern struct { a: i8, b: i8, c: i8 };
const Large = extern struct { a: i64, b: i64, c: i64 };

test "jit passes and returns structs the way the C ABI does" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .windows) return error.SkipZigTest;

    for ([_]u2{ 0, 2 }) |level| {
        var ctx = try ir.Context.init(gpa);
        defer ctx.deinit();
        const module = try text.parseModule(gpa, &ctx, source);
        var jit = Jit.init(gpa);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = level });

        const mixed: *const fn (Mixed) callconv(.c) Mixed = @ptrCast(@alignCast(jit.lookup("keep_mixed").?));
        const bytes: *const fn (Bytes) callconv(.c) Bytes = @ptrCast(@alignCast(jit.lookup("keep_bytes").?));
        const large: *const fn (Large) callconv(.c) Large = @ptrCast(@alignCast(jit.lookup("through").?));

        try std.testing.expectEqual(Mixed{ .a = 7, .b = 2.5 }, mixed(.{ .a = 7, .b = 2.5 }));
        try std.testing.expectEqual(Bytes{ .a = 1, .b = -2, .c = 3 }, bytes(.{ .a = 1, .b = -2, .c = 3 }));
        try std.testing.expectEqual(Large{ .a = 4, .b = 5, .c = 6 }, large(.{ .a = 4, .b = 5, .c = 6 }));
    }
}

test "struct arguments survive the text and binary forms" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try text.parseModule(gpa, &ctx, source);

    const printed = try text.printModule(gpa, module);
    defer gpa.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "struct @bytes size 3 align 1 { i8 0, i8 1, i8 2 }") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "byval @large @keep_large(") != null);

    var second = try ir.Context.init(gpa);
    defer second.deinit();
    _ = try text.parseModule(gpa, &second, printed);

    const bytes = try binary.encodeModule(gpa, module);
    defer gpa.free(bytes);
    var third = try ir.Context.init(gpa);
    defer third.deinit();
    const decoded = try binary.decodeModule(gpa, &third, bytes);
    const reprinted = try text.printModule(gpa, decoded);
    defer gpa.free(reprinted);
    try std.testing.expectEqualStrings(printed, reprinted);
}

test "a call that disagrees with its callee about a struct is rejected" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const result = text.parseModule(gpa, &ctx,
        \\struct @large size 24 align 8 { i64 0, i64 8, i64 16 }
        \\func @take(%s: ptr byval @large) -> void {
        \\entry:
        \\  ret
        \\}
        \\func @give(%p: ptr) -> void {
        \\entry:
        \\  call.void @take(%p)
        \\  ret
        \\}
    );
    try std.testing.expectError(error.InvalidCall, result);
}

test "a variadic function reads what a C caller passed" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .windows) return error.SkipZigTest;

    for ([_]u2{ 0, 2 }) |level| {
        var ctx = try ir.Context.init(gpa);
        defer ctx.deinit();
        const module = try text.parseModule(gpa, &ctx,
            \\func @add_two(%n: i64, ...) -> f64 {
            \\entry:
            \\  %ap = alloca.i64 32, align 16
            \\  va_start %ap
            \\  %x = va_arg.i64 %ap
            \\  %d = va_arg.f64 %ap
            \\  %a = sitofp.f64 %n
            \\  %b = sitofp.f64 %x
            \\  %c = fadd.f64 %a, %b
            \\  %r = fadd.f64 %c, %d
            \\  ret %r
            \\}
        );
        var jit = Jit.init(gpa);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = level });
        const entry: *const fn (i64, ...) callconv(.c) f64 = @ptrCast(@alignCast(jit.lookup("add_two").?));
        try std.testing.expectEqual(@as(f64, 111.5), entry(100, @as(i64, 9), @as(f64, 2.5)));
    }
}

test "thread-local globals round-trip and are refused where they cannot work" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try text.parseModule(gpa, &ctx,
        \\thread_local global @counter: i64 = 1, align 8
        \\func @read() -> i64 {
        \\entry:
        \\  %p = global.addr @counter
        \\  %v = load.i64 %p, align 8
        \\  ret %v
        \\}
    );

    const bytes = try binary.encodeModule(gpa, module);
    defer gpa.free(bytes);
    var second = try ir.Context.init(gpa);
    defer second.deinit();
    const decoded = try binary.decodeModule(gpa, &second, bytes);
    try std.testing.expect(decoded.global_map.get("counter").?.thread_local);

    var jit = Jit.init(gpa);
    defer jit.deinit();
    try std.testing.expectError(error.Unsupported, jit.addModule(module, .{}));

    var third = try ir.Context.init(gpa);
    defer third.deinit();
    const pointed = text.parseModule(gpa, &third,
        \\thread_local global @counter: i64 = 1, align 8
        \\global @table: i64 = 0, reloc(0, @counter)
    );
    try std.testing.expectError(error.InvalidGlobalType, pointed);
}

test "visibility and available linkage round-trip and are checked" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try text.parseModule(gpa, &ctx,
        \\hidden global @table: i64 = 1, align 8
        \\available func @helper() -> void {
        \\entry:
        \\  ret
        \\}
        \\protected func @entry_point() -> void {
        \\entry:
        \\  ret
        \\}
    );

    const bytes = try binary.encodeModule(gpa, module);
    defer gpa.free(bytes);
    var second = try ir.Context.init(gpa);
    defer second.deinit();
    const decoded = try binary.decodeModule(gpa, &second, bytes);
    try std.testing.expectEqual(ir.Linkage.available, decoded.findFunction("helper").?.linkage);
    try std.testing.expectEqual(ir.Visibility.protected, decoded.findFunction("entry_point").?.visibility);
    try std.testing.expectEqual(ir.Visibility.hidden, decoded.global_map.get("table").?.visibility);

    var third = try ir.Context.init(gpa);
    defer third.deinit();
    const local_hidden = text.parseModule(gpa, &third, "local hidden global @x: i64 = 0");
    try std.testing.expectError(error.InvalidLinkage, local_hidden);
}

test "a variadic function reads structs passed by a C caller" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .windows) return error.SkipZigTest;

    for ([_]u2{ 0, 2 }) |level| {
        var ctx = try ir.Context.init(gpa);
        defer ctx.deinit();
        const module = try text.parseModule(gpa, &ctx,
            \\struct @mixed size 16 align 8 { i64 0, f64 8 }
            \\struct @large size 24 align 8 { i64 0, i64 8, i64 16 }
            \\func @last_fields(%n: i64, ...) -> f64 {
            \\entry:
            \\  %ap = alloca.i64 32, align 16
            \\  va_start %ap
            \\  %a = va_arg.ptr byval @mixed %ap
            \\  %b = va_arg.ptr byval @large %ap
            \\  %eight = const.i64 8
            \\  %sixteen = const.i64 16
            \\  %fa = ptradd %a, %eight
            \\  %fb = ptradd %b, %sixteen
            \\  %x = load.f64 %fa, align 8
            \\  %y = load.i64 %fb, align 8
            \\  %yf = sitofp.f64 %y
            \\  %r = fadd.f64 %x, %yf
            \\  ret %r
            \\}
        );
        var jit = Jit.init(gpa);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = level });
        const entry: *const fn (i64, ...) callconv(.c) f64 = @ptrCast(@alignCast(jit.lookup("last_fields").?));
        const result = entry(2, Mixed{ .a = 1, .b = 2.5 }, Large{ .a = 0, .b = 0, .c = 40 });
        try std.testing.expectEqual(@as(f64, 42.5), result);
    }
}

test "narrow bitwise operations stay zero extended with negative immediates" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .windows) return error.SkipZigTest;

    for ([_]u2{ 0, 2 }) |level| {
        var ctx = try ir.Context.init(gpa);
        defer ctx.deinit();
        const module = try text.parseModule(gpa, &ctx,
            \\func @mix(%a: i8, %b: i8) -> i64 {
            \\entry:
            \\  %ones = const.i8 -1
            \\  %top = const.i8 -128
            \\  %three = const.i8 3
            \\  %x = xor.i8 %a, %ones
            \\  %y = or.i8 %x, %top
            \\  %z = and.i8 %y, %b
            \\  %s = lshr.i8 %z, %three
            \\  %w = zext.i64 %s
            \\  %v = zext.i64 %x
            \\  %eight = const.i64 8
            \\  %h = shl.i64 %v, %eight
            \\  %r = or.i64 %h, %w
            \\  ret %r
            \\}
        );
        var jit = Jit.init(gpa);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = level });
        const mix: *const fn (u8, u8) callconv(.c) u64 = @ptrCast(@alignCast(jit.lookup("mix").?));
        for (0..256) |a| {
            for (0..256) |b| {
                const x = ~@as(u8, @intCast(a));
                const expected = (@as(u64, x) << 8) | (((x | 0x80) & @as(u8, @intCast(b))) >> 3);
                try std.testing.expectEqual(expected, mix(@intCast(a), @intCast(b)));
            }
        }
    }
}

test "switch survives text and binary round trips and picks the right arm" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .windows) return error.SkipZigTest;

    const program =
        \\func @pick(%x: i8) -> i64 {
        \\entry:
        \\  %a = const.i64 10
        \\  %b = const.i64 20
        \\  %c = const.i64 30
        \\  switch %x, out(%a), -1 out(%b), 0 zero, 7 out(%c), 9 zero
        \\zero:
        \\  br out(%c)
        \\out(%r: i64):
        \\  ret %r
        \\}
    ;
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try text.parseModule(gpa, &ctx, program);
    const printed = try text.printModule(gpa, module);
    defer gpa.free(printed);
    const bytes = try binary.encodeModule(gpa, module);
    defer gpa.free(bytes);

    var second = try ir.Context.init(gpa);
    defer second.deinit();
    const reparsed = try text.parseModule(gpa, &second, printed);
    var third = try ir.Context.init(gpa);
    defer third.deinit();
    const decoded = try binary.decodeModule(gpa, &third, bytes);

    for ([_]*ir.Module{ module, reparsed, decoded }) |candidate| {
        var jit = Jit.init(gpa);
        defer jit.deinit();
        try jit.addModule(candidate, .{ .opt_level = 2 });
        const pick: *const fn (u8) callconv(.c) u64 = @ptrCast(@alignCast(jit.lookup("pick").?));
        try std.testing.expectEqual(@as(u64, 20), pick(0xff));
        try std.testing.expectEqual(@as(u64, 30), pick(0));
        try std.testing.expectEqual(@as(u64, 30), pick(7));
        try std.testing.expectEqual(@as(u64, 30), pick(9));
        try std.testing.expectEqual(@as(u64, 10), pick(8));
    }

    var fourth = try ir.Context.init(gpa);
    defer fourth.deinit();
    const repeated = text.parseModule(gpa, &fourth,
        \\func @f(%x: i32) -> void {
        \\entry:
        \\  switch %x, out, 1 out, 1 out
        \\out:
        \\  ret
        \\}
    );
    try std.testing.expectError(error.DuplicateCase, repeated);
}

test "a join block whose values are used later survives jump threading" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .windows) return error.SkipZigTest;

    for ([_]u2{ 0, 2 }) |level| {
        var ctx = try ir.Context.init(gpa);
        defer ctx.deinit();
        const module = try text.parseModule(gpa, &ctx,
            \\func @f(%x: i64, %y: i64) -> i64 {
            \\entry:
            \\  %zero = const.i64 0
            \\  %c = icmp.eq.i64 %x, %zero
            \\  brif %c, left, right
            \\left:
            \\  %one = const.i64 1
            \\  br join(%one)
            \\right:
            \\  br join(%y)
            \\join(%p: i64):
            \\  %d = icmp.sgt.i64 %p, %zero
            \\  brif %d, yes, no
            \\yes:
            \\  %a = add.i64 %p, %x
            \\  ret %a
            \\no:
            \\  %b = sub.i64 %p, %x
            \\  ret %b
            \\}
        );
        var jit = Jit.init(gpa);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = level });
        const f: *const fn (i64, i64) callconv(.c) i64 = @ptrCast(@alignCast(jit.lookup("f").?));
        try std.testing.expectEqual(@as(i64, 14), f(5, 9));
        try std.testing.expectEqual(@as(i64, 1), f(0, 9));
        try std.testing.expectEqual(@as(i64, -12), f(5, -7));
    }
}

test "an unreachable use does not disturb register allocation" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .windows) return error.SkipZigTest;

    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try text.parseModule(gpa, &ctx,
        \\func @f(%x: i64, %unused: i64) -> i64 {
        \\entry:
        \\  %k = const.i64 -594675071
        \\  %s = sub.i64 %k, %x
        \\  br next(%s)
        \\next(%p: i64):
        \\  br low
        \\dead:
        \\  %m = mul.i64 %x, %unused
        \\  br out(%m)
        \\low:
        \\  %a = and.i64 %p, %x
        \\  br out(%a)
        \\out(%r: i64):
        \\  %t = add.i64 %p, %k
        \\  ret %t
        \\}
    );
    var jit = Jit.init(gpa);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = 0 });
    const f: *const fn (i64, i64) callconv(.c) i64 = @ptrCast(@alignCast(jit.lookup("f").?));
    try std.testing.expectEqual(@as(i64, -1189351142), f(1000, 3));
}

test "a mask goes only when nothing reads the bits it clears" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try text.parseModule(gpa, &ctx,
        \\func @unread(%x: i32) -> i8 {
        \\entry:
        \\  %m = const.i32 255
        \\  %a = and.i32 %x, %m
        \\  %r = trunc.i8 %a
        \\  ret %r
        \\}
        \\func @flagged(%x: i32) -> i8 {
        \\entry:
        \\  %m = const.i32 255
        \\  %a = and.i32 %x, %m
        \\  %b = add.i32 %a, %a, nsw
        \\  %r = trunc.i8 %b
        \\  ret %r
        \\}
    );
    try @import("../../../src/opt/mod.zig").optimizeModule(gpa, module, 2);

    const printed = try text.printModule(gpa, module);
    defer gpa.free(printed);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, printed, "and.i32"));
}

test "preserving conventions compile and keep their caller's values" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .windows) return error.SkipZigTest;

    for ([_]u2{ 0, 2 }) |level| {
        var ctx = try ir.Context.init(gpa);
        defer ctx.deinit();
        const module = try text.parseModule(gpa, &ctx,
            \\func preserve_most @most(%a: i64, %b: i64) -> i64 {
            \\entry:
            \\  %r = sub.i64 %a, %b
            \\  ret %r
            \\}
            \\func preserve_none @none(%a: i64, %b: i64) -> i64 {
            \\entry:
            \\  %r = mul.i64 %a, %b
            \\  ret %r
            \\}
            \\func @f(%x: i64, %y: i64) -> i64 {
            \\entry:
            \\  %k = add.i64 %x, %y
            \\  %m = call.i64 preserve_most @most(%x, %y)
            \\  %n = call.i64 preserve_none @none(%m, %y)
            \\  %r = add.i64 %n, %k
            \\  ret %r
            \\}
        );
        var jit = Jit.init(gpa);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = level });
        const f: *const fn (i64, i64) callconv(.c) i64 = @ptrCast(@alignCast(jit.lookup("f").?));
        try std.testing.expectEqual(@as(i64, 34), f(10, 3));
    }
}

test "preserve_none tail calls run in constant stack space" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .windows) return error.SkipZigTest;

    for ([_]u2{ 0, 2 }) |level| {
        var ctx = try ir.Context.init(gpa);
        defer ctx.deinit();
        const module = try text.parseModule(gpa, &ctx,
            \\func preserve_none @count(%n: i64, %total: i64) -> i64 {
            \\entry:
            \\  %zero = const.i64 0
            \\  %done = icmp.eq.i64 %n, %zero
            \\  brif %done, out, more
            \\more:
            \\  %one = const.i64 1
            \\  %m = sub.i64 %n, %one
            \\  %t = add.i64 %total, %one
            \\  %r = call.i64 preserve_none tail @count(%m, %t)
            \\  ret %r
            \\out:
            \\  ret %total
            \\}
            \\func @f(%n: i64) -> i64 {
            \\entry:
            \\  %zero = const.i64 0
            \\  %r = call.i64 preserve_none @count(%n, %zero)
            \\  ret %r
            \\}
        );
        var jit = Jit.init(gpa);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = level });
        const f: *const fn (i64) callconv(.c) i64 = @ptrCast(@alignCast(jit.lookup("f").?));
        try std.testing.expectEqual(@as(i64, 10_000_000), f(10_000_000));
    }
}

test "win64 functions take positional and stack arguments" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .windows) return error.SkipZigTest;

    for ([_]u2{ 0, 2 }) |level| {
        var ctx = try ir.Context.init(gpa);
        defer ctx.deinit();
        const module = try text.parseModule(gpa, &ctx,
            \\func win64 @digits(%a: i64, %b: f64, %c: i64, %d: i64, %e: i64, %f: f64) -> i64 {
            \\entry:
            \\  %ten = const.i64 10
            \\  %bi = fptosi.i64 %b
            \\  %fi = fptosi.i64 %f
            \\  %s1 = mul.i64 %a, %ten
            \\  %s2 = add.i64 %s1, %bi
            \\  %s3 = mul.i64 %s2, %ten
            \\  %s4 = add.i64 %s3, %c
            \\  %s5 = mul.i64 %s4, %ten
            \\  %s6 = add.i64 %s5, %d
            \\  %s7 = mul.i64 %s6, %ten
            \\  %s8 = add.i64 %s7, %e
            \\  %s9 = mul.i64 %s8, %ten
            \\  %s10 = add.i64 %s9, %fi
            \\  ret %s10
            \\}
        );
        var jit = Jit.init(gpa);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = level });
        const Digits = *const fn (i64, f64, i64, i64, i64, f64) callconv(.{ .x86_64_win = .{} }) i64;
        const digits: Digits = @ptrCast(@alignCast(jit.lookup("digits").?));
        try std.testing.expectEqual(@as(i64, 123456), digits(1, 2.0, 3, 4, 5, 6.0));
    }
}

test "win64 rejects what has no passing rule yet" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const parsed = text.parseModule(gpa, &ctx,
        \\func win64 @wide(%a: i256) -> i64 {
        \\entry:
        \\  %r = const.i64 1
        \\  ret %r
        \\}
    );
    try std.testing.expectError(error.InvalidCallConv, parsed);
}

test "win64 passes small structs in registers and large ones by address" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .windows) return error.SkipZigTest;

    for ([_]u2{ 0, 2 }) |level| {
        var ctx = try ir.Context.init(gpa);
        defer ctx.deinit();
        const module = try text.parseModule(gpa, &ctx,
            \\struct @pair size 8 align 4 { i32 0, i32 4 }
            \\struct @triple size 24 align 8 { i64 0, i64 8, i64 16 }
            \\func win64 @small(%s: ptr byval @pair) -> ptr byval @pair {
            \\entry:
            \\  ret %s
            \\}
            \\func win64 @large(%s: ptr byval @triple) -> ptr byval @triple {
            \\entry:
            \\  ret %s
            \\}
        );
        var jit = Jit.init(gpa);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = level });

        const Pair = extern struct { a: i32, b: i32 };
        const Triple = extern struct { a: i64, b: i64, c: i64 };
        const PairFn = *const fn (Pair) callconv(.{ .x86_64_win = .{} }) Pair;
        const TripleFn = *const fn (Triple) callconv(.{ .x86_64_win = .{} }) Triple;
        const small: PairFn = @ptrCast(@alignCast(jit.lookup("small").?));
        const large: TripleFn = @ptrCast(@alignCast(jit.lookup("large").?));
        try std.testing.expectEqual(Pair{ .a = 1, .b = -2 }, small(.{ .a = 1, .b = -2 }));
        try std.testing.expectEqual(Triple{ .a = 3, .b = 4, .c = 5 }, large(.{ .a = 3, .b = 4, .c = 5 }));
    }
}

test "win64 variadic functions read register and stack arguments alike" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .windows) return error.SkipZigTest;

    for ([_]u2{ 0, 2 }) |level| {
        var ctx = try ir.Context.init(gpa);
        defer ctx.deinit();
        const module = try text.parseModule(gpa, &ctx,
            \\func win64 @six(%first: i64, ...) -> i64 {
            \\entry:
            \\  %list = alloca.i64, align 8
            \\  va_start %list
            \\  %a = va_arg.f64 %list
            \\  %b = va_arg.i64 %list
            \\  %c = va_arg.i64 %list
            \\  %d = va_arg.i64 %list
            \\  %e = va_arg.f64 %list
            \\  %ai = fptosi.i64 %a
            \\  %ei = fptosi.i64 %e
            \\  %ten = const.i64 10
            \\  %s1 = mul.i64 %first, %ten
            \\  %s2 = add.i64 %s1, %ai
            \\  %s3 = mul.i64 %s2, %ten
            \\  %s4 = add.i64 %s3, %b
            \\  %s5 = mul.i64 %s4, %ten
            \\  %s6 = add.i64 %s5, %c
            \\  %s7 = mul.i64 %s6, %ten
            \\  %s8 = add.i64 %s7, %d
            \\  %s9 = mul.i64 %s8, %ten
            \\  %s10 = add.i64 %s9, %ei
            \\  ret %s10
            \\}
        );
        var jit = Jit.init(gpa);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = level });
        const Six = *const fn (i64, ...) callconv(.{ .x86_64_win = .{} }) i64;
        const six: Six = @ptrCast(@alignCast(jit.lookup("six").?));
        const two: f64 = 2.0;
        const three: i64 = 3;
        const four: i64 = 4;
        const five: i64 = 5;
        const last: f64 = 6.0;
        try std.testing.expectEqual(@as(i64, 123456), six(1, two, three, four, five, last));
    }
}

test "win64 passes i128 by address and returns it in a vector register" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .windows) return error.SkipZigTest;

    for ([_]u2{ 0, 2 }) |level| {
        var ctx = try ir.Context.init(gpa);
        defer ctx.deinit();
        const module = try text.parseModule(gpa, &ctx,
            \\func win64 @sum(%x: i128, %y: i128) -> i128 {
            \\entry:
            \\  %r = add.i128 %x, %y
            \\  ret %r
            \\}
            \\func @f(%a: i64) -> i64 {
            \\entry:
            \\  %w = zext.i128 %a
            \\  %by = const.i128 64
            \\  %high = shl.i128 %w, %by
            \\  %x = or.i128 %high, %w
            \\  %r = call.i128 win64 @sum(%x, %x)
            \\  %top = lshr.i128 %r, %by
            \\  %hi = trunc.i64 %top
            \\  %lo = trunc.i64 %r
            \\  %s = add.i64 %hi, %lo
            \\  ret %s
            \\}
        );
        var jit = Jit.init(gpa);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = level });
        const f: *const fn (i64) callconv(.c) i64 = @ptrCast(@alignCast(jit.lookup("f").?));
        try std.testing.expectEqual(@as(i64, 28), f(7));
    }
}

test "win64 returns several results like the struct holding them" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .windows) return error.SkipZigTest;

    for ([_]u2{ 0, 2 }) |level| {
        var ctx = try ir.Context.init(gpa);
        defer ctx.deinit();
        const module = try text.parseModule(gpa, &ctx,
            \\func win64 @pair(%a: i32, %b: i32) -> (i32, i32) {
            \\entry:
            \\  ret %a, %b
            \\}
            \\func win64 @mixed(%a: i8, %b: i64) -> (i8, i64) {
            \\entry:
            \\  %r = call.(i8, i64) win64 @wide(%a, %b)
            \\  %x = extract.0 %r
            \\  %y = extract.1 %r
            \\  ret %x, %y
            \\}
            \\func win64 @wide(%a: i8, %b: i64) -> (i8, i64) {
            \\entry:
            \\  ret %a, %b
            \\}
        );
        var jit = Jit.init(gpa);
        defer jit.deinit();
        try jit.addModule(module, .{ .opt_level = level });

        const TwoInts = extern struct { a: i32, b: i32 };
        const ByteWord = extern struct { a: i8, b: i64 };
        const TwoIntsFn = *const fn (i32, i32) callconv(.{ .x86_64_win = .{} }) TwoInts;
        const ByteWordFn = *const fn (i8, i64) callconv(.{ .x86_64_win = .{} }) ByteWord;
        const pair: TwoIntsFn = @ptrCast(@alignCast(jit.lookup("pair").?));
        const mixed: ByteWordFn = @ptrCast(@alignCast(jit.lookup("mixed").?));
        try std.testing.expectEqual(TwoInts{ .a = 1, .b = -2 }, pair(1, -2));
        try std.testing.expectEqual(ByteWord{ .a = -3, .b = 4 }, mixed(-3, 4));
    }
}
