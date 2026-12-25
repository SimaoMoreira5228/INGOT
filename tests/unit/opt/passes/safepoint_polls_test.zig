const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const optimize = @import("../../../../src/opt/mod.zig");
const safepoint_polls = @import("../../../../src/opt/passes/safepoint_polls.zig");
const vector_support = @import("../../vec/loop/loop_test_support.zig");

const alloc = std.testing.allocator;

fn countOp(func: *ir.Function, op: ir.Op) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            if (value.op == op) count += 1;
        }
    }
    return count;
}

fn findPoll(func: *ir.Function) ?*ir.Value {
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            if (value.op == .safepoint_poll) return value;
        }
    }
    return null;
}

fn pollIsBeforeTerminator(poll: *ir.Value) bool {
    if (poll.block == null) return false;
    return poll.next != null and poll.next.?.isTerminator();
}

fn appendFormat(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
    const line = try std.fmt.allocPrint(gpa, fmt, args);
    defer gpa.free(line);
    try buf.appendSlice(gpa, line);
}

fn buildLongSource(gpa: std.mem.Allocator, gc: bool, operations: usize) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);

    if (gc) {
        try buf.appendSlice(gpa, "gcstrategy \"toy\" {\n  poll: @ingot_gc_poll\n}\n");
        try buf.appendSlice(gpa, "func @long(%x: i64) -> i64 gc \"toy\" {\nentry:\n");
    } else {
        try buf.appendSlice(gpa, "func @long(%x: i64) -> i64 {\nentry:\n");
    }
    try buf.appendSlice(gpa, "  %v0 = sub.i64 %x, 1\n");
    var i: usize = 1;
    while (i < operations) : (i += 1) {
        try appendFormat(&buf, gpa, "  %v{d} = sub.i64 %v{d}, %x\n", .{ i, i - 1 });
    }
    try appendFormat(&buf, gpa, "  ret %v{d}\n", .{operations - 1});
    try buf.appendSlice(gpa, "}\n");
    return try buf.toOwnedSlice(gpa);
}

fn optimizeChecked(module: *ir.Module, level: u8) !void {
    try verifier.verifyModule(alloc, module);
    try optimize.optimizeModule(alloc, module, level);
    try verifier.verifyModule(alloc, module);
}

test "poll insertion adds one poll on loop back edges" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const source =
        \\gcstrategy "toy" {
        \\  poll: @ingot_gc_poll
        \\  load: @ingot_gc_load_barrier when @ingot_gc_load_barrier_active
        \\  store: @ingot_gc_store_barrier when @ingot_gc_store_barrier_active
        \\}
        \\func @loop(%n: i64) -> i64 gc "toy" {
        \\entry:
        \\  %zero = const.i64 0
        \\  br loop(%zero)
        \\loop(%i: i64):
        \\  %one = const.i64 1
        \\  %next = add.i64 %i, %one
        \\  %cond = icmp.slt.i64 %next, %n
        \\  brif %cond, loop(%next), exit(%next)
        \\exit(%v: i64):
        \\  ret %v
        \\}
        \\
    ;
    const module = try text.parseModule(alloc, &ctx, source);
    const func = module.findFunction("loop").?;
    try optimizeChecked(module, 1);

    try std.testing.expectEqual(@as(usize, 1), countOp(func, .safepoint_poll));
    const poll = findPoll(func).?;
    try std.testing.expect(pollIsBeforeTerminator(poll));
    const block = poll.block.?;
    try std.testing.expect(block.last.?.op == .brif);

    var temp_state = std.heap.ArenaAllocator.init(alloc);
    defer temp_state.deinit();
    try std.testing.expect(!try safepoint_polls.insertPolls(temp_state.allocator(), func));
    try std.testing.expectEqual(@as(usize, 1), countOp(func, .safepoint_poll));
}

