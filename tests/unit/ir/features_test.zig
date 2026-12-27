const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const types = @import("../../../src/ir/types.zig");
const builder_mod = @import("../../../src/ir/builder.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const text = @import("../../../src/ir/text/mod.zig");
const binary = @import("../../../src/ir/binary/mod.zig");

const alloc = std.testing.allocator;

fn roundTrip(source: []const u8) ![]u8 {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();

    const module = try text.parseModule(alloc, &ctx, source);
    try verifier.verifyModule(alloc, module);

    const printed = try text.printModule(alloc, module);
    errdefer alloc.free(printed);

    const reparsed = try text.parseModule(alloc, &ctx, printed);
    try verifier.verifyModule(alloc, reparsed);

    const printed_again = try text.printModule(alloc, reparsed);
    defer alloc.free(printed_again);
    try std.testing.expectEqualStrings(printed, printed_again);
    return printed;
}

fn binaryRoundTrip(ctx: *ir.Context, module: *ir.Module) !*ir.Module {
    const bytes = try binary.encodeModule(alloc, module);
    defer alloc.free(bytes);

    const decoded = try binary.decodeModule(alloc, ctx, bytes);
    try verifier.verifyModule(alloc, decoded);

    const reencoded = try binary.encodeModule(alloc, decoded);
    defer alloc.free(reencoded);
    try std.testing.expectEqualSlices(u8, bytes, reencoded);
    return decoded;
}

const tuple_source =
    \\func @sugar(%x: i64, %y: i64) -> i64 {
    \\  entry:
    \\    %q, %r = call @divmod(%x, %y)
    \\    %sum = add.i64 %q, %r
    \\    ret %sum
    \\}
    \\
    \\func @divmod(%a: i64, %b: i64) -> (i64, i64) {
    \\  entry:
    \\    %q = sdiv.safe.i64 %a, %b
    \\    %r = srem.safe.i64 %a, %b
    \\    ret %q, %r
    \\}
    \\
    \\func @canonical(%x: i64, %y: i64) -> i64 {
    \\  entry:
    \\    %t = call.(i64, i64) @divmod(%x, %y)
    \\    %q = extract.0 %t
    \\    %r = extract.1 %t
    \\    %d = sub.i64 %q, %r
    \\    ret %d
    \\}
    \\
    \\func @ext_sym(%x: i64) -> (i64, i1) {
    \\  entry:
    \\    %t = call.(i64, i1) @extern_pair(%x)
    \\    %v = extract.0 %t
    \\    %f = extract.1 %t
    \\    ret %v, %f
    \\}
    \\
;

test "tuple types, multiple returns, calls and extract round-trip" {
    const printed = try roundTrip(tuple_source);
    defer alloc.free(printed);

    try std.testing.expect(std.mem.indexOf(u8, printed, "func @divmod(%a: i64, %b: i64) -> (i64, i64)") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "call.(i64, i64) @divmod") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "call.(i64, i1) @extern_pair") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "extract.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "ret %q, %r") != null);

    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, tuple_source);
    const decoded = try binaryRoundTrip(&ctx, module);
    const decoded_text = try text.printModule(alloc, decoded);
    defer alloc.free(decoded_text);
    try std.testing.expectEqualStrings(printed, decoded_text);

    const divmod = decoded.findFunction("divmod").?;
    try std.testing.expect(divmod.ret_type.isTuple());
    try std.testing.expectEqual(@as(usize, 2), divmod.ret_type.elems.len);
}

