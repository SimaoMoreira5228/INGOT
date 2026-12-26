const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const optimize = @import("../../../src/opt/mod.zig");
const remarks = @import("../../../src/diagnostics/mod.zig");
const interp = @import("../../../src/interp/mod.zig");
const vec_unit = @import("vec_unit");
const x86 = @import("x86_64_gen");

const alloc = std.testing.allocator;

fn x86Unit() *const vec_unit.VecUnit {
    return x86.findVecUnit("sse") orelse unreachable;
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("missing '{s}' in remarks:\n{s}\n", .{ needle, haystack });
    return error.TestUnexpectedResult;
}

fn explainSource(
    source: []const u8,
    level: u8,
    unit: ?*const vec_unit.VecUnit,
    why_not: ?[]const u8,
    selector: ?[]const u8,
) ![]u8 {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    try verifier.verifyModule(alloc, module);

    var recorder = remarks.Recorder.init(alloc);
    defer recorder.deinit();
    try optimize.optimizeModuleWithOptions(alloc, module, level, .{
        .unit = unit,
        .remarks = &recorder,
    });
    try verifier.verifyModule(alloc, module);
    return try remarks.formatExplain(alloc, recorder.remarks.items, why_not, selector);
}

const loop_vec_source =
    \\global @in: v4xi32 = { 1, 2, 3, 4 }
    \\global @out: v4xi32 = { 0, 0, 0, 0 }
    \\
    \\func @kernel(%n: i64, %k: i32) -> void {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%zero)
    \\loop(%i: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, exit
    \\body:
    \\  %off = shl.i64 %i, 2
    \\  %pin = ptradd %in, %off
    \\  %v = load.i32 %pin, align 4
    \\  %res = add.i32 %v, %k
    \\  %pout = ptradd %out, %off
    \\  store.i32 %pout, %res, align 4
    \\  br latch
    \\latch:
    \\  %next = add.i64 %i, %one
    \\  br loop(%next)
    \\exit:
    \\  ret
    \\}
;

const loop_call_source =
    \\global @in: v4xi32 = { 1, 2, 3, 4 }
    \\global @out: v4xi32 = { 0, 0, 0, 0 }
    \\
    \\func @helper(%x: i32) -> i32 {
    \\entry:
    \\  %a = secret add.i32 %x, 1
    \\  ret %a
    \\}
    \\func @kernel(%n: i64) -> void {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%zero)
    \\loop(%i: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, exit
    \\body:
    \\  %off = shl.i64 %i, 2
    \\  %pin = ptradd %in, %off
    \\  %v = load.i32 %pin, align 4
    \\  %res = call.i32 @helper(%v)
    \\  %pout = ptradd %out, %off
    \\  store.i32 %pout, %res, align 4
    \\  br latch
    \\latch:
    \\  %next = add.i64 %i, %one
    \\  br loop(%next)
    \\exit:
    \\  ret
    \\}
;

const loop_multi_exit_source =
    \\func @multi(%n: i64) -> void {
    \\entry:
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%zero)
    \\loop(%i: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, exit
    \\body:
    \\  %more = icmp.slt.i64 %i, %n
    \\  brif %more, latch, exit
    \\latch:
    \\  %next = add.i64 %i, %one
    \\  br loop(%next)
    \\exit:
    \\  ret
    \\}
;

const loop_i128_source =
    \\func @kernel(%n: i64, %in: ptr, %out: ptr) -> void {
    \\entry:
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%zero)
    \\loop(%i: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, exit
    \\body:
    \\  %off = shl.i64 %i, 4
    \\  %pin = ptradd %in, %off
    \\  %v = load.i128 %pin, align 16
    \\  %pout = ptradd %out, %off
    \\  store.i128 %pout, %v, align 16
    \\  br latch
    \\latch:
    \\  %next = add.i64 %i, %one
    \\  br loop(%next)
    \\exit:
    \\  ret
    \\}
;

