const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");

const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;

const Site = struct {
    block: *Block,
    call: *Value,
    combine: ?*Value,
};

pub fn eliminateTailRecursion(temp: std.mem.Allocator, func: *Function) !bool {
    if (!isCandidate(func)) return false;

    const returned = try returnFromCallers(func);
    var sites: std.ArrayList(Site) = .empty;
    var accumulate_op: ?ir.Op = null;

    for (func.blocks.items) |block| {
        const site = matchSite(func, block) orelse continue;

        if (site.combine) |combine| {
            if (accumulate_op) |op| {
                if (combine.op != op) continue;
            }
            accumulate_op = combine.op;
        }

        try sites.append(temp, site);
    }

    if (sites.items.len == 0) return returned;

    try rewriteAsLoop(temp, func, sites.items, accumulate_op);
    return true;
}

fn isCandidate(func: *Function) bool {
    if (func.variadic) return false;
    if (func.gc_strategy != null) return false;
    if (func.entry == null) return false;

    for (func.values.items) |value| {
        // NOTE: every recursive frame owns its allocas, so a loop cannot share them.
        if (value.op == .alloca and value.block != null) return false;
        if (value.secret) return false;
        if (value.frame_state.len != 0) return false;
    }

    return true;
}

// NOTE: both arms of `?:` jump to one block that returns, which hides that a self call is in tail position.
fn returnFromCallers(func: *Function) !bool {
    var changed = false;
    for (func.blocks.items) |block| {
        const jump = block.last orelse continue;
        if (jump.op != .br) continue;

        const edge = jump.extra.br;
        const ret = edge.block.first orelse continue;
        if (ret.op != .ret or ret != edge.block.last.?) continue;
        if (!endsInSelfCall(func, jump)) continue;

        const operands = try func.module.ctx.alloc.alloc(*Value, ret.operands.len);
        for (ret.operands, operands) |returned, *operand| {
            const index = std.mem.indexOfScalar(*Value, edge.block.params.items, returned);
            operand.* = if (index) |i| edge.args[i].? else returned;
        }
        jump.op = .ret;
        jump.operands = operands;
        jump.extra = .none;
        changed = true;
    }

    if (changed) try edit.rebuildPreds(func);
    return changed;
}

fn endsInSelfCall(func: *Function, terminator: *Value) bool {
    const call = lastPinned(terminator) orelse return false;
    return isSelfCall(func, call);
}

fn matchSite(func: *Function, block: *Block) ?Site {
    const ret = block.last orelse return null;
    if (ret.op != .ret) return null;

    if (ret.operands.len == 0) {
        const call = lastPinned(ret) orelse return null;
        if (!isSelfCall(func, call)) return null;
        if (useCount(func, call) != 0) return null;
        return .{ .block = block, .call = call, .combine = null };
    }

    if (ret.operands.len != 1) return null;

    const result = ret.operands[0];
    if (result.block != block) return null;
    if (useCount(func, result) != 1) return null;

    if (isSelfCall(func, result)) {
        if (lastPinned(ret) != result) return null;
        return .{ .block = block, .call = result, .combine = null };
    }

    if (!isAccumulable(result)) return null;

    const call = lastPinned(ret) orelse return null;
    if (!isSelfCall(func, call)) return null;
    if (useCount(func, call) != 1) return null;
    if (result.operands[0] != call and result.operands[1] != call) return null;

    return .{ .block = block, .call = call, .combine = result };
}

fn lastPinned(ret: *Value) ?*Value {
    var current = ret.prev;
    while (current) |value| : (current = value.prev) {
        if (!value.op.isPure()) return value;
    }
    return null;
}

fn isSelfCall(func: *Function, value: *Value) bool {
    if (value.op != .call) return false;

    const info = switch (value.extra) {
        .call => |call| call,
        else => return false,
    };
    const callee = switch (info.callee) {
        .function => |function| function,
        else => return false,
    };

    if (callee != func) return false;
    return value.operands.len == func.params.items.len;
}

fn isAccumulable(value: *Value) bool {
    if (value.ty.kind != .int or value.ty.bits > 64) return false;

    return switch (value.op) {
        .add, .mul, .and_, .or_, .xor => true,
        else => false,
    };
}

