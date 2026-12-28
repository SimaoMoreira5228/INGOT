const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");

const Value = ir.Value;
const Block = ir.Block;
const Edge = ir.Edge;

const max_compares: usize = 8;

const Chain = struct {
    op: ir.Op,
    compares: [max_compares]*Value = undefined,
    joins: [max_compares]*Value = undefined,
    compare_count: usize = 0,
    join_count: usize = 0,

    fn collect(self: *Chain, value: *Value, block: *Block, uses: []const u32) bool {
        if (value.block != block or uses[value.id] != 1) return false;
        if (value.secret or value.frame_state.len != 0) return false;

        if (value.op == self.op) {
            if (self.join_count == max_compares) return false;
            self.joins[self.join_count] = value;
            self.join_count += 1;
            return self.collect(value.operands[0], block, uses) and self.collect(value.operands[1], block, uses);
        }

        if (value.op != .icmp and value.op != .fcmp) return false;
        if (self.compare_count == max_compares) return false;
        self.compares[self.compare_count] = value;
        self.compare_count += 1;
        return true;
    }
};

// NOTE: backends run this after optimizing, since select formation joins such branches again.
pub fn run(gpa: std.mem.Allocator, module: *ir.Module) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    for (module.functions.items) |func| {
        _ = arena_state.reset(.retain_capacity);
        _ = try splitBranches(arena_state.allocator(), func);
    }
}

pub fn splitBranches(temp: std.mem.Allocator, func: *ir.Function) !bool {
    if (func.entry == null) return false;

    const uses = try temp.alloc(u32, func.next_value_id);
    @memset(uses, 0);
    countUses(func, uses);

    var changed = false;
    var index: usize = 0;
    while (index < func.blocks.items.len) : (index += 1) {
        const block = func.blocks.items[index];
        const term = block.last orelse continue;
        if (term.op != .brif or term.operands.len != 1) continue;
        if (term.secret or term.frame_state.len != 0 or term.trap_code != 0) continue;

        const condition = term.operands[0];
        if (condition.op != .and_ and condition.op != .or_) continue;
        var chain = Chain{ .op = condition.op };
        if (!chain.collect(condition, block, uses)) continue;

        try split(func, index, term, &chain);
        index += chain.compare_count - 1;
        changed = true;
    }

    if (changed) try edit.rebuildPreds(func);
    return changed;
}

fn countUses(func: *ir.Function, uses: []u32) void {
    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            for (value.operands) |operand| uses[operand.id] += 1;
            for (value.frame_state) |operand| uses[operand.id] += 1;
            var edges = value.edges();
            while (edges.next()) |edge| {
                for (edge.args) |argument| {
                    if (argument) |used| uses[used.id] += 1;
                }
            }
        }
    }
}

fn split(func: *ir.Function, index: usize, term: *Value, chain: *const Chain) !void {
    const first = func.blocks.items[index];
    const info = term.extra.brif;
    const compares = chain.compares[0..chain.compare_count];

    edit.removeInstruction(first, term);
    for (chain.joins[0..chain.join_count]) |join| {
        edit.removeInstruction(first, join);
        edit.removeValue(func, join);
    }
    for (compares) |compare| edit.removeInstruction(first, compare);

    var block = first;
    for (compares, 0..) |compare, position| {
        try func.appendInst(block, compare);
        const is_last = position + 1 == compares.len;
        var then_edge: Edge = info.then_edge;
        var else_edge: Edge = info.else_edge;
        var next: ?*Block = null;
        if (!is_last) {
            next = try insertBlockAfter(func, index + position);
            if (chain.op == .and_) {
                then_edge = .{ .block = next.? };
                else_edge = try copyEdge(func, info.else_edge);
            } else {
                then_edge = try copyEdge(func, info.then_edge);
                else_edge = .{ .block = next.? };
            }
        }

        const branch = try func.newValue(.brif, term.ty, &.{compare}, .{}, .{ .brif = .{
            .then_edge = then_edge,
            .else_edge = else_edge,
        } });
        branch.source_loc = term.source_loc;
        try func.appendInst(block, branch);
        if (next) |following| block = following;
    }
    edit.removeValue(func, term);
}

// NOTE: keeps the chain in layout order, so that each block falls through to the next.
fn insertBlockAfter(func: *ir.Function, index: usize) !*Block {
    const created = try func.createBlock(null);
    _ = func.blocks.pop();
    try func.blocks.insert(func.module.ctx.alloc, index + 1, created);
    return created;
}

fn copyEdge(func: *ir.Function, edge: Edge) !Edge {
    return .{ .block = edge.block, .args = try func.module.ctx.alloc.dupe(?*Value, edge.args) };
}
