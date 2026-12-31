const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");
const loops_mod = @import("../../analysis/loops.zig");
const Dominators = @import("../../analysis/dominators.zig").Dominators;

const Value = ir.Value;
const Block = ir.Block;
const Edge = ir.Edge;
const Function = ir.Function;
const Allocator = std.mem.Allocator;

const max_slots = 16;
// NOTE: a flag with two values is rarely worth a second copy of its loop.
const min_states = 3;
const max_eval_depth = 4;
// NOTE: large loops with a mode variable, such as argument parsing, grow for nothing measurable.
const max_loop_instructions = 400;

pub const Env = struct {
    known: u16 = 0,
    values: [max_slots]u64 = @splat(0),
};

const Found = struct {
    params: std.AutoArrayHashMapUnmanaged(*Value, void) = .empty,
    parents: std.ArrayList(u32) = .empty,

    fn add(self: *Found, temp: Allocator, param: *Value) !u32 {
        const entry = try self.params.getOrPut(temp, param);
        if (!entry.found_existing) {
            try self.parents.append(temp, @intCast(entry.index));
        }
        return @intCast(entry.index);
    }

    fn root(self: *Found, index: u32) u32 {
        var current = index;
        while (self.parents.items[current] != current) {
            self.parents.items[current] = self.parents.items[self.parents.items[current]];
            current = self.parents.items[current];
        }
        return current;
    }

    fn join(self: *Found, a: u32, b: u32) void {
        self.parents.items[self.root(a)] = self.root(b);
    }
};

const Component = struct {
    states: [min_states]u64 = undefined,
    state_count: usize = 0,
    members: usize = 0,
    carried: bool = false,
    oversized: bool = false,
    tested: bool = false,

    fn note(self: *Component, state: u64) void {
        if (self.state_count == min_states) return;
        if (std.mem.findScalar(u64, self.states[0..self.state_count], state) != null) return;
        self.states[self.state_count] = state;
        self.state_count += 1;
    }

    fn isStateMachine(self: *const Component) bool {
        return self.carried and !self.oversized and self.tested and self.state_count == min_states;
    }
};

// NOTE: the block parameters that carry the state of a loop from one place to the next.
pub const Web = struct {
    slots: std.AutoHashMapUnmanaged(*Value, u4),
    looped: []bool,

    pub fn find(temp: Allocator, func: *Function, loops: *const loops_mod.Loops) !?Web {
        if (loops.loops.len == 0) return null;

        var found: Found = .{};
        for (func.blocks.items) |block| {
            if (loops.blockLoop(block.id) == null) continue;
            const term = block.last orelse continue;
            var edges = term.edges();
            while (edges.next()) |edge| {
                if (loops.blockLoop(edge.block.id) == null) continue;
                for (edge.block.params.items, edge.args) |param, maybe| {
                    if (!isState(param)) continue;
                    const target = try found.add(temp, param);
                    const arg = maybe orelse continue;
                    if (arg.op != .param or arg.block == null or !isState(arg)) continue;
                    if (loops.blockLoop(arg.block.?.id) == null) continue;
                    found.join(try found.add(temp, arg), target);
                }
            }
        }
        const params = found.params.keys();
        if (params.len == 0) return null;

        const sizes = try blockSizes(temp, func);
        const components = try temp.alloc(Component, params.len);
        @memset(components, .{});
        for (params, 0..) |param, index| {
            const component = &components[found.root(@intCast(index))];
            component.members += 1;

            const block = param.block.?;
            if (loops.loopForHeader(block.id)) |loop| {
                component.carried = true;

                var size: usize = 0;
                for (loops.loops[loop].blocks) |id| {
                    size += sizes[id];
                }
                if (size > max_loop_instructions) component.oversized = true;
            }
            for (block.preds.items) |pred| {
                const edge = func.edgePtr(pred.block.last.?, pred.edge).?;
                const arg = edge.args[param.param_index] orelse continue;
                if (constantOf(arg)) |state| component.note(state);
            }
        }
        for (func.blocks.items) |block| {
            const tested = testedValue(block) orelse continue;
            const index = found.params.getIndex(tested) orelse continue;
            components[found.root(@intCast(index))].tested = true;
        }

        var slots: std.AutoHashMapUnmanaged(*Value, u4) = .empty;
        const looped = try temp.alloc(bool, func.next_block_id);
        @memset(looped, false);
        var used: usize = 0;
        for (components, 0..) |*component, root| {
            if (found.root(@intCast(root)) != root or !component.isStateMachine()) continue;
            if (used + component.members > max_slots) continue;

            for (params, 0..) |param, index| {
                if (found.root(@intCast(index)) != root) continue;
                try slots.put(temp, param, @intCast(used));
                used += 1;

                const loop = loops.loopForHeader(param.block.?.id) orelse continue;
                for (loops.loops[loop].blocks) |id| {
                    looped[id] = true;
                }
            }
        }
        if (used == 0) return null;
        return .{ .slots = slots, .looped = looped };
    }

    pub fn inLoop(self: *const Web, block: *const Block) bool {
        return block.id < self.looped.len and self.looped[block.id];
    }

    pub fn passesConstant(self: *const Web, edge: Edge) bool {
        for (edge.block.params.items, edge.args) |param, maybe| {
            const arg = maybe orelse continue;
            if (self.slots.contains(param) and constantOf(arg) != null) return true;
        }
        return false;
    }

    // NOTE: what is known after taking the edge.
    pub fn enter(self: *const Web, edge: Edge, env: Env) Env {
        var next = env;
        for (edge.block.params.items, edge.args) |param, maybe| {
            const slot = self.slots.get(param) orelse continue;
            const bit = @as(u16, 1) << slot;
            next.known &= ~bit;
            next.values[slot] = 0;
            const value = self.evaluate(maybe orelse continue, env, 0) orelse continue;
            next.known |= bit;
            next.values[slot] = value;
        }
        return next;
    }

    pub fn decide(self: *const Web, condition: *const Value, env: Env) ?bool {
        const value = self.evaluate(condition, env, 0) orelse return null;
        return value != 0;
    }

    fn evaluate(self: *const Web, value: *const Value, env: Env, depth: usize) ?u64 {
        if (depth > max_eval_depth or value.ty.kind != .int or value.ty.bits > 64) return null;
        switch (value.op) {
            .const_int => return constantOf(value),
            .param => {
                const slot = self.slots.get(@constCast(value)) orelse return null;
                if (env.known & (@as(u16, 1) << slot) == 0) return null;
                return env.values[slot];
            },
            .zext => return self.evaluate(value.operands[0], env, depth + 1),
            .trunc => {
                const source = self.evaluate(value.operands[0], env, depth + 1) orelse return null;
                return truncate(source, value.ty.bits);
            },
            .icmp => {
                const left = self.evaluate(value.operands[0], env, depth + 1) orelse return null;
                const right = self.evaluate(value.operands[1], env, depth + 1) orelse return null;
                return @intFromBool(compare(value.extra.cmp, left, right, value.operands[0].ty.bits));
            },
            else => return null,
        }
    }

    // NOTE: past `state == 2` the state passed on is the constant 2.
    pub fn pinTestedConstants(self: *const Web, temp: Allocator, func: *Function) !void {
        var dom = Dominators.compute(temp, func) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.MissingEntry => return,
        };
        defer dom.deinit();

        for (func.blocks.items) |block| {
            if (!self.inLoop(block)) continue;
            const test_ = equalityTest(block) orelse continue;
            if (!self.slots.contains(test_.tested) or test_.target.preds.items.len != 1) continue;

            var constant: ?*Value = null;
            for (func.blocks.items) |user| {
                if (!dom.dominates(test_.target, user)) continue;
                const term = user.last orelse continue;
                var edges = term.edges();
                while (edges.next()) |edge| {
                    for (edge.block.params.items, edge.args) |param, *arg| {
                        if (arg.* != test_.tested or !self.slots.contains(param)) continue;
                        if (constant == null) {
                            const source = test_.constant;
                            constant = try func.newValue(.const_int, source.ty, &.{}, .{}, source.extra);
                            edit.insertBefore(test_.target, test_.target.first.?, constant.?);
                        }
                        arg.* = constant;
                    }
                }
            }
        }
    }
};