fn useCount(func: *Function, needle: *Value) usize {
    var count: usize = 0;
    for (func.values.items) |value| {
        if (value.block == null) continue;

        for (value.operands) |operand| {
            if (operand == needle) count += 1;
        }

        var value_edges = value.edges();
        while (value_edges.next()) |edge| {
            count += countArgs(edge.args, needle);
        }
    }
    return count;
}

fn countArgs(args: []const ?*Value, needle: *Value) usize {
    var count: usize = 0;
    for (args) |arg| {
        if (arg == needle) count += 1;
    }
    return count;
}

fn rewriteAsLoop(
    temp: std.mem.Allocator,
    func: *Function,
    sites: []const Site,
    accumulate_op: ?ir.Op,
) !void {
    const alloc = func.module.ctx.alloc;
    const header = func.entry.?;
    const entry = try func.createBlock(null);

    _ = func.blocks.pop();
    try func.blocks.insert(alloc, 0, entry);
    func.entry = entry;

    const param_count = func.params.items.len;
    const carried = try temp.alloc(*Value, param_count);
    var forwards: ir.Forwarding = .{};
    defer forwards.deinit(temp);
    for (func.params.items, carried) |param, *slot| {
        slot.* = try header.addParam(param.ty, null);
        try forwards.put(temp, param, slot.*);
    }
    forwards.apply(func);

    var accumulator: ?*Value = null;
    var identity: ?*Value = null;
    if (accumulate_op) |op| {
        accumulator = try header.addParam(func.ret_type, null);
        identity = try identityOf(func, op);
        try func.appendInst(entry, identity.?);
    }

    var entry_args = try alloc.alloc(?*Value, header.params.items.len);
    for (func.params.items, 0..) |param, i| {
        entry_args[i] = param;
    }
    if (identity) |value| {
        entry_args[param_count] = value;
    }

    const void_ty = sites[0].block.last.?.ty;
    const jump = try func.newValue(.br, void_ty, &.{}, .{}, .{
        .br = .{ .block = header, .args = entry_args },
    });
    try func.appendInst(entry, jump);

    if (accumulate_op) |op| {
        try accumulateReturns(func, sites, op, accumulator.?);
    }

    for (sites) |site| {
        const ret = site.block.last.?;
        const args = try alloc.alloc(?*Value, header.params.items.len);
        for (site.call.operands, 0..) |operand, i| {
            args[i] = operand;
        }

        if (accumulator) |value| {
            args[param_count] = value;
        }

        if (site.combine) |combine| {
            const other = if (combine.operands[0] == site.call) combine.operands[1] else combine.operands[0];
            const next = try func.newValue(combine.op, func.ret_type, &.{ accumulator.?, other }, .{}, .none);
            next.source_loc = combine.source_loc;
            edit.insertBefore(site.block, ret, next);
            args[param_count] = next;
            edit.removeInstruction(site.block, combine);
        }

        edit.removeInstruction(site.block, site.call);
        ret.op = .br;
        ret.ty = void_ty;
        ret.operands = &.{};
        ret.extra = .{ .br = .{ .block = header, .args = args } };
    }

    try edit.rebuildPreds(func);
    edit.compactValues(func);
}

fn accumulateReturns(
    func: *Function,
    sites: []const Site,
    op: ir.Op,
    accumulator: *Value,
) !void {
    for (func.blocks.items) |block| {
        const ret = block.last orelse continue;
        if (ret.op != .ret) continue;
        if (isSiteBlock(sites, block)) continue;

        const total = try func.newValue(op, func.ret_type, &.{ accumulator, ret.operands[0] }, .{}, .none);
        total.source_loc = ret.source_loc;
        edit.insertBefore(block, ret, total);
        ret.operands[0] = total;
    }
}

fn isSiteBlock(sites: []const Site, block: *Block) bool {
    for (sites) |site| {
        if (site.block == block) return true;
    }
    return false;
}

fn identityOf(func: *Function, op: ir.Op) !*Value {
    const value: i128 = switch (op) {
        .add, .or_, .xor => 0,
        .mul => 1,
        .and_ => -1,
        else => unreachable,
    };
    const bytes = ir.intConstFromI128(func.module.ctx.alloc, func.ret_type, value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable,
    };

    return func.newValue(.const_int, func.ret_type, &.{}, .{}, .{ .int_const = bytes });
}
