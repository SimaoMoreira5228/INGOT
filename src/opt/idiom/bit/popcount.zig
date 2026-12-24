const std = @import("std");
const ir = @import("../../../ir/mod.zig");
const loops_mod = @import("../../../analysis/loops.zig");
const dominators = @import("../../../analysis/dominators.zig");
const edit = @import("../../../ir/edit.zig");
const loop_legality = @import("../../../vec/loop/legality.zig");
const pattern = @import("pattern.zig");

const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;
const Loop = loops_mod.Loop;
const Loops = loops_mod.Loops;
const Builder = pattern.Builder;
const LoopShape = pattern.LoopShape;

const PopcountMatch = struct {
    shape: LoopShape,
    x_param: *Value,
    acc_param: *Value,
    x_init: *Value,
    acc_init: *Value,
};

pub fn recognizeOnce(temp: std.mem.Allocator, func: *Function) std.mem.Allocator.Error!bool {
    try edit.rebuildPreds(func);
    var loops = Loops.compute(temp, func) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingEntry => return false,
    };
    defer loops.deinit();
    if (loops.loops.len == 0) return false;

    var dom = dominators.Dominators.compute(temp, func) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingEntry => return false,
    };
    defer dom.deinit();

    const block_count: usize = @intCast(func.next_block_id);
    const blocks_by_id = try temp.alloc(?*Block, block_count);
    defer temp.free(blocks_by_id);
    @memset(blocks_by_id, null);
    for (func.blocks.items) |block| {
        if (block.id < block_count) blocks_by_id[block.id] = block;
    }

    for (loops.loops) |*loop| {
        const matched = matchPopcountLoop(func, loop, &loops, &dom, blocks_by_id) orelse continue;
        try rewritePopcount(func, matched);
        try edit.rebuildPreds(func);
        return true;
    }
    return false;
}

fn matchPopcountLoop(
    func: *Function,
    loop: *const Loop,
    loops: *const Loops,
    dom: *const dominators.Dominators,
    blocks_by_id: []?*Block,
) ?PopcountMatch {
    const shape = pattern.matchLoopShape(func, loop, loops, dom, blocks_by_id) orelse return null;
    const header = shape.header;
    if (header.params.items.len != 2) return null;
    const outside = shape.outside_edge;
    if (outside.args.len != 2) return null;
    const backedge = pattern.backedgeForHeader(func, header, loop) orelse return null;

    const unwrapped = loop_legality.unwrapCondition(shape.header_term.operands[0], header) orelse return null;
    const condition = unwrapped.condition;
    if (condition.block != header) return null;
    const inner_pred = switch (condition.extra) {
        .cmp => |cmp| cmp,
        else => return null,
    };
    const raw_pred = if (unwrapped.invert) loop_legality.negatePred(inner_pred) else inner_pred;
    const effective_pred = if (shape.continue_on_true) raw_pred else loop_legality.negatePred(raw_pred);
    if (effective_pred != .ne) return null;
    if (condition.operands.len != 2) return null;
    const lhs = condition.operands[0];
    const rhs = condition.operands[1];

    var x_param: *Value = undefined;
    if (pattern.isHeaderParam(header, lhs) and pattern.constIsZero(rhs) and lhs.ty.eql(rhs.ty)) {
        x_param = lhs;
    } else if (pattern.isHeaderParam(header, rhs) and pattern.constIsZero(lhs) and rhs.ty.eql(lhs.ty)) {
        x_param = rhs;
    } else return null;
    if (!x_param.ty.isInt()) return null;
    const bits = x_param.ty.bits;
    if (bits != 8 and bits != 16 and bits != 32 and bits != 64) return null;
    const x_index: usize = x_param.param_index;
    if (x_index >= header.params.items.len or header.params.items[x_index] != x_param) return null;
    const acc_param = header.params.items[1 - x_index];
    if (!acc_param.ty.eql(x_param.ty)) return null;
    if (!loop_legality.cleanValue(acc_param)) return null;
    const acc_index: usize = acc_param.param_index;
    if (acc_index >= header.params.items.len or header.params.items[acc_index] != acc_param) return null;

    const x_init = outside.args[x_index] orelse return null;
    const acc_init = outside.args[acc_index] orelse return null;
    if (acc_init.secret or acc_init.frame_state.len != 0) return null;
    const x_next = backedge.args[x_index] orelse return null;
    const acc_next = backedge.args[acc_index] orelse return null;
    if (!matchesPopcountUpdates(x_param, acc_param, x_next, acc_next)) return null;

    const replaceable = [_]*Value{ x_param, acc_param };
    if (!pattern.exitArgsReplaceable(shape.exit_edge, loop, &replaceable)) return null;
    if (!pattern.outsideUsesReplaceable(func, loop, &replaceable)) return null;

    return .{
        .shape = shape,
        .x_param = x_param,
        .acc_param = acc_param,
        .x_init = x_init,
        .acc_init = acc_init,
    };
}

