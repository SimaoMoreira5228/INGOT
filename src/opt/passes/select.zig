const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");
const cfg = @import("cfg.zig");

const Value = ir.Value;
const Block = ir.Block;
const Edge = ir.Edge;

const max_arm_values: usize = 64;

const ArmMap = struct {
    old: [max_arm_values]*Value,
    new: [max_arm_values]*Value,
    len: usize = 0,

    fn add(self: *ArmMap, from: *Value, to: *Value) void {
        if (self.len >= max_arm_values) unreachable;
        self.old[self.len] = from;
        self.new[self.len] = to;
        self.len += 1;
    }

    fn map(self: *const ArmMap, value: *Value) *Value {
        for (self.old[0..self.len], self.new[0..self.len]) |candidate, replacement| {
            if (value == candidate) return replacement;
        }
        return value;
    }
};

const ArmCandidate = struct {
    join: *Block,
    block: *Block,
    term: *Value,
    out_edge: Edge,
};

pub fn formSelects(temp: std.mem.Allocator, func: *ir.Function) !bool {
    if (func.entry == null) return false;

    var changed = false;
    var rounds: usize = 0;
    const limit = func.blocks.items.len + 1;
    var round_arena = std.heap.ArenaAllocator.init(temp);
    defer round_arena.deinit();

    while (rounds < limit) : (rounds += 1) {
        _ = round_arena.reset(.retain_capacity);
        try edit.rebuildPreds(func);
        if (!try selectRound(func)) break;
        changed = true;
        _ = try cfg.simplifyCfg(round_arena.allocator(), func);
    }
    return changed;
}

// NOTE: forming a select only rewrites its own header, so one walk can form any number of them.
fn selectRound(func: *ir.Function) !bool {
    var changed = false;
    for (func.blocks.items) |block| {
        const term = block.last orelse continue;
        if (term.op != .brif or term.operands.len != 1) continue;
        if (term.secret or term.frame_state.len != 0 or term.trap_code != 0) continue;
        const cond = term.operands[0];
        if (!cond.ty.isInt() or cond.ty.bits != 1) continue;
        if (cond.secret or cond.frame_state.len != 0) continue;

        const info = switch (term.extra) {
            .brif => |branch| branch,
            else => continue,
        };
        const then_edge = info.then_edge;
        const else_edge = info.else_edge;
        const then_target = then_edge.block;
        const else_target = else_edge.block;

        var join: *Block = undefined;
        var then_arm: ?*Block = null;
        var else_arm: ?*Block = null;
        var then_term: ?*Value = null;
        var else_term: ?*Value = null;
        var then_out: ?Edge = null;
        var else_out: ?Edge = null;

        if (then_target == else_target) {
            join = then_target;
            if (join == block or join == func.entry) continue;
            if (!directEdgesMatch(then_edge, else_edge, join.params.items.len)) continue;
            then_out = then_edge;
            else_out = else_edge;
        } else {
            const then_candidate = armCandidate(func.entry.?, block, then_target, then_edge);
            const else_candidate = armCandidate(func.entry.?, block, else_target, else_edge);
            if (then_candidate != null and else_candidate != null and then_candidate.?.join == else_candidate.?.join) {
                const tc = then_candidate.?;
                const ec = else_candidate.?;
                join = tc.join;
                if (join == block or join == func.entry) continue;
                if (join == tc.block or join == ec.block) continue;
                if (!edgeArgsMatch(tc.out_edge.args, join.params.items.len)) continue;
                if (!edgeArgsMatch(ec.out_edge.args, join.params.items.len)) continue;
                then_arm = tc.block;
                then_term = tc.term;
                then_out = tc.out_edge;
                else_arm = ec.block;
                else_term = ec.term;
                else_out = ec.out_edge;
            } else if (then_candidate != null and else_target != block and else_target != func.entry) {
                const tc = then_candidate.?;
                if (tc.join != else_target) continue;
                if (!edgeArgsMatch(else_edge.args, else_target.params.items.len)) continue;
                if (tc.join == tc.block or tc.join == func.entry) continue;
                join = else_target;
                then_arm = tc.block;
                then_term = tc.term;
                then_out = tc.out_edge;
                else_out = else_edge;
            } else if (else_candidate != null and then_target != block and then_target != func.entry) {
                const ec = else_candidate.?;
                if (ec.join != then_target) continue;
                if (!edgeArgsMatch(then_edge.args, then_target.params.items.len)) continue;
                if (ec.join == ec.block or ec.join == func.entry) continue;
                join = then_target;
                else_arm = ec.block;
                else_term = ec.term;
                else_out = ec.out_edge;
                then_out = then_edge;
            } else {
                continue;
            }
        }

        if (!paramsSelectable(join)) continue;

        const then_incoming = if (then_arm != null) then_edge.args else then_out.?.args;
        const else_incoming = if (else_arm != null) else_edge.args else else_out.?.args;
        const then_out_args = then_out.?.args;
        const else_out_args = else_out.?.args;

        var then_map = ArmMap{ .old = undefined, .new = undefined };
        var else_map = ArmMap{ .old = undefined, .new = undefined };
        if (then_arm) |arm_block| {
            try cloneArm(func, block, term, arm_block, then_term.?, then_incoming, &then_map);
        }
        if (else_arm) |arm_block| {
            try cloneArm(func, block, term, arm_block, else_term.?, else_incoming, &else_map);
        }

        const alloc = func.module.ctx.alloc;
        const param_count = join.params.items.len;
        const new_args = try alloc.alloc(?*Value, param_count);
        for (join.params.items, 0..) |param, index| {
            const then_arg = then_map.map(then_out_args[index].?);
            const else_arg = else_map.map(else_out_args[index].?);
            const selected = try func.newValue(
                .select,
                param.ty,
                &.{ cond, then_arg, else_arg },
                .{},
                .none,
            );
            selected.source_loc = term.source_loc;
            edit.insertBefore(block, term, selected);
            new_args[index] = selected;
        }

        term.op = .br;
        term.operands = &.{};
        term.flags = .{};
        term.trap_code = 0;
        term.extra = .{ .br = Edge{ .block = join, .args = new_args } };
        changed = true;
    }
    return changed;
}

