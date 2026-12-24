const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const dominators = @import("../../../src/analysis/dominators.zig");

const alloc = std.testing.allocator;
const Dominators = dominators.Dominators;

const source =
    \\func @diamond(%c: i1) -> i64 {
    \\entry:
    \\  brif %c, then, else
    \\then:
    \\  br join
    \\else:
    \\  br join
    \\join:
    \\  %z = const.i64 0
    \\  ret %z
    \\}
    \\func @loop(%n: i64) -> i64 {
    \\entry:
    \\  br loop
    \\loop:
    \\  %z = const.i64 0
    \\  %c = icmp.sgt.i64 %n, %z
    \\  brif %c, body, exit
    \\body:
    \\  br loop
    \\exit:
    \\  ret %n
    \\}
    \\func @nested(%c: i1) -> i64 {
    \\entry:
    \\  brif %c, a, b
    \\a:
    \\  br c
    \\b:
    \\  br c
    \\c:
    \\  brif %c, d, e
    \\d:
    \\  br join
    \\e:
    \\  br join
    \\join:
    \\  %z = const.i64 0
    \\  ret %z
    \\}
    \\func @unreachable(%x: i64) -> i64 {
    \\entry:
    \\  ret %x
    \\dead:
    \\  ret %x
    \\}
;

fn parse(ctx: *ir.Context) !*ir.Module {
    return text.parseModule(alloc, ctx, source);
}

test "dominators diamond loop nested and unreachable" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parse(&ctx);

    const diamond = module.findFunction("diamond").?;
    var dom = try Dominators.compute(alloc, diamond);
    defer dom.deinit();
    const entry = diamond.entry.?;
    const then_block = diamond.findBlock("then").?;
    const else_block = diamond.findBlock("else").?;
    const join = diamond.findBlock("join").?;
    try std.testing.expectEqual(entry.id, dom.idom[entry.id]);
    try std.testing.expectEqual(entry.id, dom.idom[then_block.id]);
    try std.testing.expectEqual(entry.id, dom.idom[else_block.id]);
    try std.testing.expectEqual(entry.id, dom.idom[join.id]);
    try std.testing.expectEqual(@as(usize, 4), dom.order.len);
    try std.testing.expectEqual(entry.id, dom.order[0]);
    try std.testing.expect(dom.dominates(entry, join));
    try std.testing.expect(dom.dominates(entry, then_block));
    try std.testing.expect(dom.dominates(then_block, then_block));
    try std.testing.expect(!dom.dominates(then_block, join));
    try std.testing.expect(!dom.dominates(else_block, then_block));
    try std.testing.expect(dom.dominates(join, join));

    const loop = module.findFunction("loop").?;
    var loop_dom = try Dominators.compute(alloc, loop);
    defer loop_dom.deinit();
    const loop_entry = loop.entry.?;
    const loop_block = loop.findBlock("loop").?;
    const body = loop.findBlock("body").?;
    const exit = loop.findBlock("exit").?;
    try std.testing.expectEqual(loop_entry.id, loop_dom.idom[loop_block.id]);
    try std.testing.expectEqual(loop_block.id, loop_dom.idom[body.id]);
    try std.testing.expectEqual(loop_block.id, loop_dom.idom[exit.id]);
    try std.testing.expect(loop_dom.dominates(loop_block, body));
    try std.testing.expect(loop_dom.dominates(loop_block, exit));
    try std.testing.expect(loop_dom.dominates(loop_entry, exit));
    try std.testing.expect(!loop_dom.dominates(body, loop_block));
    try std.testing.expect(!loop_dom.dominates(exit, loop_block));

    const nested = module.findFunction("nested").?;
    var nested_dom = try Dominators.compute(alloc, nested);
    defer nested_dom.deinit();
    const nested_entry = nested.entry.?;
    const a = nested.findBlock("a").?;
    const b = nested.findBlock("b").?;
    const c = nested.findBlock("c").?;
    const d = nested.findBlock("d").?;
    const e = nested.findBlock("e").?;
    const nested_join = nested.findBlock("join").?;
    try std.testing.expectEqual(nested_entry.id, nested_dom.idom[c.id]);
    try std.testing.expectEqual(c.id, nested_dom.idom[d.id]);
    try std.testing.expectEqual(c.id, nested_dom.idom[e.id]);
    try std.testing.expectEqual(c.id, nested_dom.idom[nested_join.id]);
    try std.testing.expect(nested_dom.dominates(c, nested_join));
    try std.testing.expect(!nested_dom.dominates(a, nested_join));
    try std.testing.expect(!nested_dom.dominates(b, nested_join));
    try std.testing.expect(nested_dom.dominates(a, a));

    const unreachable_fn = module.findFunction("unreachable").?;
    var unreachable_dom = try Dominators.compute(alloc, unreachable_fn);
    defer unreachable_dom.deinit();
    const dead = unreachable_fn.findBlock("dead").?;
    try std.testing.expectEqual(Dominators.none, unreachable_dom.idom[dead.id]);
    try std.testing.expect(!unreachable_dom.isReachable(dead));
    try std.testing.expect(!unreachable_dom.dominates(dead, dead));
    try std.testing.expect(!unreachable_dom.dominates(unreachable_fn.entry.?, dead));
    try std.testing.expectEqual(@as(usize, 1), unreachable_dom.order.len);
}
