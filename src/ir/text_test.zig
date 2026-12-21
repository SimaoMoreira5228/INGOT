const std = @import("std");
const ir = @import("ir.zig");
const types = @import("types.zig");
const verifier = @import("verifier.zig");
const builder_mod = @import("builder.zig");
const text = @import("text.zig");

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

const sum_source =
    \\; sum of n i64 values
    \\func @sum(%a: ptr, %n: i64) -> i64 {
    \\  block0:
    \\    %zero = const.i64 0
    \\    %has = icmp.slt.i64 %zero, %n
    \\    brif %has, loop(%zero, %zero), exit(%zero)
    \\
    \\  loop(%i: i64, %acc: i64):
    \\    %off = shl.i64 %i, 3
    \\    %p = ptradd %a, %off, inbounds
    \\    %x = load.i64 %p, align 8, class @int64
    \\    %acc2 = add.i64 %acc, %x
    \\    %i2 = add.i64 %i, 1, nsw
    \\    %more = icmp.slt.i64 %i2, %n
    \\    brif %more, loop(%i2, %acc2), exit(%acc2)
    \\
    \\  exit(%r: i64):
    \\    ret %r
    \\}
;

test "round-trip whitepaper sum example" {
    const printed = try roundTrip(sum_source);
    defer alloc.free(printed);

    try std.testing.expect(std.mem.startsWith(u8, printed, "func @sum(%a: ptr, %n: i64) -> i64 {"));
    try std.testing.expect(std.mem.indexOf(u8, printed, "load.i64 %p, align 8, class @int64") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "ptradd %a, %off, inbounds") != null);
}

const all_ops_source =
    \\module @all {
    \\  extern @ext_fn: i64
    \\  global @g: i64 = zeroinitializer
    \\  global @h: i32 = 42, align 8
    \\  const global @k: i8 = 1
    \\
    \\  func @intops(%a: i64, %b: i64) -> i64 {
    \\    entry:
    \\      %c0 = const.i64 0
    \\      %cneg = const.i64 -5
    \\      %cbig = const.i128 170141183460469231731687303715884105727
    \\      %add = add.i64 %a, %b, nsw, nuw
    \\      %sub = sub.i64 %a, %b, nsw
    \\      %mul = mul.i64 %a, %b, nuw
    \\      %ud = udiv.i64 %a, %b, exact
    \\      %sd = sdiv.i64 %a, %b, exact
    \\      %ur = urem.i64 %a, %b
    \\      %sr = srem.i64 %a, %b
    \\      %an = and.i64 %a, %b
    \\      %or = or.i64 %a, %b
    \\      %xo = xor.i64 %a, %b
    \\      %sl = shl.i64 %a, %b, nsw, nuw
    \\      %ls = lshr.i64 %a, %b, exact
    \\      %as = ashr.i64 %a, %b, exact
    \\      %t32 = trunc.i32 %a
    \\      %s64 = sext.i64 %t32
    \\      %z64 = zext.i32.i64 %t32
    \\      %cmp = icmp.sge.i64 %s64, %c0
    \\      %sel = select %cmp, %s64, %z64
    \\      %fr = freeze %sel
    \\      ret %fr
    \\  }
    \\
    \\  func @floatops(%x: f64, %y: f64) -> i1 {
    \\    entry:
    \\      %p = const.f64 1.5
    \\      %n = const.f64 0x3ff0000000000000
    \\      %f32 = const.f32 0x3fc00000
    \\      %f16 = const.f16 0x3c00
    \\      %sum = fadd.f64 %x, %y, nnan, ninf, nsz, reassoc, contract, arcp
    \\      %diff = fsub.f64 %x, %y
    \\      %neg = fneg.f64 %sum
    \\      %abs = fabs.f64 %neg
    \\      %mul = fmul.f64 %abs, %p, contract
    \\      %div = fdiv.f64 %mul, %n, arcp
    \\      %cmp = fcmp.olt.f64 %div, %y
    \\      %narrow = fptrunc.f32 %div
    \\      %wide = fpext.f64 %narrow
    \\      %toint = fptosi.i32 %wide
    \\      %touint = fptoui.i64 %wide
    \\      %fromint = sitofp.f64 %toint
    \\      %fromuint = uitofp.f64 %touint
    \\      %eq = fcmp.oeq.f64 %fromint, %fromuint
    \\      %bit = bitcast.i64 %x
    \\      ret %cmp
    \\  }
    \\
    \\  func @mem(%p: ptr, %n: i64) -> i64 {
    \\    entry:
    \\      %slot = alloca.i64, align 8
    \\      %arr = alloca.i32 %n, align 4
    \\      %null = const.null ptr
    \\      %off = const.i64 8
    \\      %q = ptradd %p, %off, inbounds
    \\      store.i64 %q, %n, align 8, volatile, class @int64, scope 2
    \\      %v = load.i64 %q, align 8, volatile, class @int64, scope 2
    \\      store.i64 %slot, %n, align 8
    \\      %a32 = load.i32 %arr, align 4
    \\      %ext = sext.i64 %a32
    \\      %total = add.i64 %v, %ext
    \\      ret %total
    \\  }
    \\
    \\  func @vec(%i1: i1, %a: v4xf32, %b: v4xf32, %m: vs4xi32, %p: ptr.address_space1, %off: i64) -> v4xf32 {
    \\    entry:
    \\      %self = select %i1, %a, %b
    \\      %frz = freeze %self
    \\      %null = const.null ptr.address_space1
    \\      %q = ptradd %p, %off
    \\      ret %frz
    \\  }
    \\
    \\  func @callee(%a: i64, %b: ptr) -> i64 {
    \\    entry:
    \\      ret %a
    \\  }
    \\
    \\  func @caller(%a: i64, %p: ptr, %fn: ptr) -> i64 {
    \\    entry:
    \\      %r = call.i64 @callee(%a, %p)
    \\      call.void @void_callee(%a)
    \\      %s = call.i64 fast @unknown_symbol(%a)
    \\      %t = call.i64 tail @callee(%a, %p)
    \\      %c = call.i64 cold @callee(%a, %p)
    \\      %pm = call.i64 preserve_most @callee(%a, %p)
    \\      %ind = call.i64 %fn(%r, %a)
    \\      ret %r
    \\  }
    \\
    \\  func fast @void_callee(%x: i64) -> void {
    \\    entry:
    \\      ret
    \\  }
    \\
    \\  func @branch(%c: i1, %n: i64) -> i64 {
    \\    entry:
    \\      brif %c, later(%n), other
    \\    later(%x: i64):
    \\      br second(%x)
    \\    second(%y: i64):
    \\      ret %y
    \\    other:
    \\      br dead
    \\    dead:
    \\      unreachable
    \\  }
    \\}
