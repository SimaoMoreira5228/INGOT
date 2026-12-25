const std = @import("std");
const ir = @import("mod.zig");

// NOTE: each value comes above its uses, as the text parser and wide integer lowering need. The order is kept
// when it does that already, and otherwise the blocks come in reverse postorder, which puts dominators first.
pub fn definitionsFirst(gpa: std.mem.Allocator, func: *const ir.Function) ![]*ir.Block {
    const blocks = func.blocks.items;
    if (try ordered(gpa, blocks)) return gpa.dupe(*ir.Block, blocks);

    var walk = Walk{ .gpa = gpa };
    defer walk.deinit();
    errdefer walk.result.deinit(gpa);

    try walk.from(func.entry orelse blocks[0]);
    // NOTE: dead code has an order of its own, starting at the blocks nothing jumps to.
    for (blocks) |block| {
        if (block.preds.items.len == 0) try walk.from(block);
    }
    for (blocks) |block| {
        try walk.from(block);
    }
    return walk.result.toOwnedSlice(gpa);
}

const Walk = struct {
    gpa: std.mem.Allocator,
    result: std.ArrayList(*ir.Block) = .empty,
    seen: std.AutoHashMapUnmanaged(*ir.Block, void) = .empty,
    stack: std.ArrayList(Visit) = .empty,

    const Visit = struct { block: *ir.Block, next: usize };

    fn deinit(self: *Walk) void {
        self.seen.deinit(self.gpa);
        self.stack.deinit(self.gpa);
    }

    // NOTE: appends what is newly reachable from `root` in reverse postorder.
    fn from(self: *Walk, root: *ir.Block) !void {
        if ((try self.seen.getOrPut(self.gpa, root)).found_existing) return;
        const start = self.result.items.len;
        try self.stack.append(self.gpa, .{ .block = root, .next = 0 });
        while (self.stack.items.len > 0) {
            const top = &self.stack.items[self.stack.items.len - 1];
            const successor = successorAt(top.block, top.next) orelse {
                try self.result.append(self.gpa, top.block);
                _ = self.stack.pop();
                continue;
            };
            top.next += 1;
            if ((try self.seen.getOrPut(self.gpa, successor)).found_existing) continue;
            try self.stack.append(self.gpa, .{ .block = successor, .next = 0 });
        }
        std.mem.reverse(*ir.Block, self.result.items[start..]);
    }
};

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
