const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");
const known_bits = @import("../../analysis/known_bits.zig");
const cfg = @import("cfg.zig");
const conditions = @import("conditions.zig");
const value_sets = @import("value_sets.zig");
const masked_tests = @import("masked_tests.zig");

const Value = ir.Value;
const Block = ir.Block;
const Edge = ir.Edge;
const Function = ir.Function;

const max_moved = 8;

fn sameArgument(lhs: ?*Value, rhs: ?*Value) bool {
    const first = lhs orelse return false;
    const second = rhs orelse return false;
    if (first == second) return true;
    if (!first.ty.eql(second.ty)) return false;
    const number = known_bits.constantOf(first) orelse return false;
    return number == known_bits.constantOf(second);
}

fn sameEdge(lhs: Edge, rhs: Edge) bool {
    if (lhs.block != rhs.block or lhs.args.len != rhs.args.len) return false;
    for (lhs.args, rhs.args) |first, second| {
        if (!sameArgument(first, second)) return false;
    }
    return true;
}

// NOTE: hoisted code must not be poison, or the joined branch would be undefined where the first one decided.
fn isPoisonFree(value: *const Value) bool {
    if (ir.flagsToBits(value.flags) != 0) return false;
    return switch (value.op) {
        .const_int, .icmp, .zext, .trunc, .and_, .or_, .sub => true,
        .lshr => (known_bits.constantOf(value.operands[1]) orelse return false) < value.ty.bits,
        else => false,
    };
}

fn isMovable(block: *const Block) bool {
    var count: usize = 0;
    var current = block.first;
    while (current) |value| : (current = value.next) {
        if (value == block.last) return true;
        count += 1;
        if (count > max_moved or value.secret or value.frame_state.len != 0 or value.trap_code != 0) return false;
        if (!isPoisonFree(value)) return false;
    }
    return false;
}

// NOTE: joined compares only pay off if they can become a range or a set of one subject.
fn combine(first: *Value, second: *Value, either: bool) bool {
    if (conditions.boundOf(first)) |lhs| {
        if (conditions.boundOf(second)) |rhs| {
            if (lhs.subject == rhs.subject and lhs.signed == rhs.signed and lhs.lower != rhs.lower) return true;
        }
    }
    if (masked_tests.joinable(first, second, if (either) .ne else .eq)) return true;
    if (!either) return false;

    // NOTE: a chain already joined is judged by its newest compare, which keeps long chains linear.
    var newest = first;
    while (newest.op == .or_) newest = newest.operands[1];
    const known: value_sets.Known = .empty;
    const lhs = value_sets.decode(&known, newest, 0) orelse return false;
    const rhs = value_sets.decode(&known, second, 0) orelse return false;
    const united = lhs.joined(rhs) orelse return false;
    return united.fitsBitTest();
}

const Joiner = struct {
    func: *Function,
    predecessors: []u32,
    dead: []bool,

    // NOTE: `either` joins along the false edge, so the shared target is reached by one or the other.
    fn absorb(self: *Joiner, block: *Block, either: bool) !bool {
        const term = block.last orelse return false;
        if (term.op != .brif or term.secret or term.extra != .brif) return false;
        const branch = term.extra.brif;
        const through = if (either) branch.else_edge else branch.then_edge;
        const shared = if (either) branch.then_edge else branch.else_edge;
        const next = through.block;
        if (next == block or next == shared.block or next == self.func.entry) return false;
        if (next.params.items.len != 0 or self.predecessors[next.id] != 1 or !isMovable(next)) return false;

        const next_term = next.last.?;
        if (next_term.op != .brif or next_term.secret or next_term.extra != .brif) return false;
        const next_branch = next_term.extra.brif;
        const next_shared = if (either) next_branch.then_edge else next_branch.else_edge;
        const beyond = if (either) next_branch.else_edge else next_branch.then_edge;
        if (beyond.block == next or !sameEdge(shared, next_shared)) return false;
        if (!combine(term.operands[0], next_term.operands[0], either)) return false;

        while (next.first.? != next_term) {
            const moved = next.first.?;
            edit.removeInstruction(next, moved);
            edit.insertBefore(block, term, moved);
        }

        const condition = term.operands[0];
        const joined = try self.func.newValue(
            if (either) .or_ else .and_,
            condition.ty,
            &.{ condition, next_term.operands[0] },
            .{},
            .none,
        );
        joined.source_loc = term.source_loc;
        edit.insertBefore(block, term, joined);
        term.operands = try self.func.module.ctx.alloc.dupe(*Value, &.{joined});

        if (either) {
            term.extra.brif.else_edge = beyond;
        } else {
            term.extra.brif.then_edge = beyond;
        }
        self.dead[next.id] = true;
        self.predecessors[shared.block.id] -= 1;
        return true;
    }
};

pub fn joinBranches(temp: std.mem.Allocator, func: *Function) !bool {
    try edit.rebuildPreds(func);

    const predecessors = try temp.alloc(u32, func.next_block_id);
    const dead = try temp.alloc(bool, func.next_block_id);
    @memset(dead, false);
    for (func.blocks.items) |block| predecessors[block.id] = @intCast(block.preds.items.len);
    var joiner = Joiner{ .func = func, .predecessors = predecessors, .dead = dead };

    var changed = false;
    var progressed = true;
    while (progressed) {
        progressed = false;
        for (func.blocks.items) |block| {
            if (dead[block.id]) continue;
            while (try joiner.absorb(block, true) or try joiner.absorb(block, false)) progressed = true;
        }
        changed = changed or progressed;
    }
    if (!changed) return false;

    _ = try cfg.removeUnreachable(temp, func);
    try edit.rebuildPreds(func);
    return true;
}