test "tuple type interning and validation" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();

    const i64_ty = try ctx.typeInt(64);
    const i1_ty = try ctx.typeInt(1);
    const void_ty = try ctx.typeVoid();
    const elems = [_]*const types.Type{ i64_ty, i1_ty };
    const tuple_ty = try ctx.typeTuple(&elems);
    const again = try ctx.typeTuple(&elems);
    try std.testing.expect(tuple_ty == again);
    try std.testing.expect(tuple_ty.isTuple());
    try std.testing.expect(!tuple_ty.isFloat());

    var name_buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings("(i64, i1)", tuple_ty.name(&name_buf));

    try std.testing.expectError(error.InvalidType, ctx.typeTuple(&.{}));
    const with_void = [_]*const types.Type{ i64_ty, void_ty };
    try std.testing.expectError(error.InvalidType, ctx.typeTuple(&with_void));
    const nested = [_]*const types.Type{tuple_ty};
    try std.testing.expectError(error.InvalidType, ctx.typeTuple(&nested));

    const bf16_ty = try ctx.typeBf16();
    try std.testing.expect(bf16_ty.isFloat());
    try std.testing.expect(bf16_ty.isBf16());
    try std.testing.expectEqual(@as(u32, 16), bf16_ty.totalBits());
    try std.testing.expectEqual(@as(u32, 2), bf16_ty.sizeBytes());
    try std.testing.expectEqualStrings("bf16", bf16_ty.name(&name_buf));

    const ref_ty = try ctx.typeRef();
    try std.testing.expect(ref_ty.isRef());
    try std.testing.expect(ref_ty.isPointer());
    try std.testing.expectEqual(@as(u32, 64), ref_ty.totalBits());
    try std.testing.expectEqualStrings("ref", ref_ty.name(&name_buf));
}

const checked_source =
    \\func @checked(%a: i64, %b: i64, %p: ptr, %i: i64, %len: i64) -> (i64, i1) {
    \\  entry:
    \\    %t = add.ovf.s.i64 %a, %b
    \\    %r = extract.0 %t
    \\    %o = extract.1 %t
    \\    %u = sub.ovf.u.i64 %a, %b
    \\    %m = mul.ovf.u.i64 %a, %b
    \\    %ts = add.trap.s.i64 %a, %b, trap 42
    \\    %tu = sub.trap.u.i64 %a, %b
    \\    %tm = mul.trap.s.i64 %a, %b, trap 7
    \\    check.bounds %i, %len, trap 99
    \\    check.null %p, trap 5
    \\    %q = sdiv.safe.i64 %a, %b, exact
    \\    %rr = urem.safe.i64 %a, %b
    \\    %qs = sdiv.safe.i64 %a, %b
    \\    ret %qs, %o
    \\}
    \\
    \\func @multi_ovf(%a: i64, %b: i64) -> i64 {
    \\  entry:
    \\    %r, %o = add.ovf.s.i64 %a, %b
    \\    %x = zext.i64 %o
    \\    %sum = add.i64 %r, %x
    \\    ret %sum
    \\}
    \\
    \\func @trapfn() -> void {
    \\  entry:
    \\    trap 1234
    \\}
    \\
;

test "checked ops traps and safe division round-trip" {
    const printed = try roundTrip(checked_source);
    defer alloc.free(printed);

    try std.testing.expect(std.mem.indexOf(u8, printed, "add.trap.s.i64 %a, %b, trap 42") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "check.bounds %i, %len, trap 99") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "check.null %p, trap 5") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "trap 1234") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "sdiv.safe.i64 %a, %b, exact") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "add.ovf.s.i64 %a, %b") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "extract.1") != null);

    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, checked_source);
    const decoded = try binaryRoundTrip(&ctx, module);
    const decoded_text = try text.printModule(alloc, decoded);
    defer alloc.free(decoded_text);
    try std.testing.expectEqualStrings(printed, decoded_text);

    const trapfn = decoded.findFunction("trapfn").?;
    const trap_value = trapfn.values.items[0];
    try std.testing.expectEqual(ir.Op.trap, trap_value.op);
    try std.testing.expectEqual(@as(u16, 1234), trap_value.trap_code);
    try std.testing.expect(trap_value.op.isTerminator());
    try std.testing.expect(!trap_value.op.isPure());
}

const tail_source =
    \\func @callee(%a: i64) -> i64 {
    \\  entry:
    \\    ret %a
    \\}
    \\
    \\func @tail_ok(%a: i64) -> i64 {
    \\  entry:
    \\    %r = call.i64 tail @callee(%a)
    \\    ret %r
    \\}
    \\
    \\func @tail_fast(%a: i64) -> i64 {
    \\  entry:
    \\    %r = call.i64 fast tail @callee(%a)
    \\    ret %r
    \\}
    \\
    \\func @pn(%a: i64) -> i64 {
    \\  entry:
    \\    %r = call.i64 preserve_none @callee(%a)
    \\    ret %r
    \\}
    \\
    \\func @tuple_tail(%a: i64, %b: i64) -> (i64, i64) {
    \\  entry:
    \\    %q, %r = call fast tail @divmod2(%a, %b)
    \\    ret %q, %r
    \\}
    \\
    \\func @divmod2(%a: i64, %b: i64) -> (i64, i64) {
    \\  entry:
    \\    ret %a, %b
    \\}
    \\
