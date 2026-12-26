const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const summary = @import("../../../src/summary/mod.zig");

const alloc = std.testing.allocator;

const module_source =
    \\func @pure(%x: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 1
    \\  ret %a
    \\}
    \\func @reader(%p: ptr) -> i64 {
    \\entry:
    \\  %v = load.i64 %p, align 8
    \\  ret %v
    \\}
    \\func @writer(%p: ptr) -> void {
    \\entry:
    \\  %one = const.i64 1
    \\  store.i64 %p, %one, align 8
    \\  ret
    \\}
    \\func @caller(%p: ptr) -> i64 {
    \\entry:
    \\  %v = call.i64 @reader(%p)
    \\  ret %v
    \\}
    \\func @trap(%x: i64) -> i64 {
    \\entry:
    \\  %r = sdiv.i64 %x, %x
    \\  ret %r
    \\}
    \\func @external(%p: ptr) -> i64 {
    \\entry:
    \\  %v = call.i64 @unknown_external(%p)
    \\  ret %v
    \\}
    \\func @indirect(%fn: ptr, %x: i64) -> i64 {
    \\entry:
    \\  %v = call.i64 %fn(%x)
    \\  ret %v
    \\}
    \\func @a(%p: ptr, %x: i64) -> i64 {
    \\entry:
    \\  %r = call.i64 @b(%p, %x)
    \\  ret %r
    \\}
    \\func @b(%p: ptr, %x: i64) -> i64 {
    \\entry:
    \\  %v = load.i64 %p, align 8
    \\  %r = call.i64 @a(%p, %x)
    \\  ret %r
    \\}
    \\func @target(%x: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 1
    \\  ret %a
    \\}
    \\global @table: i64 = 0, reloc(0, @target)
    \\
;

test "summaries capture side effects, recursion and address escape" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, module_source);
    try verifier.verifyModule(alloc, module);

    var index = try summary.Index.build(alloc, &.{module});
    defer index.deinit();

    const pure = index.find(module.findFunction("pure").?).?;
    try std.testing.expect(pure.effects.isPure());
    try std.testing.expect(pure.effects.may_return);
    try std.testing.expectEqual(@as(u32, 3), pure.instructions);

    const reader = index.find(module.findFunction("reader").?).?;
    try std.testing.expect(reader.effects.reads_memory);
    try std.testing.expect(!reader.effects.writes_memory);
    try std.testing.expect(!reader.effects.isPure());

    const caller = index.find(module.findFunction("caller").?).?;
    try std.testing.expect(caller.effects.reads_memory);
    try std.testing.expectEqual(@as(usize, 1), caller.direct_callees.len);
    try std.testing.expectEqualStrings("reader", caller.direct_callees[0].name);

    const writer = index.find(module.findFunction("writer").?).?;
    try std.testing.expect(writer.effects.writes_memory);
    try std.testing.expect(!writer.effects.reads_memory);

    const trap = index.find(module.findFunction("trap").?).?;
    try std.testing.expect(trap.effects.may_trap);

    const external = index.find(module.findFunction("external").?).?;
    try std.testing.expect(external.effects.unknown_call);
    try std.testing.expect(external.effects.reads_memory and external.effects.writes_memory);
    try std.testing.expectEqual(@as(u32, 1), external.unresolved_calls);

    const indirect = index.find(module.findFunction("indirect").?).?;
    try std.testing.expect(indirect.effects.unknown_call);
    try std.testing.expectEqual(@as(u32, 1), indirect.unresolved_calls);

    const first = index.find(module.findFunction("a").?).?;
    const second = index.find(module.findFunction("b").?).?;
    try std.testing.expectEqual(first.scc, second.scc);
    try std.testing.expect(first.effects.reads_memory);
    try std.testing.expect(second.effects.reads_memory);
    try std.testing.expect(first.effects.may_return);

    const target = index.find(module.findFunction("target").?).?;
    try std.testing.expect(target.address_taken);
    try std.testing.expect(pure.effects.isPure());
}

test "summaries resolve symbols across modules and treat ambiguous or bodyless symbols as unknown" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const caller_module = try text.parseModule(alloc, &ctx,
        \\func @cross(%p: ptr) -> i64 {
        \\entry:
        \\  %v = call.i64 @shared_leaf(%p)
        \\  ret %v
        \\}
        \\
    );
    const leaf_module = try text.parseModule(alloc, &ctx,
        \\func @shared_leaf(%p: ptr) -> i64 {
        \\entry:
        \\  %v = load.i64 %p, align 8
        \\  ret %v
        \\}
        \\
    );
    const duplicate_module = try text.parseModule(alloc, &ctx,
        \\func @shared_leaf(%p: ptr) -> i64 {
        \\entry:
        \\  %v = const.i64 7
        \\  ret %v
        \\}
        \\
    );
    try verifier.verifyModule(alloc, caller_module);
    try verifier.verifyModule(alloc, leaf_module);
    try verifier.verifyModule(alloc, duplicate_module);

    {
        var index = try summary.Index.build(alloc, &.{ caller_module, leaf_module });
        defer index.deinit();
        const cross = index.find(caller_module.findFunction("cross").?).?;
        try std.testing.expect(!cross.effects.unknown_call);
        try std.testing.expect(cross.effects.reads_memory);
        try std.testing.expectEqual(@as(usize, 1), cross.direct_callees.len);
        try std.testing.expectEqualStrings("shared_leaf", cross.direct_callees[0].name);
        const leaf = index.findSymbol("shared_leaf").?;
        try std.testing.expect(leaf.effects.reads_memory);
    }
    {
        var index = try summary.Index.build(alloc, &.{ caller_module, leaf_module, duplicate_module });
        defer index.deinit();
        const cross = index.find(caller_module.findFunction("cross").?).?;
        try std.testing.expect(cross.effects.unknown_call);
        try std.testing.expectEqual(@as(usize, 0), cross.direct_callees.len);
        try std.testing.expect(index.findSymbol("shared_leaf") == null);
    }
    {
        const bodyless_module = try ctx.createModule("bodyless");
        const i64_ty = try ctx.typeInt(64);
        const bodyless = try bodyless_module.createFunction("bodyless", .c, &.{}, i64_ty);
        var index = try summary.Index.build(alloc, &.{bodyless_module});
        defer index.deinit();
        const entry = index.find(bodyless).?;
        try std.testing.expect(entry.bodyless);
        try std.testing.expect(entry.effects.unknown_call);
        try std.testing.expect(entry.effects.may_return);
    }
}
