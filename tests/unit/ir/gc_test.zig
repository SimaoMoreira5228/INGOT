const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const binary = @import("../../../src/ir/binary/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const interp = @import("../../../src/interp/mod.zig");
const builder_mod = @import("../../../src/ir/builder.zig");

const alloc = std.testing.allocator;
const FunctionBuilder = builder_mod.FunctionBuilder;

const gc_source =
    \\gcstrategy "toy" {
    \\  poll: @ingot_gc_poll
    \\  load: @ingot_gc_load_barrier when @ingot_gc_load_barrier_active
    \\  store: @ingot_gc_store_barrier when @ingot_gc_store_barrier_active
    \\}
    \\func @f(%x: ref, %n: i64) -> i64 gc "toy" {
    \\  entry:
    \\    safepoint.poll
    \\    %a = add.i64 %n, 1
    \\    ret %a
    \\}
    \\
;

test "gc strategy text, binary version 24, and safepoint poll round-trip" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();

    const module = try text.parseModule(alloc, &ctx, gc_source);
    const func = module.findFunction("f").?;
    try std.testing.expectEqualStrings("toy", func.gc_strategy.?);
    try std.testing.expect(!ir.Op.safepoint_poll.isPure());
    try std.testing.expect(!ir.Op.safepoint_poll.isTerminator());

    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "func @f(%x: ref, %n: i64) -> i64 gc \"toy\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "safepoint.poll") != null);

    const bytes = try binary.encodeModule(alloc, module);
    defer alloc.free(bytes);
    try std.testing.expectEqual(@as(u8, 24), bytes[4]);

    const decoded = try binary.decodeModule(alloc, &ctx, bytes);
    try verifier.verifyModule(alloc, decoded);
    const decoded_func = decoded.findFunction("f").?;
    try std.testing.expectEqualStrings("toy", decoded_func.gc_strategy.?);

    const decoded_text = try text.printModule(alloc, decoded);
    defer alloc.free(decoded_text);
    try std.testing.expectEqualStrings(printed, decoded_text);

    const reencoded = try binary.encodeModule(alloc, decoded);
    defer alloc.free(reencoded);
    try std.testing.expectEqualSlices(u8, bytes, reencoded);
}

test "safepoint poll is a no-op in the interpreter" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, gc_source);
    const f64_ty = try ctx.typeInt(64);

    const result = try interp.evalFunction(alloc, module.findFunction("f").?, &.{
        .{ .ty = try ctx.typeRef(), .bits = 0 },
        .{ .ty = f64_ty, .bits = 41 },
    });
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(u128, 42), result.bits);
}

test "safepoint poll verifier requires a gc strategy and a void result" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();

    try std.testing.expectError(
        error.InvalidSafepoint,
        text.parseModule(alloc, &ctx,
            \\func @plain() -> void {
            \\  entry:
            \\    safepoint.poll
            \\    ret
            \\}
            \\
        ),
    );
    try std.testing.expectError(
        error.InvalidAssignment,
        text.parseModule(alloc, &ctx,
            \\gcstrategy "toy" {
            \\  poll: @ingot_gc_poll
            \\  load: @ingot_gc_load_barrier when @ingot_gc_load_barrier_active
            \\  store: @ingot_gc_store_barrier when @ingot_gc_store_barrier_active
            \\}
            \\func @bad() -> i64 gc "toy" {
            \\  entry:
            \\    %p = safepoint.poll
            \\    %z = const.i64 0
            \\    ret %z
            \\}
            \\
        ),
    );
    try std.testing.expectError(
        error.InvalidAttribute,
        text.parseModule(alloc, &ctx,
            \\func @empty() -> void gc "" {
            \\  entry:
            \\    ret
            \\}
            \\
        ),
    );
}

test "builder safepoint poll and default gc strategy" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try ctx.createModule("gc_builder");
    _ = try module.addGcStrategy(.{ .name = "toy", .poll = "toy_poll" });
    const i64_ty = try ctx.typeInt(64);
    const func = try module.createFunction("f", .c, &.{i64_ty}, i64_ty);
    try std.testing.expect(func.gc_strategy == null);

    func.gc_strategy = try ctx.alloc.dupe(u8, "toy");
    var fb = try FunctionBuilder.init(func);
    const x = try fb.paramVar(0, "x");
    _ = try fb.safepointPoll();
    _ = try fb.ret(try fb.use(x));
    try verifier.verifyModule(alloc, module);
}

test "verifier rejects non-void safepoint poll" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try ctx.createModule("bad_poll");
    _ = try module.addGcStrategy(.{ .name = "toy", .poll = "toy_poll" });
    const void_ty = try ctx.typeVoid();
    const i64_ty = try ctx.typeInt(64);
    const func = try module.createFunction("bad", .c, &.{}, void_ty);
    func.gc_strategy = try ctx.alloc.dupe(u8, "toy");
    const entry = try func.createBlock("entry");
    const poll = try func.newValue(.safepoint_poll, i64_ty, &.{}, .{}, .none);
    try func.appendInst(entry, poll);
    const ret = try func.newValue(.ret, void_ty, &.{}, .{}, .none);
    try func.appendInst(entry, ret);
    try std.testing.expectError(error.TypeMismatch, verifier.verifyModule(alloc, module));
}

const barrier_source =
    \\gcstrategy "toy" {
    \\  poll: @ingot_gc_poll
    \\  load: @ingot_gc_load_barrier when @ingot_gc_load_barrier_active
    \\  store: @ingot_gc_store_barrier when @ingot_gc_store_barrier_active
    \\}
    \\global @slot: i64 = 0
    \\func @roundtrip(%p: ref) -> ref gc "toy" {
    \\entry:
    \\  %slot = global.addr @slot
    \\  gc.store_ref %slot, %p
    \\  %loaded = gc.load_ref %slot
    \\  %four = const.i64 4
    \\  %derived = ref.derive %loaded, %four
    \\  ret %derived
    \\}
    \\