test "poll insertion skips blocks that already contain a poll" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const source =
        \\gcstrategy "toy" {
        \\  poll: @ingot_gc_poll
        \\  load: @ingot_gc_load_barrier when @ingot_gc_load_barrier_active
        \\  store: @ingot_gc_store_barrier when @ingot_gc_store_barrier_active
        \\}
        \\func @loop(%n: i64) -> i64 gc "toy" {
        \\entry:
        \\  %zero = const.i64 0
        \\  br loop(%zero)
        \\loop(%i: i64):
        \\  %one = const.i64 1
        \\  safepoint.poll
        \\  %next = add.i64 %i, %one
        \\  %cond = icmp.slt.i64 %next, %n
        \\  brif %cond, loop(%next), exit(%next)
        \\exit(%v: i64):
        \\  ret %v
        \\}
        \\
    ;
    const module = try text.parseModule(alloc, &ctx, source);
    const func = module.findFunction("loop").?;
    try optimizeChecked(module, 1);
    try std.testing.expectEqual(@as(usize, 1), countOp(func, .safepoint_poll));
}

test "poll insertion handles long blocks and skips non-gc functions" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();

    const threshold_source = try buildLongSource(alloc, true, safepoint_polls.long_block_operation_threshold);
    defer alloc.free(threshold_source);
    const threshold_module = try text.parseModule(alloc, &ctx, threshold_source);
    const threshold_func = threshold_module.findFunction("long").?;
    try optimizeChecked(threshold_module, 1);
    try std.testing.expectEqual(@as(usize, 0), countOp(threshold_func, .safepoint_poll));

    const long_source = try buildLongSource(alloc, true, safepoint_polls.long_block_operation_threshold + 1);
    defer alloc.free(long_source);
    const long_module = try text.parseModule(alloc, &ctx, long_source);
    const long_func = long_module.findFunction("long").?;
    try optimizeChecked(long_module, 1);
    try std.testing.expectEqual(@as(usize, 1), countOp(long_func, .safepoint_poll));
    const poll = findPoll(long_func).?;
    try std.testing.expect(pollIsBeforeTerminator(poll));
    try std.testing.expect(poll.block.?.last.?.op == .ret);

    const plain_source = try buildLongSource(alloc, false, 100);
    defer alloc.free(plain_source);
    const plain_module = try text.parseModule(alloc, &ctx, plain_source);
    const plain_func = plain_module.findFunction("long").?;
    try optimizeChecked(plain_module, 1);
    try std.testing.expectEqual(@as(usize, 0), countOp(plain_func, .safepoint_poll));

    const source =
        \\gcstrategy "toy" {
        \\  poll: @ingot_gc_poll
        \\  load: @ingot_gc_load_barrier when @ingot_gc_load_barrier_active
        \\  store: @ingot_gc_store_barrier when @ingot_gc_store_barrier_active
        \\}
        \\func @short(%x: i64) -> i64 gc "toy" {
        \\entry:
        \\  %a = add.i64 %x, 1
        \\  ret %a
        \\}
        \\
    ;
    const module = try text.parseModule(alloc, &ctx, source);
    const short = module.findFunction("short").?;
    try optimizeChecked(module, 1);
    try std.testing.expectEqual(@as(usize, 0), countOp(short, .safepoint_poll));
}

test "poll insertion only runs at optimized levels" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const source = try buildLongSource(alloc, true, 80);
    defer alloc.free(source);
    const module = try text.parseModule(alloc, &ctx, source);
    const func = module.findFunction("long").?;
    try verifier.verifyModule(alloc, module);
    try optimize.optimizeModule(alloc, module, 0);
    try std.testing.expectEqual(@as(usize, 0), countOp(func, .safepoint_poll));
}

test "optimizer keeps pinned polls through dce and cse" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const source =
        \\gcstrategy "toy" {
        \\  poll: @ingot_gc_poll
        \\  load: @ingot_gc_load_barrier when @ingot_gc_load_barrier_active
        \\  store: @ingot_gc_store_barrier when @ingot_gc_store_barrier_active
        \\}
        \\func @pinned(%x: i64) -> i64 gc "toy" {
        \\entry:
        \\  %a = add.i64 %x, %x
        \\  safepoint.poll
        \\  safepoint.poll
        \\  %dead = mul.i64 %a, %a
        \\  ret %a
        \\}
        \\
    ;
    const module = try text.parseModule(alloc, &ctx, source);
    const func = module.findFunction("pinned").?;
    try optimizeChecked(module, 2);
    try std.testing.expectEqual(@as(usize, 2), countOp(func, .safepoint_poll));
    try std.testing.expectEqual(@as(usize, 0), countOp(func, .mul));
}