;

test "preserve_none and tail marker round-trip and verification" {
    const printed = try roundTrip(tail_source);
    defer alloc.free(printed);

    try std.testing.expect(std.mem.indexOf(u8, printed, "call.i64 preserve_none @callee") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "call.i64 tail @callee") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "call.i64 fast tail @callee") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "call.(i64, i64) fast tail @divmod2") != null);

    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, tail_source);
    const decoded = try binaryRoundTrip(&ctx, module);
    const pn = decoded.findFunction("pn").?;
    var saw_preserve_none = false;
    for (pn.values.items) |value| {
        if (value.op != .call) continue;
        if (value.extra.call.cc == .preserve_none) saw_preserve_none = true;
    }
    try std.testing.expect(saw_preserve_none);
    var saw_tail = false;
    for (decoded.findFunction("tail_ok").?.values.items) |value| {
        if (value.op != .call) continue;
        if (value.extra.call.tail) saw_tail = true;
    }
    try std.testing.expect(saw_tail);

    var bad_ctx = try ir.Context.init(alloc);
    defer bad_ctx.deinit();
    const bad_tail =
        \\func @callee(%a: i64) -> i64 {
        \\  entry:
        \\    ret %a
        \\}
        \\func @bad(%a: i64) -> i64 {
        \\  entry:
        \\    %r = call.i64 tail @callee(%a)
        \\    %x = add.i64 %r, %a
        \\    ret %x
        \\}
    ;
    try std.testing.expectError(error.InvalidCall, text.parseModule(alloc, &bad_ctx, bad_tail));

    const bad_ret =
        \\func @callee(%a: i64) -> i64 {
        \\  entry:
        \\    ret %a
        \\}
        \\func @bad(%a: i64) -> i64 {
        \\  entry:
        \\    %r = call.i64 tail @callee(%a)
        \\    ret %a
        \\}
    ;
    try std.testing.expectError(error.InvalidCall, text.parseModule(alloc, &bad_ctx, bad_ret));
}

fn expectInvalidTail(source: []const u8) !void {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    try std.testing.expectError(error.InvalidCall, text.parseModule(alloc, &ctx, source));
}

test "verifier enforces C tail call signature restrictions" {
    try expectInvalidTail(
        \\func @too_many_int(%a: i64, %b: i64, %c: i64, %d: i64, %e: i64, %f: i64, %g: i64, %h: i64, %i: i64) -> i64 {
        \\  entry:
        \\    %r = call.i64 tail @ext(%a, %b, %c, %d, %e, %f, %g, %h, %i)
        \\    ret %r
        \\}
    );

    var eight_ctx = try ir.Context.init(alloc);
    defer eight_ctx.deinit();
    const eight_int =
        \\func @eight_int(%a: i64, %b: i64, %c: i64, %d: i64, %e: i64, %f: i64, %g: i64, %h: i64) -> i64 {
        \\  entry:
        \\    %r = call.i64 tail @ext(%a, %b, %c, %d, %e, %f, %g, %h)
        \\    ret %r
        \\}
    ;
    _ = try text.parseModule(alloc, &eight_ctx, eight_int);

    try expectInvalidTail(
        \\func @too_many_float(%a: f64, %b: f64, %c: f64, %d: f64, %e: f64, %f: f64, %g: f64, %h: f64, %i: f64) -> f64 {
        \\  entry:
        \\    %r = call.f64 tail @ext(%a, %b, %c, %d, %e, %f, %g, %h, %i)
        \\    ret %r
        \\}
    );

    try expectInvalidTail(
        \\func @wide_int(%a: i128) -> i128 {
        \\  entry:
        \\    %r = call.i128 tail @ext(%a)
        \\    ret %r
        \\}
    );

    try expectInvalidTail(
        \\func @half(%a: f16) -> f16 {
        \\  entry:
        \\    %r = call.f16 tail @ext(%a)
        \\    ret %r
        \\}
    );

    try expectInvalidTail(
        \\func @bfloat(%a: bf16) -> bf16 {
        \\  entry:
        \\    %r = call.bf16 tail @ext(%a)
        \\    ret %r
        \\}
    );

    try expectInvalidTail(
        \\func @vector(%a: v4xf32) -> v4xf32 {
        \\  entry:
        \\    %r = call.v4xf32 tail @ext(%a)
        \\    ret %r
        \\}
    );

    try expectInvalidTail(
        \\func @pair(%a: i64, %b: i64) -> (i64, i64) {
        \\  entry:
        \\    ret %a, %b
        \\}
        \\func @tuple_c_tail(%a: i64, %b: i64) -> (i64, i64) {
        \\  entry:
        \\    %q, %r = call tail @pair(%a, %b)
        \\    ret %q, %r
        \\}
    );

    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const fast_wide =
        \\func @fast_wide(%a: i64, %b: i64, %c: i64, %d: i64, %e: i64, %f: i64, %g: i64) -> i64 {
        \\  entry:
        \\    %r = call.i64 fast tail @ext(%a, %b, %c, %d, %e, %f, %g)
        \\    ret %r
        \\}
    ;
    _ = try text.parseModule(alloc, &ctx, fast_wide);
}

