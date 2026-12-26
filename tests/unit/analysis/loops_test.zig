const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const loops_mod = @import("../../../src/analysis/loops.zig");
const dominators = @import("../../../src/analysis/dominators.zig");

const alloc = std.testing.allocator;
const Loops = loops_mod.Loops;

const source =
    \\func @single(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.sgt.i64 %n, %z
    \\  brif %c, header, exit
    \\header:
    \\  %more = icmp.sgt.i64 %n, %z
    \\  brif %more, body, exit
    \\body:
    \\  br header
    \\exit:
    \\  ret %n
    \\}
    \\func @nested(%c: i1) -> i64 {
    \\entry:
    \\  br outer
    \\outer:
    \\  brif %c, inner, outer_exit
    \\inner:
    \\  brif %c, inner_body, inner_exit
    \\inner_body:
    \\  br inner
    \\inner_exit:
    \\  br outer
    \\outer_exit:
    \\  %z = const.i64 0
    \\  ret %z
    \\}
    \\func @multiple(%c: i1) -> i64 {
    \\entry:
    \\  brif %c, h1, h2
    \\h1:
    \\  brif %c, b1, join
    \\b1:
    \\  br h1
    \\h2:
    \\  brif %c, b2, join
    \\b2:
    \\  br h2
    \\join:
    \\  %z = const.i64 0
    \\  ret %z
    \\}
    \\func @self_loop(%c: i1) -> i64 {
    \\entry:
    \\  brif %c, loop, exit
    \\loop:
    \\  brif %c, loop, exit
    \\exit:
    \\  %z = const.i64 0
    \\  ret %z
    \\}
    \\func @diamond(%c: i1) -> i64 {
    \\entry:
    \\  brif %c, a, b
    \\a:
    \\  br join
    \\b:
    \\  br join
    \\join:
    \\  %z = const.i64 0
    \\  ret %z
    \\}
    \\func @diamond_loop(%c: i1) -> i64 {
    \\entry:
    \\  brif %c, a, b
    \\a:
    \\  br join
    \\b:
    \\  br join
    \\join:
    \\  brif %c, head, exit
    \\head:
    \\  brif %c, body, exit
    \\body:
    \\  br head
    \\exit:
    \\  %z = const.i64 0
    \\  ret %z
    \\}
    \\func @dead_loop(%x: i64) -> i64 {
    \\entry:
    \\  ret %x
    \\dead:
    \\  br dead
    \\}
    \\func @irreducible(%c: i1) -> i64 {
    \\entry:
    \\  brif %c, a, b
    \\a:
    \\  brif %c, b, exit
    \\b:
    \\  brif %c, a, exit
    \\exit:
    \\  %z = const.i64 0
    \\  ret %z
    \\}
;

fn parse(ctx: *ir.Context) !*ir.Module {
    return text.parseModule(alloc, ctx, source);
}

fn findLoop(loops: *const Loops, header_id: u32) ?u32 {
    for (loops.loops, 0..) |loop, index| {
        if (loop.header_id == header_id) return @intCast(index);
    }
    return null;
}

test "loop analysis reuses dominators without changing results" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parse(&ctx);
    for (module.functions.items) |func| {
        var dom = try dominators.Dominators.compute(alloc, func);
        defer dom.deinit();
        var independent = try Loops.compute(alloc, func);
        defer independent.deinit();
        var reused = try Loops.computeWithDominators(alloc, func, &dom);
        defer reused.deinit();

        try std.testing.expectEqual(independent.loops.len, reused.loops.len);
        try std.testing.expectEqualSlices(?u32, independent.block_loop, reused.block_loop);
        for (independent.loops, reused.loops) |expected, actual| {
            try std.testing.expectEqual(expected.header_id, actual.header_id);
            try std.testing.expectEqual(expected.parent, actual.parent);
            try std.testing.expectEqual(expected.depth, actual.depth);
            try std.testing.expectEqualSlices(u32, expected.blocks, actual.blocks);
        }
    }
}

test "loop analysis finds a natural loop" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parse(&ctx);
    const func = module.findFunction("single").?;

    var loops = try Loops.compute(alloc, func);
    defer loops.deinit();

    try std.testing.expectEqual(@as(usize, 1), loops.loops.len);
    const header = func.findBlock("header").?;
    const body = func.findBlock("body").?;
    const entry = func.entry.?;
    const exit = func.findBlock("exit").?;
    const index = findLoop(&loops, header.id).?;
    const loop = loops.loops[index];

    try std.testing.expectEqual(header.id, loop.header_id);
    try std.testing.expectEqual(@as(usize, 2), loop.blocks.len);
    try std.testing.expect(loops_mod.contains(&loop, header.id));
    try std.testing.expect(loops_mod.contains(&loop, body.id));
    try std.testing.expect(!loops_mod.contains(&loop, entry.id));
    try std.testing.expect(!loops_mod.contains(&loop, exit.id));
    try std.testing.expectEqual(@as(?u32, null), loop.parent);
    try std.testing.expectEqual(@as(u32, 0), loop.depth);
    try std.testing.expectEqual(@as(?u32, index), loops.blockLoop(header.id));
    try std.testing.expectEqual(@as(?u32, index), loops.blockLoop(body.id));
    try std.testing.expectEqual(@as(?u32, null), loops.blockLoop(entry.id));
}