;

test "round-trip all operations and types" {
    const printed = try roundTrip(all_ops_source);
    defer alloc.free(printed);

    try std.testing.expect(std.mem.indexOf(u8, printed, "const.f64 0x3ff8000000000000") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "const.null ptr") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "const.null ptr.address_space1") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "alloca.i32 %n, align 4") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "call.void @void_callee(%a)") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "func fast @void_callee(%x: i64) -> void") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "global @h: i32 = 42, align 8") != null);
}

test "print and reparse unnamed builder module" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();

    const mod = try ctx.createModule("unnamed");
    const i64_ty = try ctx.typeInt(64);
    const void_ty = try ctx.typeVoid();
    const param_types = [_]*const types.Type{i64_ty};
    const func = try mod.createFunction("f", .c, &param_types, i64_ty);
    const entry = try func.createBlock(null);

    const one = try func.newValue(.const_int, i64_ty, &.{}, .{}, .{ .int_const = 1 });
    try func.appendInst(entry, one);
    const sum_ops = [_]*ir.Value{ func.params.items[0], one };
    const sum = try func.newValue(.add, i64_ty, &sum_ops, .{}, .none);
    try func.appendInst(entry, sum);
    const ret_ops = [_]*ir.Value{sum};
    const ret = try func.newValue(.ret, void_ty, &ret_ops, .{}, .none);
    try func.appendInst(entry, ret);
    try verifier.verifyModule(alloc, mod);

    const printed = try text.printModule(alloc, mod);
    defer alloc.free(printed);

    try std.testing.expect(std.mem.indexOf(u8, printed, "func @f(%0: i64) -> i64 {") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "block0:") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "%1 = const.i64 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "%2 = add.i64 %0, %1") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "ret %2") != null);

    const reparsed = try text.parseModule(alloc, &ctx, printed);
    try verifier.verifyModule(alloc, reparsed);
}

test "print and reparse builder module with block params" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();

    const mod = try ctx.createModule("built");
    const i64_ty = try ctx.typeInt(64);
    const param_types = [_]*const types.Type{i64_ty};
    const func = try mod.createFunction("loop_sum", .c, &param_types, i64_ty);

    var b = try builder_mod.FunctionBuilder.init(func);
    const n = try b.paramVar(0, "n");
    const acc = try b.newVar(i64_ty, "acc");
    const zero = try b.constInt(i64_ty, 0);
    try b.def(acc, zero);

    const head = try b.newBlock("head");
    const body = try b.newBlock("body");
    const done = try b.newBlock("done");
    _ = try b.br(head);

    b.at(head);
    const cond = try b.icmp(.sgt, try b.use(n), zero);
    _ = try b.brif(cond, body, done);

    b.at(body);
    const sum = try b.binary(.add, try b.use(acc), try b.use(n), .{});
    try b.def(acc, sum);
    const one = try b.constInt(i64_ty, 1);
    const next = try b.binary(.sub, try b.use(n), one, .{});
    try b.def(n, next);
    _ = try b.br(head);

    b.at(done);
    _ = try b.ret(try b.use(acc));

    try b.seal(head);
    try b.seal(body);
    try b.seal(done);
    try verifier.verifyModule(alloc, mod);

    const printed = try text.printModule(alloc, mod);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "brif %") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "head(%") != null);

    const reparsed = try text.parseModule(alloc, &ctx, printed);
    try verifier.verifyModule(alloc, reparsed);
    const printed_again = try text.printModule(alloc, reparsed);
    defer alloc.free(printed_again);
    try std.testing.expectEqualStrings(printed, printed_again);
}

