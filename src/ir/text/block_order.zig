const std = @import("std");
const ir = @import("../mod.zig");

// NOTE: the parser needs each value defined above its uses. The function's own order is kept when it
// does that already, and otherwise the blocks come in reverse postorder, which puts dominators first.
pub fn definitionsFirst(gpa: std.mem.Allocator, func: *const ir.Function) ![]*ir.Block {
    const blocks = func.blocks.items;
    if (try ordered(gpa, blocks)) return gpa.dupe(*ir.Block, blocks);

    var result: std.ArrayList(*ir.Block) = .empty;
    errdefer result.deinit(gpa);
    var seen: std.AutoHashMapUnmanaged(*ir.Block, void) = .empty;
    defer seen.deinit(gpa);
    const Visit = struct { block: *ir.Block, next: usize };
    var stack: std.ArrayList(Visit) = .empty;
    defer stack.deinit(gpa);

    const entry = func.entry orelse blocks[0];
    try seen.put(gpa, entry, {});
    try stack.append(gpa, .{ .block = entry, .next = 0 });
    while (stack.items.len > 0) {
        const top = &stack.items[stack.items.len - 1];
        const successor = successorAt(top.block, top.next) orelse {
            try result.append(gpa, top.block);
            _ = stack.pop();
            continue;
        };
        top.next += 1;
        if ((try seen.getOrPut(gpa, successor)).found_existing) continue;
        try stack.append(gpa, .{ .block = successor, .next = 0 });
    }
    std.mem.reverse(*ir.Block, result.items);
    for (blocks) |block| {
        if (!seen.contains(block)) try result.append(gpa, block);
    }
    return result.toOwnedSlice(gpa);
}

fn successorAt(block: *ir.Block, index: usize) ?*ir.Block {
    const term = block.last orelse return null;
    var edges = term.edges();
    var count: usize = 0;
    while (edges.next()) |edge| : (count += 1) {
        if (count == index) return edge.block;
    }
    return null;
}

fn ordered(gpa: std.mem.Allocator, blocks: []const *ir.Block) !bool {
    var defined: std.AutoHashMapUnmanaged(*ir.Value, void) = .empty;
    defer defined.deinit(gpa);
    for (blocks) |block| {
        for (block.params.items) |param| {
            try defined.put(gpa, param, {});
        }
        var current = block.first;
        while (current) |value| : (current = value.next) {
            for (value.operands) |operand| {
                if (operand.block != null and !defined.contains(operand)) return false;
            }
            var edges = value.edges();
            while (edges.next()) |edge| {
                for (edge.args) |arg| {
                    const passed = arg orelse continue;
                    if (passed.block != null and !defined.contains(passed)) return false;
                }
            }
            try defined.put(gpa, value, {});
        }
    }
    return true;
}
