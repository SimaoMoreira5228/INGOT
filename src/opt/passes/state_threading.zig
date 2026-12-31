const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");
const cfg = @import("cfg.zig");
const loops_mod = @import("../../analysis/loops.zig");
const state_web = @import("state_web.zig");
const Repair = @import("../../ir/ssa_repair.zig").Repair;

const Value = ir.Value;
const Block = ir.Block;
const Edge = ir.Edge;
const Function = ir.Function;
const Web = state_web.Web;
const Env = state_web.Env;

const max_path_blocks = 24;
const max_region_steps = 256;
const max_block_instructions = 24;
const max_cloned_instructions = 400;
const max_cloned_blocks = 384;

const Arm = enum { both, then_, else_ };

const Node = struct {
    block: *Block,
    env: Env,
    arm: Arm,
    next: [2]?u32,
    clone: ?*Block = null,
};

const Key = struct {
    block: u32,
    env: Env,
};

const Source = struct {
    block: *Block,
    edge: ir.EdgeKind,
};

const Threading = struct {
    temp: std.mem.Allocator,
    func: *Function,
    web: *const Web,
    on_path: []bool,
    nodes: std.ArrayList(Node) = .empty,
    memo: std.AutoHashMapUnmanaged(Key, u32) = .empty,
    steps: usize = 0,
    cloned_instructions: usize = 0,
    cloned_blocks: usize = 0,

    // NOTE: null if nothing on the way from here is decided, so there is nothing to copy.
    fn explore(self: *Threading, block: *Block, env: Env, depth: usize) !?u32 {
        const key = Key{ .block = block.id, .env = env };
        if (self.memo.get(key)) |found| return found;

        self.steps += 1;
        if (self.steps > max_region_steps or depth >= max_path_blocks) return null;
        if (!self.web.inLoop(block) or self.on_path[block.id]) return null;
        if (!isCopyable(block)) return null;

        self.on_path[block.id] = true;
        defer self.on_path[block.id] = false;

        var node = Node{ .block = block, .env = env, .arm = .both, .next = .{ null, null } };
        const term = block.last.?;
        if (term.extra == .brif) {
            if (self.web.decide(term.operands[0], env)) |taken| {
                node.arm = if (taken) .then_ else .else_;
            }
        }

        var worth = node.arm != .both;
        var edges = term.edges();
        while (edges.next()) |edge| {
            const index = edges.index - 1;
            if (!follows(node.arm, index)) continue;
            node.next[index] = try self.explore(edge.block, self.web.enter(edge.*, env), depth + 1);
            worth = worth or node.next[index] != null;
        }
        if (!worth) return null;

        const found: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(self.temp, node);
        try self.memo.put(self.temp, key, found);
        return found;
    }

    fn fits(self: *Threading, root: u32) !bool {
        var instructions: usize = 0;
        var blocks: usize = 0;
        var stack: std.ArrayList(u32) = .empty;
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        try stack.append(self.temp, root);

        while (stack.pop()) |index| {
            const node = self.nodes.items[index];
            if (node.clone != null) continue;
            if ((try seen.getOrPut(self.temp, index)).found_existing) continue;
            instructions += costOf(node.block);
            blocks += 1;
            for (node.next) |next| {
                try stack.append(self.temp, next orelse continue);
            }
        }

        if (self.cloned_instructions + instructions > max_cloned_instructions) return false;
        if (self.cloned_blocks + blocks > max_cloned_blocks) return false;
        self.cloned_instructions += instructions;
        self.cloned_blocks += blocks;
        return true;
    }

    fn materialize(self: *Threading, repair: *Repair, index: u32) !*Block {
        if (self.nodes.items[index].clone) |clone| return clone;
        const node = self.nodes.items[index];
        const alloc = self.func.module.ctx.alloc;
        const original = node.block;

        const clone = try self.func.createBlock(null);
        self.nodes.items[index].clone = clone;

        var copies: std.AutoHashMapUnmanaged(*Value, *Value) = .empty;
        for (original.params.items) |param| {
            const copy = try clone.addParam(param.ty, null);
            copy.source_loc = param.source_loc;
            try copies.put(self.temp, param, copy);
            try repair.define(param, original, param);
            try repair.define(param, clone, copy);
        }

        var cur = original.first;
        while (cur) |value| : (cur = value.next) {
            if (value.isTerminator()) break;
            const operands = try alloc.alloc(*Value, value.operands.len);
            for (value.operands, 0..) |operand, i| {
                operands[i] = copies.get(operand) orelse operand;
            }
            const copy = try self.func.newValue(value.op, value.ty, &.{}, value.flags, value.extra);
            copy.operands = operands;
            copy.source_loc = value.source_loc;
            try self.func.appendInst(clone, copy);
            try copies.put(self.temp, value, copy);
            try repair.define(value, original, value);
            try repair.define(value, clone, copy);
        }

        const term = original.last.?;
        var targets: [2]Edge = undefined;
        var count: usize = 0;
        var edges = term.edges();
        while (edges.next()) |edge| {
            const i = edges.index - 1;
            if (!follows(node.arm, i)) continue;

            const args = try alloc.alloc(?*Value, edge.args.len);
            for (edge.args, 0..) |maybe, a| {
                const arg = maybe.?;
                args[a] = copies.get(arg) orelse arg;
            }
            const target = if (node.next[i]) |next| try self.materialize(repair, next) else edge.block;
            targets[count] = .{ .block = target, .args = args };
            count += 1;
        }

        const branch = if (count == 1)
            try self.func.newValue(.br, term.ty, &.{}, .{}, .{ .br = targets[0] })
        else
            try self.func.newValue(
                .brif,
                term.ty,
                &.{copies.get(term.operands[0]) orelse term.operands[0]},
                .{},
                .{ .brif = .{ .then_edge = targets[0], .else_edge = targets[1] } },
            );
        branch.source_loc = term.source_loc;
        try self.func.appendInst(clone, branch);
        return clone;
    }
};