test "parse accepts alternate const and edge forms" {
    const source =
        \\func @f(%a: i1, %i: i64) -> i32 {
        \\  entry:
        \\    %n = const.null
        \\    %zero = const.i64 0
        \\    %f = const.f64 2.0
        \\    br next
        \\  next:
        \\    brif %a, done(%zero), done(%zero)
        \\  done(%r: i64):
        \\    %narrow = trunc.i32 %r
        \\    ret %narrow
        \\}
    ;
    const printed = try roundTrip(source);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "const.null ptr") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "const.f64 0x4000000000000000") != null);
}

fn expectParseError(expected: anyerror, source: []const u8) !void {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    try std.testing.expectError(expected, text.parseModule(alloc, &ctx, source));
}

test "parse errors" {
    try expectParseError(error.InvalidToken, "func @f() -> void { entry: # }");
    try expectParseError(error.UnknownOp, "func @f() -> void { entry: %x = bogus.i64 }");
    try expectParseError(error.InvalidType, "func @f() -> i0 { entry: ret }");
    try expectParseError(error.InvalidType, "func @f(%a: i64) -> i64 { entry: %x = add.bogus %a, %a\n ret %x }");
    try expectParseError(error.InvalidNumber, "func @f() -> i64 { entry: %x = const.i64 nope\n ret %x }");
    try expectParseError(error.InvalidPredicate, "func @f(%a: i64) -> i1 { entry: %x = icmp.bogus.i64 %a, %a\n ret %x }");

    try expectParseError(error.InvalidFlag,
        \\func @f(%a: i64) -> i64 {
        \\  entry:
        \\    %x = add.i64 %a, %a, bogus
        \\    ret %x
        \\}
    );
    try expectParseError(error.UndefinedValue,
        \\func @f() -> i64 {
        \\  entry:
        \\    ret %missing
        \\}
    );
    try expectParseError(error.DuplicateValue,
        \\func @f(%a: i64) -> i64 {
        \\  entry:
        \\    %a = const.i64 1
        \\    ret %a
        \\}
    );
    try expectParseError(error.DuplicateBlock,
        \\func @f() -> void {
        \\  entry:
        \\    ret
        \\  entry:
        \\    ret
        \\}
    );
    try expectParseError(error.DuplicateFunction,
        \\func @f() -> void { entry: ret }
        \\func @f() -> void { entry: ret }
    );
    try expectParseError(error.DuplicateGlobal,
        \\global @g: i64
        \\global @g: i64
    );
    try expectParseError(error.TrailingTokens, "module @m { } func @f() -> void { entry: ret }");
    try expectParseError(error.MissingAssignment, "func @f() -> void { entry: const.i64 1\n ret }");
    try expectParseError(error.InvalidAssignment,
        \\func @f() -> void {
        \\  entry:
        \\    %x = ret
        \\}
    );
    try expectParseError(error.UndefinedBlock,
        \\func @f() -> void {
        \\  entry:
        \\    br nowhere
        \\}
    );
    try expectParseError(error.TypeMismatch,
        \\func @f(%p: ptr, %x: i64) -> void {
        \\  entry:
        \\    store.i32 %p, %x, align 4
        \\    ret
        \\}
    );
    try expectParseError(error.InvalidConst, "func @f() -> void { entry: %x = const.ptr\n ret }");
    try expectParseError(error.UnexpectedEof, "module @m {");
    try expectParseError(error.UnexpectedEof, "func @f() -> void {");
    try expectParseError(error.InvalidGlobal,
        \\global @g: i64 = (
    );
    try expectParseError(error.InvalidAttribute,
        \\func @f() -> void {
        \\  entry:
        \\    %p = alloca.i64, bogus 8
        \\    ret
        \\}
    );
}

test "module wrapper and empty module" {
    const empty_printed = try roundTrip("module @empty {\n}\n");
    defer alloc.free(empty_printed);
    try std.testing.expectEqualStrings("module @empty {\n}\n", empty_printed);

    const bare_printed = try roundTrip("func @f() -> void {\n entry:\n ret\n}\n");
    defer alloc.free(bare_printed);
    try std.testing.expect(std.mem.indexOf(u8, bare_printed, "module @") == null);
    try std.testing.expect(std.mem.indexOf(u8, bare_printed, "func @f() -> void {") != null);
}