test "loop vectorizer emits applied and missed remarks" {
    const applied = try explainSource(loop_vec_source, 3, x86Unit(), "vectorized", "@kernel:loop.1");
    defer alloc.free(applied);
    try expectContains(applied, "# loop.1 in @kernel was vectorized:");
    try expectContains(applied, "vectorized with v4xi32 (4 lanes), scalar epilogue");

    const no_unit = try explainSource(loop_vec_source, 3, null, "vectorized", "@kernel:loop.1");
    defer alloc.free(no_unit);
    try expectContains(no_unit, "# loop.1 in @kernel was not vectorized:");
    try expectContains(no_unit, "legality: no target vector unit is available");
    try expectContains(no_unit, "hint: select a target with SIMD support");

    const call = try explainSource(loop_call_source, 3, x86Unit(), "vectorized", "@kernel:loop.1");
    defer alloc.free(call);
    try expectContains(call, "# loop.1 in @kernel was not vectorized:");
    try expectContains(call, "legality: loop body contains a call");
    try expectContains(call, "hint: inline or outline the call before vectorizing");

    const multi = try explainSource(loop_multi_exit_source, 3, x86Unit(), "vectorized", "@multi:loop.1");
    defer alloc.free(multi);
    try expectContains(multi, "# loop.1 in @multi was not vectorized:");
    try expectContains(multi, "legality: loop has multiple exits");
    try expectContains(multi, "hint: rewrite the loop as a single-exit counted loop");

    const unsupported = try explainSource(loop_i128_source, 3, x86Unit(), "vectorized", "@kernel:loop.1");
    defer alloc.free(unsupported);
    try expectContains(unsupported, "# loop.1 in @kernel was not vectorized:");
    try expectContains(unsupported, "legality: unsupported element type i128 for target vector unit sse");
    try expectContains(unsupported, "hint: use an element width supported by the target SIMD unit");
}

const slp_source =
    \\global @in: v8xi32 = { 1, 2, 3, 4, 5, 6, 7, 8 }
    \\global @out: v8xi32 = { 0, 0, 0, 0, 0, 0, 0, 0 }
    \\
    \\func @vec_ok() -> void {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %i0 = ptradd %in, 0
    \\  %i1 = ptradd %in, 4
    \\  %i2 = ptradd %in, 8
    \\  %i3 = ptradd %in, 12
    \\  %v0 = load.i32 %i0, align 4
    \\  %v1 = load.i32 %i1, align 4
    \\  %v2 = load.i32 %i2, align 4
    \\  %v3 = load.i32 %i3, align 4
    \\  %a0 = add.i32 %v0, 3
    \\  %a1 = add.i32 %v1, 3
    \\  %a2 = add.i32 %v2, 3
    \\  %a3 = add.i32 %v3, 3
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 4
    \\  %o2 = ptradd %out, 8
    \\  %o3 = ptradd %out, 12
    \\  store.i32 %o0, %a0, align 4
    \\  store.i32 %o1, %a1, align 4
    \\  store.i32 %o2, %a2, align 4
    \\  store.i32 %o3, %a3, align 4
    \\  ret
    \\}
    \\
    \\func @non_contiguous() -> void {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %i0 = ptradd %in, 0
    \\  %i1 = ptradd %in, 4
    \\  %i2 = ptradd %in, 8
    \\  %i3 = ptradd %in, 12
    \\  %v0 = load.i32 %i0, align 4
    \\  %v1 = load.i32 %i1, align 4
    \\  %v2 = load.i32 %i2, align 4
    \\  %v3 = load.i32 %i3, align 4
    \\  %a0 = add.i32 %v0, 3
    \\  %a1 = add.i32 %v1, 3
    \\  %a2 = add.i32 %v2, 3
    \\  %a3 = add.i32 %v3, 3
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 8
    \\  %o2 = ptradd %out, 16
    \\  %o3 = ptradd %out, 24
    \\  store.i32 %o0, %a0, align 4
    \\  store.i32 %o1, %a1, align 4
    \\  store.i32 %o2, %a2, align 4
    \\  store.i32 %o3, %a3, align 4
    \\  ret
    \\}
    \\
    \\func @different_ops() -> void {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %i0 = ptradd %in, 0
    \\  %i1 = ptradd %in, 4
    \\  %i2 = ptradd %in, 8
    \\  %i3 = ptradd %in, 12
    \\  %v0 = load.i32 %i0, align 4
    \\  %v1 = load.i32 %i1, align 4
    \\  %v2 = load.i32 %i2, align 4
    \\  %v3 = load.i32 %i3, align 4
    \\  %a0 = add.i32 %v0, 1
    \\  %a1 = sub.i32 %v1, 1
    \\  %a2 = add.i32 %v2, 1
    \\  %a3 = sub.i32 %v3, 1
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 4
    \\  %o2 = ptradd %out, 8
    \\  %o3 = ptradd %out, 12
    \\  store.i32 %o0, %a0, align 4
    \\  store.i32 %o1, %a1, align 4
    \\  store.i32 %o2, %a2, align 4
    \\  store.i32 %o3, %a3, align 4
    \\  ret
    \\}
    \\
    \\func @volatile_stores() -> void {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %i0 = ptradd %in, 0
    \\  %i1 = ptradd %in, 4
    \\  %v0 = load.i32 %i0, align 4
    \\  %v1 = load.i32 %i1, align 4
    \\  %a0 = add.i32 %v0, 1
    \\  %a1 = add.i32 %v1, 1
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 4
    \\  store.i32 %o0, %a0, align 4, volatile
    \\  store.i32 %o1, %a1, align 4, volatile
    \\  ret
    \\}
    \\
    \\func @outside_use() -> void {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %i0 = ptradd %in, 0
    \\  %i1 = ptradd %in, 4
    \\  %v0 = load.i32 %i0, align 4
    \\  %v1 = load.i32 %i1, align 4
    \\  %a0 = add.i32 %v0, 1
    \\  %a1 = add.i32 %v1, 1
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 4
    \\  %o4 = ptradd %out, 20
    \\  store.i32 %o0, %a0, align 4
    \\  store.i32 %o1, %a1, align 4
    \\  store.i32 %o4, %a0, align 4
    \\  ret
    \\}
    \\
    \\func @partial_group() -> void {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %i0 = ptradd %in, 0
    \\  %i1 = ptradd %in, 4
    \\  %i2 = ptradd %in, 8
    \\  %v0 = load.i32 %i0, align 4
    \\  %v1 = load.i32 %i1, align 4
    \\  %v2 = load.i32 %i2, align 4
    \\  %a0 = add.i32 %v0, 1
    \\  %a1 = add.i32 %v1, 1
    \\  %a2 = add.i32 %v2, 1
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 4
    \\  %o2 = ptradd %out, 8
    \\  store.i32 %o0, %a0, align 4
    \\  store.i32 %o1, %a1, align 4
    \\  store.i32 %o2, %a2, align 4
    \\  ret
    \\}