test "inliner skips gc callers and gc callees" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const source =
        \\gcstrategy "toy" {
        \\  poll: @ingot_gc_poll
        \\  load: @ingot_gc_load_barrier when @ingot_gc_load_barrier_active
        \\  store: @ingot_gc_store_barrier when @ingot_gc_store_barrier_active
        \\}
        \\func @helper(%x: i64) -> i64 {
        \\entry:
        \\  %a = add.i64 %x, 1
        \\  ret %a
        \\}
        \\func @gc_callee(%x: i64) -> i64 gc "toy" {
        \\entry:
        \\  %a = add.i64 %x, 2
        \\  ret %a
        \\}
        \\func @gc_caller(%x: i64) -> i64 gc "toy" {
        \\entry:
        \\  %r = call.i64 @helper(%x)
        \\  ret %r
        \\}
        \\func @plain_caller(%x: i64) -> i64 {
        \\entry:
        \\  %r = call.i64 @gc_callee(%x)
        \\  ret %r
        \\}
        \\
    ;
    const module = try text.parseModule(alloc, &ctx, source);
    try optimizeChecked(module, 2);
    try std.testing.expectEqual(@as(usize, 1), countOp(module.findFunction("gc_caller").?, .call));
    try std.testing.expectEqual(@as(usize, 1), countOp(module.findFunction("plain_caller").?, .call));
}

test "loop and slp vectorizers reject safepoint blocks" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const source =
        \\gcstrategy "toy" {
        \\  poll: @ingot_gc_poll
        \\  load: @ingot_gc_load_barrier when @ingot_gc_load_barrier_active
        \\  store: @ingot_gc_store_barrier when @ingot_gc_store_barrier_active
        \\}
        \\global @arr: v8xi32 = {
        \\  1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0, 4, 0, 0, 0,
        \\  5, 0, 0, 0, 6, 0, 0, 0, 7, 0, 0, 0, 8, 0, 0, 0
        \\}
        \\
        \\func @loop_safepoint(%n: i64) -> i64 gc "toy" {
        \\  entry:
        \\    %base = global.addr @arr
        \\    %zero = const.i64 0
        \\    br loop(%zero, %zero)
        \\  loop(%i: i64, %acc: i64):
        \\    %more = icmp.slt.i64 %i, %n
        \\    brif %more, body, exit(%acc)
        \\  body:
        \\    safepoint.poll
        \\    %off = shl.i64 %i, 2
        \\    %p = ptradd %base, %off
        \\    %v = load.i32 %p, align 4
        \\    %ext = sext.i64 %v
        \\    %acc1 = add.i64 %acc, %ext
        \\    %four = const.i64 4
        \\    %next = add.i64 %i, %four
        \\    br loop(%next, %acc1)
        \\  exit(%r: i64):
        \\    ret %r
        \\}
        \\
        \\func @slp_safepoint(%p: ptr, %x: i64) -> void gc "toy" {
        \\  entry:
        \\    safepoint.poll
        \\    %eight = const.i64 8
        \\    %q = ptradd %p, %eight
        \\    store.i64 %p, %x, align 8
        \\    store.i64 %q, %x, align 8
        \\    ret
        \\}
        \\
    ;
    const module = try vector_support.parseValid(&ctx, source);
    try vector_support.optimizeCheckedWithUnit(module, 3, &vector_support.test_unit);
    for (module.functions.items) |func| {
        try std.testing.expectEqual(@as(usize, 1), countOp(func, .safepoint_poll));
        for (func.values.items) |value| {
            try std.testing.expect(!value.ty.isVector());
        }
        for (func.blocks.items) |block| {
            for (block.params.items) |param| {
                try std.testing.expect(!param.ty.isVector());
            }
        }
    }
}