test "loop analysis computes nested loop nesting" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parse(&ctx);
    const func = module.findFunction("nested").?;

    var loops = try Loops.compute(alloc, func);
    defer loops.deinit();

    try std.testing.expectEqual(@as(usize, 2), loops.loops.len);
    const outer_block = func.findBlock("outer").?;
    const inner_block = func.findBlock("inner").?;
    const inner_body = func.findBlock("inner_body").?;
    const outer_index = findLoop(&loops, outer_block.id).?;
    const inner_index = findLoop(&loops, inner_block.id).?;
    const outer_loop = loops.loops[outer_index];
    const inner_loop = loops.loops[inner_index];

    try std.testing.expectEqual(@as(u32, 0), outer_loop.depth);
    try std.testing.expectEqual(@as(?u32, null), outer_loop.parent);
    try std.testing.expectEqual(@as(u32, 1), inner_loop.depth);
    try std.testing.expectEqual(@as(?u32, outer_index), inner_loop.parent);
    try std.testing.expectEqual(@as(usize, 4), outer_loop.blocks.len);
    try std.testing.expectEqual(@as(usize, 2), inner_loop.blocks.len);
    try std.testing.expect(loops_mod.contains(&outer_loop, inner_block.id));
    try std.testing.expect(loops_mod.contains(&outer_loop, inner_body.id));
    try std.testing.expect(!loops_mod.contains(&inner_loop, outer_block.id));
    try std.testing.expectEqual(@as(?u32, outer_index), loops.blockLoop(func.findBlock("inner_exit").?.id));
    try std.testing.expectEqual(@as(?u32, inner_index), loops.blockLoop(inner_body.id));
}

test "loop analysis separates disjoint and self loops" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parse(&ctx);

    const multiple = module.findFunction("multiple").?;
    var multiple_loops = try Loops.compute(alloc, multiple);
    defer multiple_loops.deinit();

    try std.testing.expectEqual(@as(usize, 2), multiple_loops.loops.len);
    const index1 = findLoop(&multiple_loops, multiple.findBlock("h1").?.id).?;
    const index2 = findLoop(&multiple_loops, multiple.findBlock("h2").?.id).?;
    try std.testing.expect(index1 != index2);
    try std.testing.expectEqual(@as(?u32, null), multiple_loops.loops[index1].parent);
    try std.testing.expectEqual(@as(?u32, null), multiple_loops.loops[index2].parent);
    try std.testing.expectEqual(@as(u32, 0), multiple_loops.loops[index1].depth);
    try std.testing.expectEqual(@as(u32, 0), multiple_loops.loops[index2].depth);
    try std.testing.expectEqual(@as(?u32, index1), multiple_loops.blockLoop(multiple.findBlock("b1").?.id));
    try std.testing.expectEqual(@as(?u32, index2), multiple_loops.blockLoop(multiple.findBlock("b2").?.id));
    try std.testing.expectEqual(@as(?u32, null), multiple_loops.blockLoop(multiple.findBlock("join").?.id));

    const self_func = module.findFunction("self_loop").?;
    var self_loops = try Loops.compute(alloc, self_func);
    defer self_loops.deinit();

    try std.testing.expectEqual(@as(usize, 1), self_loops.loops.len);
    const self_index = findLoop(&self_loops, self_func.findBlock("loop").?.id).?;
    try std.testing.expectEqual(@as(usize, 1), self_loops.loops[self_index].blocks.len);
    try std.testing.expect(loops_mod.contains(&self_loops.loops[self_index], self_func.findBlock("loop").?.id));
}

test "loop analysis reports no loops for acyclic and irreducible functions" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parse(&ctx);

    const diamond = module.findFunction("diamond").?;
    var diamond_loops = try Loops.compute(alloc, diamond);
    defer diamond_loops.deinit();
    try std.testing.expectEqual(@as(usize, 0), diamond_loops.loops.len);
    try std.testing.expectEqual(@as(?u32, null), diamond_loops.blockLoop(diamond.findBlock("join").?.id));

    const diamond_loop = module.findFunction("diamond_loop").?;
    var diamond_loop_loops = try Loops.compute(alloc, diamond_loop);
    defer diamond_loop_loops.deinit();
    try std.testing.expectEqual(@as(usize, 1), diamond_loop_loops.loops.len);
    const loop_index = findLoop(&diamond_loop_loops, diamond_loop.findBlock("head").?.id).?;
    try std.testing.expect(loops_mod.contains(&diamond_loop_loops.loops[loop_index], diamond_loop.findBlock("body").?.id));
    try std.testing.expect(!loops_mod.contains(&diamond_loop_loops.loops[loop_index], diamond_loop.findBlock("join").?.id));

    const self_dead = module.findFunction("dead_loop").?;
    var dead_loops = try Loops.compute(alloc, self_dead);
    defer dead_loops.deinit();
    try std.testing.expectEqual(@as(usize, 0), dead_loops.loops.len);
    try std.testing.expectEqual(@as(?u32, null), dead_loops.blockLoop(self_dead.findBlock("dead").?.id));

    const irreducible = module.findFunction("irreducible").?;
    var irreducible_loops = try Loops.compute(alloc, irreducible);
    defer irreducible_loops.deinit();
    try std.testing.expectEqual(@as(usize, 0), irreducible_loops.loops.len);
}