const attrs_source =
    \\func @attrs(%a: i64, %b: i64, %p: ptr) -> i64 {
    \\  entry:
    \\    %sum = secret add.i64 %a, %b
    \\    %masked = add.i64 %sum, %b, nsw, frame_state(%a, %b)
    \\    %v = load.i64 %p, align 8, frame_state(%a, %masked)
    \\    check.null %p, trap 7, frame_state(%a)
    \\    %out = add.i64 %v, %masked
    \\    ret %out
    \\}
    \\
    \\func @prefix_secret(%a: i64, %b: i64) -> i64 {
    \\  entry:
    \\    secret %y = sub.i64 %a, %b
    \\    ret %y
    \\}
    \\
;

test "secret and frame_state round-trip and verification" {
    const printed = try roundTrip(attrs_source);
    defer alloc.free(printed);

    try std.testing.expect(std.mem.indexOf(u8, printed, "%sum = secret add.i64 %a, %b") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "frame_state(%a, %b)") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "frame_state(%a, %masked)") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "check.null %p, trap 7, frame_state(%a)") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "%y = secret sub.i64 %a, %b") != null);

    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, attrs_source);
    const decoded = try binaryRoundTrip(&ctx, module);
    const decoded_text = try text.printModule(alloc, decoded);
    defer alloc.free(decoded_text);
    try std.testing.expectEqualStrings(printed, decoded_text);

    const attrs = decoded.findFunction("attrs").?;
    var saw_secret = false;
    var saw_frame_state = false;
    for (attrs.values.items) |value| {
        if (value.secret) saw_secret = true;
        if (value.frame_state.len > 0) saw_frame_state = true;
    }
    try std.testing.expect(saw_secret);
    try std.testing.expect(saw_frame_state);

    const bad_frame_state =
        \\func @bad(%a: i64, %c: i1) -> i64 {
        \\  entry:
        \\    brif %c, left, right
        \\  left:
        \\    %x = add.i64 %a, %a
        \\    br merge
        \\  right:
        \\    %y = add.i64 %a, %a, frame_state(%x)
        \\    br merge
        \\  merge:
        \\    ret %a
        \\}
    ;
    try std.testing.expectError(error.UseNotDominated, text.parseModule(alloc, &ctx, bad_frame_state));
}

const types_source =
    \\func @types(%r: ref, %x: bf16, %p: ptr) -> bf16 {
    \\  entry:
    \\    %null = const.null ref
    \\    %c = const.bf16 1.5
    \\    %h = const.bf16 0x3fc0
    \\    %slot = alloca.bf16, align 2
    \\    store.bf16 %slot, %x, align 2
    \\    %v = load.bf16 %slot, align 2
    \\    %sum = fadd.bf16 %v, %c
    \\    %neg = fneg.bf16 %sum
    \\    %abs = fabs.bf16 %neg
    \\    %cmp = fcmp.ogt.bf16 %abs, %h
    \\    %f32 = fpext.f32 %abs
    \\    %back = fptrunc.bf16 %f32
    \\    %i16 = bitcast.i16 %back
    \\    %frm = bitcast.bf16 %i16
    \\    %refslot = alloca.ref, align 8
    \\    store.ref %refslot, %r, align 8
    \\    %r2 = load.ref %refslot, align 8
    \\    %off = const.i64 8
    \\    %q = ptradd %r, %off
    \\    check.null %r, trap 3
    \\    %x64 = fpext.f64 %x
    \\    ret %frm
    \\}
    \\