fn follows(arm: Arm, index: usize) bool {
    return switch (arm) {
        .both => true,
        .then_ => index == 0,
        .else_ => index == 1,
    };
}

fn costOf(block: *const Block) usize {
    var count: usize = 0;
    var cur = block.first;
    while (cur) |value| : (cur = value.next) {
        if (value.isTerminator() or value.op == .const_int) continue;
        count += 1;
    }
    return count;
}

// NOTE: a copy must not add a stack allocation, a second label in assembly or a safepoint.
fn isCopyable(block: *const Block) bool {
    const term = block.last orelse return false;
    if (term.extra != .br and term.extra != .brif) return false;
    if (costOf(block) > max_block_instructions) return false;

    for (block.params.items) |param| {
        if (param.secret) return false;
    }
    var cur = block.first;
    while (cur) |value| : (cur = value.next) {
        if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return false;
        switch (value.op) {
            .alloca,
            .asm_,
            .safepoint_poll,
            .gc_load_ref,
            .gc_store_ref,
            .ref_derive,
            .stack_save,
            .stack_restore,
            .va_start,
            => return false,
            else => {},
        }
        var edges = value.edges();
        while (edges.next()) |edge| {
            for (edge.args) |arg| {
                if (arg == null) return false;
            }
        }
    }
    return true;
}

// NOTE: leaves the graph irreducible, so no pass that wants natural loops should follow.
pub fn threadStateMachines(temp: std.mem.Allocator, func: *Function) !bool {
    if (func.entry == null or func.gc_strategy != null) return false;
    for (func.values.items) |value| {
        if (value.frame_state.len != 0) return false;
    }
    try edit.rebuildPreds(func);

    var loops = loops_mod.Loops.compute(temp, func) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingEntry => return false,
    };
    defer loops.deinit();

    var web = try Web.find(temp, func, &loops) orelse return false;
    try web.pinTestedConstants(temp, func);

    var sources: std.ArrayList(Source) = .empty;
    for (func.blocks.items) |block| {
        if (!web.inLoop(block)) continue;
        const term = block.last orelse continue;
        var edges = term.edges();
        while (edges.next()) |edge| {
            if (!web.passesConstant(edge.*)) continue;
            try sources.append(temp, .{ .block = block, .edge = term.edgeKind(edges.index - 1) });
        }
    }

    var threading = Threading{
        .temp = temp,
        .func = func,
        .web = &web,
        .on_path = try temp.alloc(bool, func.next_block_id),
    };
    @memset(threading.on_path, false);
    var repair = Repair{ .func = func, .temp = temp };

    var changed = false;
    for (sources.items) |source| {
        const edge = func.edgePtr(source.block.last.?, source.edge).?;
        threading.steps = 0;
        const env = web.enter(edge.*, .{});
        const root = try threading.explore(edge.block, env, 0) orelse continue;
        if (!try threading.fits(root)) continue;
        edge.block = try threading.materialize(&repair, root);
        changed = true;
    }
    if (!changed) return false;

    try edit.rebuildPreds(func);
    _ = try cfg.removeUnreachable(temp, func);
    try edit.rebuildPreds(func);
    try repair.apply();
    return true;
}
