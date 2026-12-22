const std = @import("std");
const ir = @import("../../../src/ir/ir.zig");
const text = @import("../../../src/ir/text.zig");
const binary = @import("../../../src/ir/binary.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const interp = @import("../../../src/interp/interp.zig");
const builder_mod = @import("../../../src/ir/builder.zig");

const alloc = std.testing.allocator;
const FunctionBuilder = builder_mod.FunctionBuilder;

const gc_source =
    \\func @f(%x: ref, %n: i64) -> i64 gc "toy" {
    \\  entry:
    \\    safepoint.poll
    \\    %a = add.i64 %n, 1
    \\    ret %a
    \\}
    \\
;

test "gc strategy text, binary version 7, and safepoint poll round-trip" {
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
    try std.testing.expectEqual(@as(u8, 7), bytes[4]);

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