fn armCandidate(entry: *Block, parent: *Block, target: *Block, edge: Edge) ?ArmCandidate {
    if (target == entry or target == parent) return null;
    if (!singlePredFrom(target, parent)) return null;
    if (!edgeArgsMatch(edge.args, target.params.items.len)) return null;
    const term = target.last orelse return null;
    if (term.op != .br or term.secret or term.frame_state.len != 0 or term.trap_code != 0) return null;
    const out_edge = switch (term.extra) {
        .br => |out| out,
        else => return null,
    };
    if (out_edge.block == target or out_edge.block == parent) return null;
    if (!armAllowed(target, term)) return null;
    return .{ .join = out_edge.block, .block = target, .term = term, .out_edge = out_edge };
}

fn directEdgesMatch(then_edge: Edge, else_edge: Edge, param_count: usize) bool {
    return edgeArgsMatch(then_edge.args, param_count) and edgeArgsMatch(else_edge.args, param_count);
}

fn edgeArgsMatch(args: []const ?*Value, param_count: usize) bool {
    if (args.len != param_count) return false;
    return allArgsPresent(args);
}

fn paramsSelectable(join: *Block) bool {
    for (join.params.items) |param| {
        if (!isSelectableType(param.ty)) return false;
    }
    return true;
}

fn makeMapping(block: *Block, args: []const ?*Value) ArmMap {
    var map = ArmMap{ .old = undefined, .new = undefined };
    for (block.params.items, 0..) |param, index| {
        const arg = args[index] orelse unreachable;
        map.add(param, arg);
    }
    return map;
}

fn cloneArm(
    func: *ir.Function,
    parent: *Block,
    before_term: *Value,
    arm_block: *Block,
    arm_term: *Value,
    incoming: []const ?*Value,
    map: *ArmMap,
) !void {
    map.* = makeMapping(arm_block, incoming);
    var cur = arm_block.first;
    while (cur) |inst| : (cur = inst.next) {
        if (inst == arm_term) break;
        if (inst.op == .param) continue;
        const operands = try func.module.ctx.alloc.alloc(*Value, inst.operands.len);
        for (inst.operands, 0..) |operand, index| {
            operands[index] = map.map(operand);
        }
        const cloned = try func.newValue(inst.op, inst.ty, operands, inst.flags, inst.extra);
        cloned.source_loc = inst.source_loc;
        edit.insertBefore(parent, before_term, cloned);
        map.add(inst, cloned);
    }
}

fn armAllowed(block: *Block, term: *Value) bool {
    var count: usize = block.params.items.len;
    if (count > max_arm_values) return false;
    var cur = block.first;
    while (cur) |inst| : (cur = inst.next) {
        if (inst == term) return true;
        if (inst.op == .param) continue;
        if (count >= max_arm_values) return false;
        count += 1;
        if (!isSafeArmOp(inst.op)) return false;
        if (inst.secret or inst.frame_state.len != 0 or inst.trap_code != 0) return false;
        if (inst.flags.volatile_) return false;
        if (inst.ty.isVector() or inst.ty.isTuple()) return false;
        for (inst.operands) |operand| {
            if (operand.ty.isVector() or operand.ty.isTuple()) return false;
        }
    }
    return false;
}

fn isSafeArmOp(op: ir.Op) bool {
    return switch (op) {
        .const_int,
        .const_float,
        .const_null,
        .add,
        .sub,
        .mul,
        .and_,
        .or_,
        .xor,
        .shl,
        .lshr,
        .ashr,
        .fadd,
        .fsub,
        .fmul,
        .fdiv,
        .fneg,
        .fabs,
        .icmp,
        .fcmp,
        .sext,
        .zext,
        .trunc,
        .bitcast,
        .sitofp,
        .uitofp,
        .fpext,
        .fptrunc,
        .select,
        .freeze,
        => true,
        else => false,
    };
}

fn isSelectableType(ty: *const ir.Type) bool {
    if (ty.isInt()) return true;
    if (ty.isPtr() or ty.isRef()) return true;
    if (ty.kind == .float and (ty.bits == 32 or ty.bits == 64) and !ty.isBf16()) return true;
    return false;
}

fn singlePredFrom(block: *Block, pred: *Block) bool {
    if (block.preds.items.len != 1) return false;
    return block.preds.items[0].block == pred;
}

fn allArgsPresent(args: []const ?*Value) bool {
    for (args) |arg| {
        if (arg == null) return false;
    }
    return true;
}
