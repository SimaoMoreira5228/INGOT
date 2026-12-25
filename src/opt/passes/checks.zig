const std = @import("std");
const ir = @import("../../ir/mod.zig");
const dominators = @import("../../analysis/dominators.zig");
const ranges_mod = @import("../../analysis/ranges.zig");
const edit = @import("../../ir/edit.zig");

const Value = ir.Value;
const Block = ir.Block;
const Dominators = dominators.Dominators;

const CheckKind = enum {
    bounds,
    null,
};

const CheckKey = struct {
    kind: CheckKind,
    a: usize,
    b: usize,
};

const Fact = struct {
    index: *Value,
    len: *Value,
    gen: u32,
};

const Refinement = struct {
    value: *Value,
    range: ranges_mod.Range,
    gen: u32,
};

const BranchCondition = struct {
    condition: *Value,
    is_true: bool,
};

const State = struct {
    temp: std.mem.Allocator,
    children: []std.ArrayList(*Block),
    seen: std.AutoHashMap(CheckKey, void),
    analysis: ranges_mod.Analysis,
    facts: std.ArrayList(Fact) = .empty,
    refinements: std.ArrayList(Refinement) = .empty,
    gen: u32 = 0,
    changed: bool = false,

    fn visit(self: *State, block: *Block) !void {
        var added: std.ArrayList(CheckKey) = .empty;
        defer added.deinit(self.temp);

        var cur = block.first;
        while (cur) |v| {
            const next = v.next;
            switch (v.op) {
                .check_bounds => try self.processBounds(block, v, &added),
                .check_null => try self.processNull(block, v, &added),
                else => {},
            }
            cur = next;
        }

        if (block.id < self.children.len) {
            for (self.children[block.id].items) |child| {
                const facts_mark = self.facts.items.len;
                const refinements_mark = self.refinements.items.len;
                const saved_gen = self.gen;
                if (!singlePredFrom(child, block)) {
                    self.gen +%= 1;
                } else if (self.branchCondition(block, child)) |info| {
                    if (factFromCondition(info.condition, info.is_true)) |fact| {
                        try self.facts.append(self.temp, .{
                            .index = fact.index,
                            .len = fact.len,
                            .gen = self.gen,
                        });
                    }
                    try self.applyConditionRefinements(info.condition, info.is_true);
                }
                try self.visit(child);
                self.facts.shrinkRetainingCapacity(facts_mark);
                self.refinements.shrinkRetainingCapacity(refinements_mark);
                self.gen = saved_gen;
            }
        }

        for (added.items) |key| _ = self.seen.remove(key);
    }

    fn processBounds(
        self: *State,
        block: *Block,
        v: *Value,
        added: *std.ArrayList(CheckKey),
    ) !void {
        if (v.secret or v.frame_state.len != 0) return;
        if (v.operands.len != 2) return;
        const index = v.operands[0];
        const len = v.operands[1];
        if (!index.ty.isInt() or !len.ty.isInt()) return;
        if (!index.ty.eql(len.ty)) return;
        if (index.secret or len.secret) return;
        if (index.frame_state.len != 0 or len.frame_state.len != 0) return;

        var redundant = false;
        if (index.op == .const_int and len.op == .const_int) {
            const index_bytes = constBytes(index) orelse return;
            const len_bytes = constBytes(len) orelse return;
            if (bytesLessUnsigned(index_bytes, len_bytes)) redundant = true;
        }
        if (!redundant and self.hasFact(index, len)) redundant = true;
        if (!redundant) {
            if (self.effectiveRange(index)) |index_range| {
                if (self.effectiveRange(len)) |len_range| {
                    if (index_range.width == len_range.width and index_range.hi < len_range.lo) {
                        redundant = true;
                    }
                }
            }
        }

        const key = CheckKey{
            .kind = .bounds,
            .a = @intFromPtr(index),
            .b = @intFromPtr(len),
        };
        if (!redundant and self.seen.contains(key)) redundant = true;

        if (redundant) {
            edit.removeInstruction(block, v);
            self.changed = true;
        }

        if (!self.seen.contains(key)) {
            try self.seen.put(key, {});
            try added.append(self.temp, key);
        }
    }

    fn processNull(
        self: *State,
        block: *Block,
        v: *Value,
        added: *std.ArrayList(CheckKey),
    ) !void {
        if (v.secret or v.frame_state.len != 0) return;
        if (v.operands.len != 1) return;
        const pointer = v.operands[0];
        if (!pointer.ty.isPointer()) return;
        if (pointer.secret or pointer.frame_state.len != 0) return;

        var redundant = knownNonNull(pointer);
        const key = CheckKey{
            .kind = .null,
            .a = @intFromPtr(pointer),
            .b = 0,
        };
        if (!redundant and self.seen.contains(key)) redundant = true;

        if (redundant) {
            edit.removeInstruction(block, v);
            self.changed = true;
        }

        if (!self.seen.contains(key)) {
            try self.seen.put(key, {});
            try added.append(self.temp, key);
        }
    }

    fn hasFact(self: *const State, index: *Value, len: *Value) bool {
        for (self.facts.items) |fact| {
            if (fact.gen != self.gen) continue;
            if (fact.index != index) continue;
            if (fact.len != len) continue;
            return true;
        }
        return false;
    }

    fn branchCondition(self: *const State, block: *Block, child: *Block) ?BranchCondition {
        _ = self;
        const term = block.last orelse return null;
        if (term.op != .brif) return null;
        if (term.operands.len != 1) return null;
        if (child.preds.items.len != 1) return null;
        const pred = child.preds.items[0];
        const kind = pred.edge;
        if (kind != .then_ and kind != .else_) return null;
        const info = switch (term.extra) {
            .brif => |brif| brif,
            else => return null,
        };
        const edge = switch (kind) {
            .then_ => info.then_edge,
            .else_ => info.else_edge,
            .br, .default, .case => return null,
        };
        if (edge.block != child) return null;
        return .{ .condition = term.operands[0], .is_true = kind == .then_ };
    }

    fn effectiveRange(self: *const State, value: *Value) ?ranges_mod.Range {
        var current = self.analysis.rangeOf(value) orelse return null;
        for (self.refinements.items) |refinement| {
            if (refinement.gen != self.gen) continue;
            if (refinement.value != value) continue;
            if (refinement.range.width != current.width) continue;
            current = current.intersection(refinement.range) orelse continue;
        }
        return current;
    }

    fn applyConditionRefinements(self: *State, condition: *Value, is_true: bool) !void {
        if (condition.op != .icmp or condition.operands.len != 2) return;
        const predicate = switch (condition.extra) {
            .cmp => |cmp| cmp,
            else => return,
        };
        const lhs = condition.operands[0];
        const rhs = condition.operands[1];
        if (!lhs.ty.isInt() or !rhs.ty.isInt()) return;
        if (!lhs.ty.eql(rhs.ty)) return;
        const left_range = self.effectiveRange(lhs) orelse return;
        const right_range = self.effectiveRange(rhs) orelse return;
        const refined = ranges_mod.refineCmp(predicate, is_true, left_range, right_range);
        if (refined.left.isNarrowerThan(left_range)) {
            try self.refinements.append(self.temp, .{
                .value = lhs,
                .range = refined.left,
                .gen = self.gen,
            });
        }
        if (refined.right.isNarrowerThan(right_range)) {
            try self.refinements.append(self.temp, .{
                .value = rhs,
                .range = refined.right,
                .gen = self.gen,
            });
        }
    }
};