;

test "ref and bf16 text and binary round-trip" {
    const printed = try roundTrip(types_source);
    defer alloc.free(printed);

    try std.testing.expect(std.mem.indexOf(u8, printed, "func @types(%r: ref, %x: bf16, %p: ptr) -> bf16") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "const.bf16 0x3fc0") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "const.null ref") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "fadd.bf16") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "store.ref") != null);

    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, types_source);
    const decoded = try binaryRoundTrip(&ctx, module);
    const decoded_text = try text.printModule(alloc, decoded);
    defer alloc.free(decoded_text);
    try std.testing.expectEqualStrings(printed, decoded_text);
}

test "builder tuple checked trap attributes and tail APIs" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const mod = try ctx.createModule("built_checked");
    const i64_ty = try ctx.typeInt(64);
    const void_ty = try ctx.typeVoid();
    const ptr_ty = try ctx.typePtr(0);
    const ref_ty = try ctx.typeRef();
    const elems = [_]*const types.Type{ i64_ty, i64_ty };
    const tuple_ty = try ctx.typeTuple(&elems);

    const param_types = [_]*const types.Type{ i64_ty, i64_ty };
    const pair = try mod.createFunction("pair", .c, &param_types, tuple_ty);
    var pb = try builder_mod.FunctionBuilder.init(pair);
    const p0 = pair.params.items[0];
    const p1 = pair.params.items[1];
    _ = try pb.retMulti(&.{ p0, p1 });

    const caller_types = [_]*const types.Type{ i64_ty, i64_ty };
    const caller = try mod.createFunction("caller", .c, &caller_types, i64_ty);
    var cb = try builder_mod.FunctionBuilder.init(caller);
    const a = caller.params.items[0];
    const b = caller.params.items[1];
    const call_value = try cb.callWithTail(.{ .function = pair }, &.{ a, b }, tuple_ty, .fast, false);
    const q = try cb.extract(call_value, 0);
    const flag = try cb.extract(call_value, 1);
    try cb.setFrameState(call_value, &.{ a, b });
    const sum = try cb.binary(.add, q, flag, .{});
    cb.markSecret(sum);
    _ = try cb.retMulti(&.{sum});

    const tailer = try mod.createFunction("tailer", .c, &caller_types, tuple_ty);
    var tb = try builder_mod.FunctionBuilder.init(tailer);
    const tail_call = try tb.callWithTail(
        .{ .function = pair },
        &.{ tailer.params.items[0], tailer.params.items[1] },
        tuple_ty,
        .fast,
        true,
    );
    const tail_q = try tb.extract(tail_call, 0);
    const tail_flag = try tb.extract(tail_call, 1);
    _ = try tb.retMulti(&.{ tail_q, tail_flag });

    const checked_types = [_]*const types.Type{ i64_ty, i64_ty, ptr_ty, ref_ty };
    const checked = try mod.createFunction("checked", .c, &checked_types, void_ty);
    var kb = try builder_mod.FunctionBuilder.init(checked);
    const ovf = try kb.ovfBinary(.add_ovf_s, checked.params.items[0], checked.params.items[1]);
    _ = try kb.extract(ovf, 0);
    const trap_res = try kb.trapBinary(.sub_trap_u, checked.params.items[0], checked.params.items[1], 77);
    _ = try kb.checkBounds(checked.params.items[0], checked.params.items[1], 12);
    _ = try kb.checkNull(checked.params.items[3], 13);
    const safe = try kb.binary(.udiv_safe, checked.params.items[0], checked.params.items[1], .{});
    _ = safe;
    _ = trap_res;
    _ = try kb.trap(99);

    try verifier.verifyModule(alloc, mod);

    const printed = try text.printModule(alloc, mod);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "func @pair(%0: i64, %1: i64) -> (i64, i64)") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "call.(i64, i64) fast @pair") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "call.(i64, i64) fast tail @pair") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "secret add.i64") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "frame_state(%0, %1)") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "sub.trap.u.i64") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "check.null %3, trap 13") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "trap 99") != null);

    const reparsed = try text.parseModule(alloc, &ctx, printed);
    try verifier.verifyModule(alloc, reparsed);
    const decoded = try binaryRoundTrip(&ctx, reparsed);
    const decoded_text = try text.printModule(alloc, decoded);
    defer alloc.free(decoded_text);
    try std.testing.expectEqualStrings(printed, decoded_text);
}