;

test "slp vectorizer emits applied and missed remarks" {
    const ok = try explainSource(slp_source, 3, x86Unit(), "vectorized", "@vec_ok");
    defer alloc.free(ok);
    try expectContains(ok, "# slp.0 in @vec_ok was vectorized:");
    try expectContains(ok, "vectorized 4 lanes of i32 into v4xi32 (store offset 0)");

    const non_contiguous = try explainSource(slp_source, 3, x86Unit(), "vectorized", "@non_contiguous");
    defer alloc.free(non_contiguous);
    try expectContains(non_contiguous, "# slp.0 in @non_contiguous was not vectorized:");
    try expectContains(non_contiguous, "legality: store offsets are not contiguous");
    try expectContains(non_contiguous, "hint: place stores at consecutive element offsets");

    const different_ops = try explainSource(slp_source, 3, x86Unit(), "vectorized", "@different_ops");
    defer alloc.free(different_ops);
    try expectContains(different_ops, "# slp.0 in @different_ops was not vectorized:");
    try expectContains(different_ops, "legality: operations across lanes do not match");
    try expectContains(different_ops, "hint: use the same operation tree in every lane");

    const volatile_stores = try explainSource(slp_source, 3, x86Unit(), "vectorized", "@volatile_stores");
    defer alloc.free(volatile_stores);
    try expectContains(volatile_stores, "# slp.0 in @volatile_stores was not vectorized:");
    try expectContains(volatile_stores, "legality: volatile store cannot be vectorized");

    const outside_use = try explainSource(slp_source, 3, x86Unit(), "vectorized", "@outside_use");
    defer alloc.free(outside_use);
    try expectContains(outside_use, "# slp.0 in @outside_use was not vectorized:");
    try expectContains(outside_use, "legality: scalar value has uses outside the SLP group");

    const partial = try explainSource(slp_source, 3, x86Unit(), "vectorized", "@partial_group");
    defer alloc.free(partial);
    try expectContains(partial, "# slp.0 in @partial_group was vectorized:");
    try expectContains(partial, "vectorized 2 lanes of i32 into v2xi32 (store offset 0)");
    try expectContains(partial, "# slp.0 in @partial_group was not vectorized:");
    try expectContains(partial, "legality: partial SLP group");

    const no_unit = try explainSource(slp_source, 3, null, "vectorized", "@vec_ok");
    defer alloc.free(no_unit);
    try expectContains(no_unit, "# slp.0 in @vec_ok was not vectorized:");
    try expectContains(no_unit, "legality: no target vector unit is available");
}