fn blockSizes(temp: Allocator, func: *Function) ![]usize {
    const sizes = try temp.alloc(usize, func.next_block_id);
    @memset(sizes, 0);
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            sizes[block.id] += @intFromBool(value.op != .const_int);
        }
    }
    return sizes;
}

fn isState(param: *const Value) bool {
    return param.ty.kind == .int and param.ty.bits <= 64 and !param.secret;
}

fn constantOf(value: *const Value) ?u64 {
    if (value.op != .const_int or value.secret or value.ty.bits > 64) return null;
    return ir.intConstToU64(value.extra.int_const);
}

fn truncate(value: u64, bits: u16) u64 {
    if (bits >= 64) return value;
    return value & ((@as(u64, 1) << @intCast(bits)) - 1);
}

fn compare(pred: ir.CmpPred, left: u64, right: u64, bits: u16) bool {
    const shift: u6 = @intCast(64 - bits);
    const signed_left = @as(i64, @bitCast(left << shift)) >> shift;
    const signed_right = @as(i64, @bitCast(right << shift)) >> shift;
    const a = truncate(left, bits);
    const b = truncate(right, bits);
    return switch (pred) {
        .eq => a == b,
        .ne => a != b,
        .ult => a < b,
        .ule => a <= b,
        .ugt => a > b,
        .uge => a >= b,
        .slt => signed_left < signed_right,
        .sle => signed_left <= signed_right,
        .sgt => signed_left > signed_right,
        .sge => signed_left >= signed_right,
        else => unreachable,
    };
}

// NOTE: the value a branch of this block compares with a constant, or branches on.
fn testedValue(block: *const Block) ?*Value {
    const term = block.last orelse return null;
    if (term.op != .brif) return null;
    const condition = term.operands[0];
    if (condition.op != .icmp) return condition;
    if (condition.operands[1].op == .const_int) return condition.operands[0];
    if (condition.operands[0].op == .const_int) return condition.operands[1];
    return null;
}

const EqualityTest = struct {
    tested: *Value,
    constant: *Value,
    target: *Block,
};

fn equalityTest(block: *const Block) ?EqualityTest {
    const term = block.last orelse return null;
    if (term.op != .brif) return null;
    const condition = term.operands[0];
    if (condition.op != .icmp) return null;
    if (condition.extra.cmp != .eq and condition.extra.cmp != .ne) return null;

    var tested = condition.operands[0];
    var constant = condition.operands[1];
    if (tested.op == .const_int) {
        std.mem.swap(*Value, &tested, &constant);
    }
    if (constant.op != .const_int) return null;

    const info = term.extra.brif;
    if (info.then_edge.block == info.else_edge.block) return null;
    const target = if (condition.extra.cmp == .eq) info.then_edge.block else info.else_edge.block;
    return .{ .tested = tested, .constant = constant, .target = target };
}