fn matchesPopcountUpdates(x_param: *Value, acc_param: *Value, x_next: *Value, acc_next: *Value) bool {
    if (x_next.op != .lshr or !x_next.ty.eql(x_param.ty)) return false;
    if (!loop_legality.cleanValue(x_next) or ir.flagsToBits(x_next.flags) != 0) return false;
    if (x_next.operands.len != 2) return false;
    if (x_next.operands[0] != x_param or !pattern.constIsOne(x_next.operands[1])) return false;
    if (!x_next.operands[1].ty.eql(x_param.ty)) return false;

    if (acc_next.op != .add or !acc_next.ty.eql(acc_param.ty)) return false;
    if (!loop_legality.cleanValue(acc_next) or ir.flagsToBits(acc_next.flags) != 0) return false;
    if (acc_next.operands.len != 2) return false;
    var bit: ?*Value = null;
    if (acc_next.operands[0] == acc_param) {
        bit = acc_next.operands[1];
    } else if (acc_next.operands[1] == acc_param) {
        bit = acc_next.operands[0];
    }
    const bit_value = bit orelse return false;
    if (bit_value.op != .and_ or !bit_value.ty.eql(x_param.ty)) return false;
    if (!loop_legality.cleanValue(bit_value) or ir.flagsToBits(bit_value.flags) != 0) return false;
    if (bit_value.operands.len != 2) return false;
    if (bit_value.operands[0] == x_param and pattern.constIsOne(bit_value.operands[1]) and bit_value.operands[1].ty.eql(x_param.ty)) return true;
    if (bit_value.operands[1] == x_param and pattern.constIsOne(bit_value.operands[0]) and bit_value.operands[0].ty.eql(x_param.ty)) return true;
    return false;
}

fn rewritePopcount(func: *Function, matched: PopcountMatch) std.mem.Allocator.Error!void {
    const alloc = func.module.ctx.alloc;
    const entry = try func.createBlock(null);
    const exit_block = matched.shape.exit_edge.block;
    const loc = matched.shape.header_term.source_loc;
    var builder = Builder{ .func = func, .block = entry, .before = null };

    const count = try builder.emit(.popcount, matched.x_param.ty, &.{matched.x_init}, .none, loc);
    const result = try builder.binary(.add, matched.x_param.ty, matched.acc_init, count, loc);

    const new_args = try alloc.alloc(?*Value, matched.shape.exit_edge.args.len);
    const zero = try builder.constant(matched.x_param.ty, 0, loc);
    for (matched.shape.exit_edge.args, 0..) |maybe, index| {
        const arg = maybe orelse unreachable;
        if (arg == matched.x_param) {
            new_args[index] = zero;
        } else if (arg == matched.acc_param) {
            new_args[index] = result;
        } else {
            new_args[index] = arg;
        }
    }

    pattern.replaceOutsideUses(func, matched.shape.loop, matched.x_param, zero);
    pattern.replaceOutsideUses(func, matched.shape.loop, matched.acc_param, result);
    const empty_args = try pattern.zeroArgs(func);
    matched.shape.outside_edge.* = .{ .block = entry, .args = empty_args };
    try builder.branch(.{ .block = exit_block, .args = new_args }, loc);

    const marker = try std.fmt.allocPrint(alloc, "{s}_{d}", .{ pattern.marker_prefix, matched.shape.header.id });
    matched.shape.header.name = marker;
}