const inline_source =
    \\extern @ext: i64
    \\callconv @weird on x86_64 {
    \\  args: rdi
    \\  returns: rax
    \\}
    \\func @add1(%x: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 1
    \\  ret %a
    \\}
    \\func @caller(%x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 @add1(%x)
    \\  %s = add.i64 %r, 2
    \\  ret %s
    \\}
    \\func @tail_site(%x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 tail @add1(%x)
    \\  ret %r
    \\}
    \\func @callee_with_tail(%x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 tail @add1(%x)
    \\  ret %r
    \\}
    \\func @tail_wrapper(%x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 @callee_with_tail(%x)
    \\  ret %r
    \\}
    \\func callconv @weird @custom_callee(%x: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 1
    \\  ret %a
    \\}
    \\func @custom_caller(%x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 callconv @weird @custom_callee(%x)
    \\  ret %r
    \\}
    \\func @pair(%x: i64, %y: i64) -> (i64, i64) {
    \\entry:
    \\  %a = add.i64 %x, %y
    \\  ret %a, %y
    \\}
    \\func @tuple_caller(%x: i64) -> i64 {
    \\entry:
    \\  %q, %r = call @pair(%x, %x)
    \\  %s = add.i64 %q, %r
    \\  ret %s
    \\}
    \\func @secret_callee(%x: i64) -> i64 {
    \\entry:
    \\  %a = secret add.i64 %x, 1
    \\  ret %a
    \\}
    \\func @secret_caller(%x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 @secret_callee(%x)
    \\  ret %r
    \\}
    \\func @secret_site_caller(%x: i64) -> i64 {
    \\entry:
    \\  secret %r = call.i64 @add1(%x)
    \\  ret %r
    \\}
    \\func @frame_callee(%x: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, %x, frame_state(%x)
    \\  ret %a
    \\}
    \\func @frame_caller(%x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 @frame_callee(%x)
    \\  ret %r
    \\}
    \\func @frame_site_caller(%x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 @add1(%x), frame_state(%x)
    \\  ret %r
    \\}
    \\func @indirect_caller(%fp: ptr, %x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 %fp(%x)
    \\  ret %r
    \\}
    \\func @symbol_caller(%x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 @ext(%x)
    \\  ret %r
    \\}
    \\func @fact(%n: i64) -> i64 {
    \\entry:
    \\  %one = const.i64 1
    \\  %base = icmp.sle.i64 %n, %one
    \\  brif %base, done(%one), step(%n)
    \\step(%x: i64):
    \\  %m = sub.i64 %x, %one
    \\  %r = call.i64 @fact(%m)
    \\  %v = mul.i64 %x, %r
    \\  br done(%v)
    \\done(%r2: i64):
    \\  ret %r2
    \\}
    \\func @even(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.sle.i64 %n, %z
    \\  brif %c, yes, no
    \\yes:
    \\  %one = const.i64 1
    \\  ret %one
    \\no:
    \\  %one2 = const.i64 1
    \\  %m = sub.i64 %n, %one2
    \\  %r = call.i64 @odd(%m)
    \\  ret %r
    \\}
    \\func @odd(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.sle.i64 %n, %z
    \\  brif %c, yes, no
    \\yes:
    \\  %z2 = const.i64 0
    \\  ret %z2
    \\no:
    \\  %one = const.i64 1
    \\  %m = sub.i64 %n, %one
    \\  %r = call.i64 @even(%m)
    \\  ret %r
    \\}
    \\func @wrap(%n: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 @fact(%n)
    \\  ret %r
    \\}
;