pub fn eliminateChecks(temp: std.mem.Allocator, func: *ir.Function) !bool {
    const entry = func.entry orelse return false;
    try edit.rebuildPreds(func);

    var dom = Dominators.compute(temp, func) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingEntry => return false,
    };
    defer dom.deinit();

    const count: usize = @intCast(func.next_block_id);
    if (count == 0) return false;

    const blocks_by_id = try temp.alloc(?*Block, count);
    defer temp.free(blocks_by_id);
    @memset(blocks_by_id, null);
    for (func.blocks.items) |block| {
        if (block.id < count) blocks_by_id[block.id] = block;
    }

    const children = try temp.alloc(std.ArrayList(*Block), count);
    defer {
        for (children) |*list| list.deinit(temp);
        temp.free(children);
    }
    for (children) |*list| list.* = .empty;

    for (func.blocks.items) |block| {
        if (block.id >= count) continue;
        if (!dom.isReachable(block)) continue;
        if (block == entry) continue;
        const parent_id = dom.immediateDominatorId(block) orelse continue;
        if (parent_id == block.id or parent_id >= count) continue;
        const parent = blocks_by_id[parent_id] orelse continue;
        try children[parent.id].append(temp, block);
    }

    var analysis = try ranges_mod.analyze(temp, func);
    defer analysis.deinit();

    var state = State{
        .temp = temp,
        .children = children,
        .seen = std.AutoHashMap(CheckKey, void).init(temp),
        .analysis = analysis,
        .facts = .empty,
        .refinements = .empty,
    };
    defer {
        state.seen.deinit();
        state.facts.deinit(temp);
        state.refinements.deinit(temp);
    }

    try state.visit(entry);

    if (state.changed) edit.compactValues(func);
    return state.changed;
}

fn singlePredFrom(block: *Block, pred: *Block) bool {
    if (block.preds.items.len != 1) return false;
    return block.preds.items[0].block == pred;
}

fn factFromCondition(condition: *Value, is_true: bool) ?Fact {
    if (condition.op != .icmp) return null;
    if (condition.operands.len != 2) return null;
    const predicate = switch (condition.extra) {
        .cmp => |cmp| cmp,
        else => return null,
    };
    const lhs = condition.operands[0];
    const rhs = condition.operands[1];
    if (!lhs.ty.isInt() or !rhs.ty.isInt()) return null;
    if (!lhs.ty.eql(rhs.ty)) return null;

    if (is_true and predicate == .ult) {
        return .{ .index = lhs, .len = rhs, .gen = 0 };
    }
    if (!is_true and predicate == .uge) {
        return .{ .index = lhs, .len = rhs, .gen = 0 };
    }
    if (is_true and predicate == .ugt) {
        return .{ .index = rhs, .len = lhs, .gen = 0 };
    }
    if (!is_true and predicate == .ule) {
        return .{ .index = rhs, .len = lhs, .gen = 0 };
    }
    return null;
}

fn knownNonNull(pointer: *const Value) bool {
    return switch (pointer.op) {
        .alloca, .global_addr => true,
        else => false,
    };
}

fn constBytes(v: *const Value) ?[]const u8 {
    return switch (v.extra) {
        .int_const => |bytes| bytes,
        else => null,
    };
}

fn bytesLessUnsigned(a: []const u8, b: []const u8) bool {
    var i: usize = @max(a.len, b.len);
    while (i > 0) {
        i -= 1;
        const av: u8 = if (i < a.len) a[i] else 0;
        const bv: u8 = if (i < b.len) b[i] else 0;
        if (av < bv) return true;
        if (av > bv) return false;
    }
    return false;
}