test "binary round-trip source locations and reject invalid file index" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const source =
        \\file @0 "src/a.c"
        \\file @1 "src/b.c"
        \\func @f(%x: i64) -> i64 {
        \\  entry:
        \\    %y = add.i64 %x, %x, loc 1:10:2
        \\    ret %y, loc 0:11:3
        \\}
        \\
    ;
    const module = try text.parseModule(alloc, &ctx, source);
    const bytes = try binary.encodeModule(alloc, module);
    defer alloc.free(bytes);
    const decoded = try binary.decodeModule(alloc, &ctx, bytes);
    try verifier.verifyModule(alloc, decoded);
    const reencoded = try binary.encodeModule(alloc, decoded);
    defer alloc.free(reencoded);
    try std.testing.expectEqualSlices(u8, bytes, reencoded);
    try std.testing.expectEqual(@as(usize, 2), decoded.source_files.items.len);
    try std.testing.expectEqualStrings("src/a.c", decoded.source_files.items[0]);
    try std.testing.expectEqualStrings("src/b.c", decoded.source_files.items[1]);
    const func = decoded.findFunction("f").?;
    const add_value = func.values.items[1];
    try std.testing.expectEqual(@as(u32, 1), add_value.source_loc.?.file);
    try std.testing.expectEqual(@as(u32, 10), add_value.source_loc.?.line);
    try std.testing.expectEqual(@as(u32, 2), add_value.source_loc.?.column);
    try std.testing.expectEqual(@as(u32, 0), func.values.items[2].source_loc.?.file);

    func.values.items[1].source_loc.?.file = 7;
    const bad = try binary.encodeModule(alloc, decoded);
    defer alloc.free(bad);
    try std.testing.expectError(error.InvalidSourceLoc, binary.decodeModule(alloc, &ctx, bad));
}

test "atomic operations text and binary round-trip and verification" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const source =
        \\func @atom(%p: ptr, %x: i64) -> i64 {
        \\  entry:
        \\    %empty = alloca.i64, align 8
        \\    atomic.store.i64 %p, %x, ordering release, align 8
        \\    %a = atomic.load.i64 %p, ordering acquire, align 8
        \\    %b = atomic.rmw.xchg.i64 %p, %x, ordering relaxed, align 8
        \\    %c = atomic.rmw.add.i64 %p, %x, ordering acq_rel, align 8
        \\    %d = atomic.rmw.sub.i64 %p, %x, ordering seq_cst, align 8
        \\    %e = atomic.rmw.and.i64 %p, %x, ordering acquire, align 8
        \\    %f = atomic.rmw.or.i64 %p, %x, ordering release, align 8
        \\    %g = atomic.rmw.xor.i64 %p, %x, ordering relaxed, align 8
        \\    %h = atomic.cmpxchg.i64 %p, %a, %x, ordering seq_cst, failure acquire, align 8
        \\    fence.acquire
        \\    fence.release
        \\    fence.acq_rel
        \\    fence.seq_cst
        \\    %s1 = add.i64 %a, %b
        \\    %s2 = add.i64 %s1, %c
        \\    %s3 = add.i64 %s2, %d
        \\    %s4 = add.i64 %s3, %e
        \\    %s5 = add.i64 %s4, %f
        \\    %s6 = add.i64 %s5, %g
        \\    %s7 = add.i64 %s6, %h
        \\    ret %s7
        \\}
        \\func @atom8(%p: ptr, %x: i8) -> i8 {
        \\  entry:
        \\    atomic.store.i8 %p, %x, ordering relaxed, align 1
        \\    %r = atomic.load.i8 %p, ordering seq_cst, align 1
        \\    ret %r
        \\}
        \\func @atomptr(%p: ptr, %a: ptr, %b: ptr) -> ptr {
        \\  entry:
        \\    %old = atomic.rmw.xchg.ptr %p, %a, ordering acq_rel, align 8
        \\    %cx = atomic.cmpxchg.ptr %p, %a, %b, ordering acquire, failure relaxed, align 8
        \\    ret %cx
        \\}
    ;
    const module = try text.parseModule(alloc, &ctx, source);
    try verifier.verifyModule(alloc, module);
    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "atomic.store.i64 %p, %x, ordering release, align 8") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "atomic.rmw.add.i64 %p, %x, ordering acq_rel, align 8") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "atomic.cmpxchg.i64 %p, %a, %x, ordering seq_cst, failure acquire, align 8") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "fence.seq_cst") != null);
    const decoded = try binaryRoundTrip(&ctx, module);
    const decoded_text = try text.printModule(alloc, decoded);
    defer alloc.free(decoded_text);
    try std.testing.expectEqualStrings(printed, decoded_text);
}