test "inliner emits applied and missed remarks with reasons" {
    const output = try explainSource(inline_source, 2, null, "inlined", null);
    defer alloc.free(output);

    try expectContains(output, "# @caller -> @add1 was inlined:");
    try expectContains(output, "inlined callee cost 3 (1 blocks, 4 values)");
    try expectContains(output, "# @tail_site -> @add1 was not inlined:");
    try expectContains(output, "legality: tail call sites are never inlined");
    try expectContains(output, "# @tail_wrapper -> @callee_with_tail was not inlined:");
    try expectContains(output, "legality: callee contains a tail call");
    try expectContains(output, "# @custom_caller -> @custom_callee was not inlined:");
    try expectContains(output, "legality: calling convention weird is not c");
    try expectContains(output, "# @tuple_caller -> @pair was not inlined:");
    try expectContains(output, "legality: tuple-return callees are not inlined");
    try expectContains(output, "# @secret_caller -> @secret_callee was not inlined:");
    try expectContains(output, "legality: callee uses secret values");
    try expectContains(output, "# @secret_site_caller -> @add1 was not inlined:");
    try expectContains(output, "legality: secret call site cannot be inlined");
    try expectContains(output, "# @frame_caller -> @frame_callee was not inlined:");
    try expectContains(output, "legality: callee uses frame_state operands");
    try expectContains(output, "# @frame_site_caller -> @add1 was not inlined:");
    try expectContains(output, "legality: call site carries frame_state");
    try expectContains(output, "# @indirect_caller -> indirect was not inlined:");
    try expectContains(output, "legality: indirect call target is not a defined function");
    try expectContains(output, "# @symbol_caller -> @ext was not inlined:");
    try expectContains(output, "legality: call targets external symbol @ext");
    try expectContains(output, "# @fact -> @fact was not inlined:");
    try expectContains(output, "legality: recursive call (self-recursion)");
    try expectContains(output, "# @even -> @odd was not inlined:");
    try expectContains(output, "legality: recursive call (mutual recursion cycle)");
    try expectContains(output, "# @wrap -> @fact was not inlined:");
    try expectContains(output, "legality: callee is recursive (self-recursion)");

    const selected = try explainSource(inline_source, 2, null, "inlined", "@caller -> @add1");
    defer alloc.free(selected);
    try std.testing.expectEqualStrings(
        \\# @caller -> @add1 was inlined:
        \\#   inlined callee cost 3 (1 blocks, 4 values)
        \\
    , selected);
}

fn appendFormat(buf: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) !void {
    const line = try std.fmt.allocPrint(alloc, fmt, args);
    defer alloc.free(line);
    try buf.appendSlice(alloc, line);
}

fn buildLargeSource(ops: usize) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);

    try buf.appendSlice(alloc, "func @big(%x: i64) -> i64 {\nentry:\n");
    try buf.appendSlice(alloc, "  %v0 = add.i64 %x, 1\n");
    var i: usize = 1;
    while (i < ops) : (i += 1) {
        try appendFormat(&buf, "  %v{d} = add.i64 %v{d}, 1\n", .{ i, i - 1 });
    }
    try appendFormat(&buf, "  ret %v{d}\n", .{ops - 1});
    try buf.appendSlice(alloc, "}\n");
    try buf.appendSlice(alloc, "func @caller(%x: i64) -> i64 {\nentry:\n");
    try buf.appendSlice(alloc, "  %r = call.i64 @big(%x)\n");
    try buf.appendSlice(alloc, "  ret %r\n");
    try buf.appendSlice(alloc, "}\n");
    return try buf.toOwnedSlice(alloc);
}

fn buildGrowthSource(calls: usize) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);

    try buf.appendSlice(alloc, "func @small(%x: i64) -> i64 {\nentry:\n");
    // NOTE: bigger than a call to it, so the caller growth limit applies.
    try buf.appendSlice(alloc, "  %v0 = add.i64 %x, 1\n");
    for (1..5) |i| {
        try appendFormat(&buf, "  %v{d} = add.i64 %v{d}, 2\n", .{ i, i - 1 });
    }
    try buf.appendSlice(alloc, "  ret %v4\n");
    try buf.appendSlice(alloc, "}\n");
    try buf.appendSlice(alloc, "func @caller(%x: i64) -> i64 {\nentry:\n");
    for (0..calls) |i| {
        try appendFormat(&buf, "  %r{d} = call.i64 @small(%x)\n", .{i});
    }
    try appendFormat(&buf, "  ret %r{d}\n", .{calls - 1});
    try buf.appendSlice(alloc, "}\n");
    return try buf.toOwnedSlice(alloc);
}

test "inliner remarks report cost and caller growth limits" {
    const large = try buildLargeSource(60);
    defer alloc.free(large);
    const cost = try explainSource(large, 1, null, "inlined", "@caller -> @big");
    defer alloc.free(cost);
    try expectContains(cost, "# @caller -> @big was not inlined:");
    try expectContains(cost, "cost: callee cost");
    try expectContains(cost, "exceeds limit");
    try expectContains(cost, "hint: reduce the callee size or raise the optimization level");

    const growth_source = try buildGrowthSource(30);
    defer alloc.free(growth_source);
    const growth = try explainSource(growth_source, 1, null, "inlined", "@caller -> @small");
    defer alloc.free(growth);
    try expectContains(growth, "cost: caller growth");
    try expectContains(growth, "exceeds limit 256");
}