;

test "ref derive and gc barrier ops text and binary round-trip" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, barrier_source);
    try verifier.verifyModule(alloc, module);

    const func = module.findFunction("roundtrip").?;
    var saw_derive = false;
    var saw_load = false;
    var saw_store = false;
    for (func.values.items) |value| {
        if (value.op == .ref_derive) saw_derive = true;
        if (value.op == .gc_load_ref) saw_load = true;
        if (value.op == .gc_store_ref) saw_store = true;
    }
    try std.testing.expect(saw_derive and saw_load and saw_store);
    try std.testing.expect(ir.Op.ref_derive.isPure());
    try std.testing.expect(!ir.Op.gc_load_ref.isPure());
    try std.testing.expect(!ir.Op.gc_store_ref.isPure());

    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "gc.store_ref %") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "gc.load_ref %") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "ref.derive %") != null);

    const bytes = try binary.encodeModule(alloc, module);
    defer alloc.free(bytes);
    try std.testing.expectEqual(@as(u8, 24), bytes[4]);

    const decoded = try binary.decodeModule(alloc, &ctx, bytes);
    try verifier.verifyModule(alloc, decoded);
    const decoded_text = try text.printModule(alloc, decoded);
    defer alloc.free(decoded_text);
    try std.testing.expectEqualStrings(printed, decoded_text);

    const reencoded = try binary.encodeModule(alloc, decoded);
    defer alloc.free(reencoded);
    try std.testing.expectEqualSlices(u8, bytes, reencoded);
}

test "gc barriers and ref derive execute in the interpreter" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, barrier_source);
    const result = try interp.evalFunction(alloc, module.findFunction("roundtrip").?, &.{
        .{ .ty = try ctx.typeRef(), .bits = 0x1000 },
    });
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(u128, 0x1004), result.bits);
}

test "gc barrier verifier rejects non-gc functions and wrong operand types" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();

    try std.testing.expectError(
        error.InvalidBarrier,
        text.parseModule(alloc, &ctx,
            \\func @plain(%p: ptr) -> ref {
            \\entry:
            \\  %r = gc.load_ref %p
            \\  ret %r
            \\}
            \\
        ),
    );
    try std.testing.expectError(
        error.InvalidBarrier,
        text.parseModule(alloc, &ctx,
            \\gcstrategy "toy" {
            \\  poll: @ingot_gc_poll
            \\  load: @ingot_gc_load_barrier when @ingot_gc_load_barrier_active
            \\  store: @ingot_gc_store_barrier when @ingot_gc_store_barrier_active
            \\}
            \\func @bad(%p: ptr, %x: i64) -> void gc "toy" {
            \\entry:
            \\  gc.store_ref %p, %x
            \\  ret
            \\}
            \\
        ),
    );
    try std.testing.expectError(
        error.TypeMismatch,
        text.parseModule(alloc, &ctx,
            \\func @bad_derive(%p: ptr) -> ptr {
            \\entry:
            \\  %off = const.i64 4
            \\  %d = ref.derive %p, %off
            \\  ret %d
            \\}
            \\
        ),
    );
    try std.testing.expectError(
        error.TypeMismatch,
        text.parseModule(alloc, &ctx,
            \\func @bad_derive_offset(%p: ref, %off: f64) -> ref {
            \\entry:
            \\  %d = ref.derive %p, %off
            \\  ret %d
            \\}
            \\
        ),
    );
}

test "builder emits gc barriers and ref derive" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try ctx.createModule("gc_ops_builder");
    _ = try module.addGcStrategy(.{ .name = "toy", .poll = "toy_poll" });
    const glob = try module.createGlobal("slot", try ctx.typeInt(64), false);
    const ref_ty = try ctx.typeRef();
    const i64_ty = try ctx.typeInt(64);
    const func = try module.createFunction("roundtrip", .c, &.{ref_ty}, ref_ty);
    func.gc_strategy = try ctx.alloc.dupe(u8, "toy");
    var fb = try FunctionBuilder.init(func);
    const p = try fb.paramVar(0, "p");
    const slot = try fb.globalAddr(glob);
    _ = try fb.gcStoreRef(slot, try fb.use(p));
    const loaded = try fb.gcLoadRef(slot);
    const four = try fb.constInt(i64_ty, 4);
    const derived = try fb.refDerive(loaded, four);
    _ = try fb.ret(derived);
    try verifier.verifyModule(alloc, module);
}

test "gc strategy hooks are optional and name their own symbols" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const source =
        \\gcstrategy "moving" {
        \\  load: @vm_forward when @vm_relocating
        \\}
        \\func @f(%p: ptr, %r: ref) -> ref gc "moving" {
        \\entry:
        \\  gc.store_ref %p, %r
        \\  %v = gc.load_ref %p
        \\  ret %v
        \\}
    ;
    const module = try text.parseModule(alloc, &ctx, source);
    const strategy = module.findGcStrategy("moving") orelse return error.TestUnexpectedResult;
    try std.testing.expect(strategy.poll == null);
    try std.testing.expect(strategy.store == null);

    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "load: @vm_forward when @vm_relocating") != null);

    try std.testing.expectError(
        error.UndefinedGcStrategy,
        text.parseModule(alloc, &ctx,
            \\func @undeclared() -> void gc "missing" {
            \\entry:
            \\  ret
            \\}
        ),
    );
}