test "atomic validation rejects invalid orderings alignments and widths" {
    const cases = [_]struct { source: []const u8, expected: anyerror }{
        .{
            .source =
            \\func @f(%p: ptr) -> i64 {
            \\  entry:
            \\    %r = atomic.load.i64 %p, ordering release, align 8
            \\    ret %r
            \\}
            ,
            .expected = error.InvalidLoadStore,
        },
        .{
            .source =
            \\func @f(%p: ptr, %x: i64) -> i64 {
            \\  entry:
            \\    atomic.store.i64 %p, %x, ordering acquire, align 8
            \\    %z = const.i64 0
            \\    ret %z
            \\}
            ,
            .expected = error.InvalidLoadStore,
        },
        .{
            .source =
            \\func @f(%p: ptr, %x: i64) -> i64 {
            \\  entry:
            \\    %r = atomic.cmpxchg.i64 %p, %x, %x, ordering acquire, failure release, align 8
            \\    ret %r
            \\}
            ,
            .expected = error.InvalidLoadStore,
        },
        .{
            .source =
            \\func @f(%p: ptr, %x: i64) -> i64 {
            \\  entry:
            \\    %r = atomic.cmpxchg.i64 %p, %x, %x, ordering acquire, failure seq_cst, align 8
            \\    ret %r
            \\}
            ,
            .expected = error.InvalidLoadStore,
        },
        .{
            .source =
            \\func @f(%p: ptr) -> i64 {
            \\  entry:
            \\    %r = atomic.load.i64 %p, ordering relaxed, align 4
            \\    ret %r
            \\}
            ,
            .expected = error.InvalidLoadStore,
        },
        .{
            .source =
            \\func @f(%p: ptr) -> i128 {
            \\  entry:
            \\    %r = atomic.load.i128 %p, ordering relaxed, align 16
            \\    ret %r
            \\}
            ,
            .expected = error.InvalidLoadStore,
        },
        .{
            .source =
            \\func @f() -> i64 {
            \\  entry:
            \\    fence.relaxed
            \\    %z = const.i64 0
            \\    ret %z
            \\}
            ,
            .expected = error.InvalidLoadStore,
        },
    };
    for (cases) |case| {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        try std.testing.expectError(case.expected, text.parseModule(alloc, &ctx, case.source));
    }
}

test "prefetch round-trips and takes a pointer" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx,
        \\func @f(%p: ptr) -> void {
        \\  entry:
        \\    prefetch.read.0 %p
        \\    prefetch.read.3 %p
        \\    prefetch.write.1 %p
        \\    ret
        \\}
    );
    try verifier.verifyModule(alloc, module);
    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "prefetch.write.1 %p") != null);
    const decoded = try binaryRoundTrip(&ctx, module);
    const decoded_text = try text.printModule(alloc, decoded);
    defer alloc.free(decoded_text);
    try std.testing.expectEqualStrings(printed, decoded_text);

    var bad_ctx = try ir.Context.init(alloc);
    defer bad_ctx.deinit();
    try std.testing.expectError(error.TypeMismatch, text.parseModule(alloc, &bad_ctx,
        \\func @f(%x: i64) -> void {
        \\  entry:
        \\    prefetch.read.3 %x
        \\    ret
        \\}
    ));
}