const differential_source =
    \\global @in: v4xi32 = { 1, 2, 3, 4 }
    \\global @out: v4xi32 = { 0, 0, 0, 0 }
    \\
    \\func @add1(%x: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 1
    \\  ret %a
    \\}
    \\func @caller(%x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 @add1(%x)
    \\  %s = mul.i64 %r, 2
    \\  ret %s
    \\}
    \\func @slp_kernel() -> void {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %i0 = ptradd %in, 0
    \\  %i1 = ptradd %in, 4
    \\  %i2 = ptradd %in, 8
    \\  %i3 = ptradd %in, 12
    \\  %v0 = load.i32 %i0, align 4
    \\  %v1 = load.i32 %i1, align 4
    \\  %v2 = load.i32 %i2, align 4
    \\  %v3 = load.i32 %i3, align 4
    \\  %a0 = add.i32 %v0, 5
    \\  %a1 = add.i32 %v1, 5
    \\  %a2 = add.i32 %v2, 5
    \\  %a3 = add.i32 %v3, 5
    \\  %o0 = ptradd %out, 0
    \\  %o1 = ptradd %out, 4
    \\  %o2 = ptradd %out, 8
    \\  %o3 = ptradd %out, 12
    \\  store.i32 %o0, %a0, align 4
    \\  store.i32 %o1, %a1, align 4
    \\  store.i32 %o2, %a2, align 4
    \\  store.i32 %o3, %a3, align 4
    \\  ret
    \\}
    \\func @kernel(%n: i64, %k: i32) -> void {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%zero)
    \\loop(%i: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, exit
    \\body:
    \\  %off = shl.i64 %i, 2
    \\  %pin = ptradd %in, %off
    \\  %v = load.i32 %pin, align 4
    \\  %res = add.i32 %v, %k
    \\  %pout = ptradd %out, %off
    \\  store.i32 %pout, %res, align 4
    \\  br latch
    \\latch:
    \\  %next = add.i64 %i, %one
    \\  br loop(%next)
    \\exit:
    \\  ret
    \\}
;

test "remarks do not alter optimized IR or behavior" {
    var plain_ctx = try ir.Context.init(alloc);
    defer plain_ctx.deinit();
    var remark_ctx = try ir.Context.init(alloc);
    defer remark_ctx.deinit();
    const plain = try text.parseModule(alloc, &plain_ctx, differential_source);
    const with_remarks = try text.parseModule(alloc, &remark_ctx, differential_source);
    try verifier.verifyModule(alloc, plain);
    try verifier.verifyModule(alloc, with_remarks);

    try optimize.optimizeModuleWithOptions(alloc, plain, 3, .{ .unit = x86Unit() });
    var recorder = remarks.Recorder.init(alloc);
    defer recorder.deinit();
    try optimize.optimizeModuleWithOptions(alloc, with_remarks, 3, .{
        .unit = x86Unit(),
        .remarks = &recorder,
    });
    try verifier.verifyModule(alloc, plain);
    try verifier.verifyModule(alloc, with_remarks);
    try std.testing.expect(recorder.remarks.items.len > 0);

    const plain_text = try text.printModule(alloc, plain);
    defer alloc.free(plain_text);
    const remark_text = try text.printModule(alloc, with_remarks);
    defer alloc.free(remark_text);
    try std.testing.expectEqualStrings(plain_text, remark_text);

    const plain_caller = plain.findFunction("caller").?;
    const remark_caller = with_remarks.findFunction("caller").?;
    const plain_arg = interp.Result.fromInt(try plain_ctx.typeInt(64), 21);
    const remark_arg = interp.Result.fromInt(try remark_ctx.typeInt(64), 21);
    const before = try interp.evalFunction(alloc, plain_caller, &.{plain_arg});
    defer before.deinit(alloc);
    const after = try interp.evalFunction(alloc, remark_caller, &.{remark_arg});
    defer after.deinit(alloc);
    try std.testing.expectEqual(before.poison, after.poison);
    try std.testing.expectEqual(before.bits, after.bits);
}

test "remarks are not emitted at O0" {
    const output = try explainSource(differential_source, 0, x86Unit(), "vectorized", null);
    defer alloc.free(output);
    try std.testing.expectEqualStrings("# no remarks matched\n", output);
}
