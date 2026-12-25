const std = @import("std");
const ir = @import("../../../ir/mod.zig");
const loops_mod = @import("../../../analysis/loops.zig");
const dominators = @import("../../../analysis/dominators.zig");
const edit = @import("../../../ir/edit.zig");
const loop_legality = @import("../../../vec/loop/legality.zig");
const pattern = @import("pattern.zig");

const Value = ir.Value;
const Block = ir.Block;
const Edge = ir.Edge;
const Function = ir.Function;
const Loop = loops_mod.Loop;
const Loops = loops_mod.Loops;
const Builder = pattern.Builder;
const LoopShape = pattern.LoopShape;

const Direction = enum {
    right,
    left,
};

const Step = struct {
    direction: Direction,
    poly: u64,
};

fn matchShiftStep(value: *Value, state: *Value, width: u16) ?Direction {
    if (value.op != .lshr and value.op != .shl) return null;
    if (!value.ty.isInt() or value.ty.bits != width or !value.ty.eql(state.ty)) return null;
    if (!loop_legality.cleanValue(value) or ir.flagsToBits(value.flags) != 0) return null;
    if (value.operands.len != 2) return null;
    if (value.operands[0] != state) return null;
    if (!pattern.constIsOne(value.operands[1])) return null;
    if (!value.operands[1].ty.eql(state.ty)) return null;
    return if (value.op == .lshr) .right else .left;
}

fn matchBitCond(cond: *Value, state: *Value, width: u16, direction: Direction) ?bool {
    if (cond.op != .icmp or cond.operands.len != 2) return null;
    if (!loop_legality.cleanValue(cond) or ir.flagsToBits(cond.flags) != 0) return null;
    const pred = switch (cond.extra) {
        .cmp => |cmp| cmp,
        else => return null,
    };
    if (pred != .eq and pred != .ne) return null;
    if (!cond.ty.isInt() or cond.ty.bits != 1) return null;

    const bit_mask: u64 = if (direction == .right) 1 else (@as(u64, 1) << @intCast(width - 1));
    var lhs = cond.operands[0];
    var rhs = cond.operands[1];
    if (pattern.constIsZero(lhs) and !pattern.constIsZero(rhs)) {
        const tmp = lhs;
        lhs = rhs;
        rhs = tmp;
    }
    if (!pattern.constIsZero(rhs)) return null;
    if (!rhs.ty.eql(state.ty)) return null;
    if (lhs.op != .and_ or lhs.operands.len != 2) return null;
    if (!lhs.ty.eql(state.ty)) return null;
    if (!loop_legality.cleanValue(lhs) or ir.flagsToBits(lhs.flags) != 0) return null;

    var mask_value: ?*Value = null;
    if (lhs.operands[0] == state) {
        mask_value = lhs.operands[1];
    } else if (lhs.operands[1] == state) {
        mask_value = lhs.operands[0];
    }
    const mask = mask_value orelse return null;
    if (!mask.ty.eql(state.ty)) return null;
    const mask_u = pattern.constU64(mask) orelse return null;
    if ((mask_u & pattern.widthMask(width)) != bit_mask) return null;
    return pred == .ne;
}

fn matchNegBit(value: *Value, state: *Value, width: u16, direction: Direction) bool {
    if (value.op != .sub or value.operands.len != 2) return false;
    if (!value.ty.eql(state.ty)) return false;
    if (!loop_legality.cleanValue(value) or ir.flagsToBits(value.flags) != 0) return false;
    if (!pattern.constIsZero(value.operands[0])) return false;
    const bit = value.operands[1];
    if (bit.op != .and_ or bit.operands.len != 2) return false;
    if (!bit.ty.eql(state.ty)) return false;
    if (!loop_legality.cleanValue(bit) or ir.flagsToBits(bit.flags) != 0) return false;
    const bit_mask: u64 = if (direction == .right) 1 else (@as(u64, 1) << @intCast(width - 1));
    if (bit.operands[0] == state) {
        const mask = bit.operands[1];
        if (!mask.ty.eql(state.ty)) return false;
        const mask_u = pattern.constU64(mask) orelse return false;
        return (mask_u & pattern.widthMask(width)) == bit_mask;
    }
    if (bit.operands[1] == state) {
        const mask = bit.operands[0];
        if (!mask.ty.eql(state.ty)) return false;
        const mask_u = pattern.constU64(mask) orelse return false;
        return (mask_u & pattern.widthMask(width)) == bit_mask;
    }
    return false;
}

fn matchStepDelta(delta: *Value, state: *Value, width: u16, direction: Direction) ?u64 {
    if (!delta.ty.eql(state.ty)) return null;
    if (!loop_legality.cleanValue(delta) or ir.flagsToBits(delta.flags) != 0) return null;
    switch (delta.op) {
        .select => {
            if (delta.operands.len != 3) return null;
            const cond = delta.operands[0];
            const if_true = delta.operands[1];
            const if_false = delta.operands[2];
            const cond_when_set = matchBitCond(cond, state, width, direction) orelse return null;
            if (cond_when_set) {
                if (!pattern.constIsZero(if_false)) return null;
                if (if_true.op != .const_int or !if_true.ty.eql(state.ty)) return null;
                return pattern.constU64(if_true) orelse return null;
            }
            if (!pattern.constIsZero(if_true)) return null;
            if (if_false.op != .const_int or !if_false.ty.eql(state.ty)) return null;
            return pattern.constU64(if_false) orelse return null;
        },
        .and_ => {
            if (delta.operands.len != 2) return null;
            var poly_value: *Value = undefined;
            var neg_value: *Value = undefined;
            if (delta.operands[0].op == .const_int) {
                poly_value = delta.operands[0];
                neg_value = delta.operands[1];
            } else if (delta.operands[1].op == .const_int) {
                poly_value = delta.operands[1];
                neg_value = delta.operands[0];
            } else return null;
            if (!poly_value.ty.eql(state.ty)) return null;
            if (!matchNegBit(neg_value, state, width, direction)) return null;
            return pattern.constU64(poly_value) orelse return null;
        },
        else => return null,
    }
}

fn xorPoly(base: *Value, other: *Value, state: *Value) ?u64 {
    if (other.op != .xor or other.operands.len != 2) return null;
    if (!other.ty.eql(state.ty) or !loop_legality.cleanValue(other) or ir.flagsToBits(other.flags) != 0) return null;
    var poly_value: *Value = undefined;
    if (other.operands[0] == base) {
        poly_value = other.operands[1];
    } else if (other.operands[1] == base) {
        poly_value = other.operands[0];
    } else return null;
    if (poly_value.op != .const_int or !poly_value.ty.eql(state.ty)) return null;
    return pattern.constU64(poly_value);
}

fn matchBitStep(root: *Value, state: *Value, width: u16) ?Step {
    if (!root.ty.eql(state.ty)) return null;
    if (!loop_legality.cleanValue(root) or ir.flagsToBits(root.flags) != 0) return null;
    switch (root.op) {
        .xor => {
            if (root.operands.len != 2) return null;
            const a = root.operands[0];
            const b = root.operands[1];
            if (matchShiftStep(a, state, width)) |direction| {
                if (matchStepDelta(b, state, width, direction)) |poly| {
                    return .{ .direction = direction, .poly = poly };
                }
            }
            if (matchShiftStep(b, state, width)) |direction| {
                if (matchStepDelta(a, state, width, direction)) |poly| {
                    return .{ .direction = direction, .poly = poly };
                }
            }
            return null;
        },
        .select => {
            if (root.operands.len != 3) return null;
            const cond = root.operands[0];
            const if_true = root.operands[1];
            const if_false = root.operands[2];
            var shifted: ?*Value = null;
            var direction: Direction = undefined;
            if (matchShiftStep(if_true, state, width)) |dir| {
                shifted = if_true;
                direction = dir;
            } else if (matchShiftStep(if_false, state, width)) |dir| {
                shifted = if_false;
                direction = dir;
            }
            const base = shifted orelse return null;
            const cond_when_set = matchBitCond(cond, state, width, direction) orelse return null;
            const conditional_arm = if (cond_when_set) if_true else if_false;
            const plain_arm = if (cond_when_set) if_false else if_true;
            if (plain_arm != base) return null;
            const poly = xorPoly(base, conditional_arm, state) orelse return null;
            return .{ .direction = direction, .poly = poly };
        },
        else => return null,
    }
}

const CrcMatch = struct {
    shape: LoopShape,
    iv_param: *Value,
    state_param: *Value,
    iv_init: *Value,
    state_init: *Value,
    direction: Direction,
    poly: u64,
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
        const matched = matchCrcLoop(func, loop, &loops, &dom, blocks_by_id) orelse continue;
        if (!try rewriteCrc(func, temp, matched)) continue;
        try edit.rebuildPreds(func);
        return true;
    }
    return false;
}

fn matchCrcLoop(
    func: *Function,
    loop: *const Loop,
    loops: *const Loops,
    dom: *const dominators.Dominators,
    blocks_by_id: []?*Block,
) ?CrcMatch {
    const shape = pattern.matchLoopShape(func, loop, loops, dom, blocks_by_id) orelse return null;
    const header = shape.header;
    if (header.params.items.len != 2) return null;
    if (shape.outside_edge.args.len != 2) return null;
    const backedge = pattern.backedgeForHeader(func, header, loop) orelse return null;

    const unwrapped = loop_legality.unwrapCondition(shape.header_term.operands[0], header) orelse return null;
    const condition = unwrapped.condition;
    if (condition.block != header) return null;
    const inner_pred = switch (condition.extra) {
        .cmp => |cmp| cmp,
        else => return null,
    };
    const raw_pred = if (unwrapped.invert) loop_legality.negatePred(inner_pred) else inner_pred;
    var effective_pred = if (shape.continue_on_true) raw_pred else loop_legality.negatePred(raw_pred);
    if (condition.operands.len != 2) return null;
    const lhs = condition.operands[0];
    const rhs = condition.operands[1];

    var iv_param: *Value = undefined;
    var bound_value: *Value = undefined;
    if (pattern.isHeaderParam(header, lhs) and rhs.op == .const_int) {
        iv_param = lhs;
        bound_value = rhs;
    } else if (pattern.isHeaderParam(header, rhs) and lhs.op == .const_int) {
        iv_param = rhs;
        bound_value = lhs;
        effective_pred = loop_legality.flipPred(effective_pred);
    } else return null;
    if (effective_pred != .ult and effective_pred != .slt) return null;
    if (!iv_param.ty.isInt() or !bound_value.ty.eql(iv_param.ty)) return null;
    if (pattern.constU64(bound_value) != 8) return null;
    const iv_index: usize = iv_param.param_index;
    if (iv_index >= header.params.items.len or header.params.items[iv_index] != iv_param) return null;
    const state_param = header.params.items[1 - iv_index];
    if (!state_param.ty.isInt()) return null;
    const width = state_param.ty.bits;
    if (width != 8 and width != 16 and width != 32 and width != 64) return null;
    if (!loop_legality.cleanValue(state_param)) return null;
    const state_index: usize = state_param.param_index;
    if (state_index >= header.params.items.len or header.params.items[state_index] != state_param) return null;

    const iv_init = shape.outside_edge.args[iv_index] orelse return null;
    const state_init = shape.outside_edge.args[state_index] orelse return null;
    if (!iv_init.ty.eql(iv_param.ty) or pattern.constU64(iv_init) != 0) return null;
    if (state_init.secret or state_init.frame_state.len != 0 or state_init.trap_code != 0) return null;

    const iv_next = backedge.args[iv_index] orelse return null;
    const state_next = backedge.args[state_index] orelse return null;
    if (!matchesCounterIncrement(iv_param, iv_next)) return null;
    const step = matchBitStep(state_next, state_param, width) orelse return null;
    if (!loop_legality.cleanValue(state_next)) return null;
    const masked_poly = step.poly & pattern.widthMask(width);
    if (masked_poly == 0) return null;

    const replaceable = [_]*Value{state_param};
    if (!pattern.exitArgsReplaceable(shape.exit_edge, loop, &replaceable)) return null;
    if (!pattern.outsideUsesReplaceable(func, loop, &replaceable)) return null;

    return .{
        .shape = shape,
        .iv_param = iv_param,
        .state_param = state_param,
        .iv_init = iv_init,
        .state_init = state_init,
        .direction = step.direction,
        .poly = masked_poly,
    };
}

fn matchesCounterIncrement(iv_param: *Value, iv_next: *Value) bool {
    if (iv_next.op != .add or !iv_next.ty.eql(iv_param.ty)) return false;
    if (!loop_legality.cleanValue(iv_next) or ir.flagsToBits(iv_next.flags) != 0) return false;
    if (iv_next.operands.len != 2) return false;
    if (iv_next.operands[0] == iv_param and pattern.constIsOne(iv_next.operands[1]) and iv_next.operands[1].ty.eql(iv_param.ty)) return true;
    if (iv_next.operands[1] == iv_param and pattern.constIsOne(iv_next.operands[0]) and iv_next.operands[0].ty.eql(iv_param.ty)) return true;
    return false;
}

fn buildCrcTable(temp: std.mem.Allocator, width: u16, poly: u64, direction: Direction) std.mem.Allocator.Error![]u8 {
    const bytes_per: usize = width / 8;
    const mask = pattern.widthMask(width);
    const top_bit: u64 = if (width == 64) @as(u64, 1) << 63 else @as(u64, 1) << @intCast(width - 1);
    const table = try temp.alloc(u8, 256 * bytes_per);
    var byte_index: usize = 0;
    while (byte_index < 256) : (byte_index += 1) {
        var state: u64 = if (direction == .right)
            @intCast(byte_index)
        else
            @as(u64, @intCast(byte_index)) << @intCast(width - 8);
        var round: usize = 0;
        while (round < 8) : (round += 1) {
            if (direction == .right) {
                const bit = state & 1;
                state = (state >> 1) ^ (if (bit != 0) poly else 0);
            } else {
                const bit = state & top_bit;
                state = ((state << 1) & mask) ^ (if (bit != 0) poly else 0);
            }
        }
        const offset = byte_index * bytes_per;
        var byte_pos: usize = 0;
        while (byte_pos < bytes_per) : (byte_pos += 1) {
            const shift: u6 = @intCast(byte_pos * 8);
            table[offset + byte_pos] = @truncate(state >> shift);
        }
    }
    return table;
}

fn globalForCrcTable(
    func: *Function,
    temp: std.mem.Allocator,
    width: u16,
    poly: u64,
    direction: Direction,
) std.mem.Allocator.Error!?*ir.Global {
    const bytes_per: usize = width / 8;
    const table = try buildCrcTable(temp, width, poly, direction);
    defer temp.free(table);

    const ctx = func.module.ctx;
    const i8_ty = try pattern.intType(func, 8);
    const table_ty = ctx.typeVector(@intCast(table.len), i8_ty, false) catch return error.OutOfMemory;
    const dir_text: []const u8 = if (direction == .right) "r" else "l";
    const name = try std.fmt.allocPrint(temp, "__ingot_crc_{d}_{x}_{s}", .{ width, poly, dir_text });
    defer temp.free(name);

    if (func.module.global_map.get(name)) |existing| {
        if (!existing.is_const or existing.is_extern or existing.linkage != .local) return null;
        if (existing.alignment != bytes_per or !existing.ty.eql(table_ty)) return null;
        const init = existing.init orelse return null;
        if (init.len != table.len or !std.mem.eql(u8, init, table)) return null;
        return existing;
    }

    const global = func.module.createGlobal(name, table_ty, false) catch return error.OutOfMemory;
    global.is_const = true;
    global.linkage = .local;
    global.alignment = @intCast(bytes_per);
    global.init = ctx.alloc.dupe(u8, table) catch return error.OutOfMemory;
    return global;
}

fn rewriteCrc(func: *Function, temp: std.mem.Allocator, matched: CrcMatch) std.mem.Allocator.Error!bool {
    const ctx = func.module.ctx;
    const alloc = ctx.alloc;
    const width = matched.state_param.ty.bits;
    const state_ty = matched.state_param.ty;
    const bytes_per: usize = width / 8;

    const table_global = (try globalForCrcTable(func, temp, width, matched.poly, matched.direction)) orelse return false;

    const entry = try func.createBlock(null);
    const exit_block = matched.shape.exit_edge.block;
    const loc = matched.shape.header_term.source_loc;
    var builder = Builder{ .func = func, .block = entry, .before = null };
    const ptr_ty = ctx.typePtr(0) catch return error.OutOfMemory;
    const i64_ty = try pattern.intType(func, 64);

    const addr = try builder.emit(.global_addr, ptr_ty, &.{}, .{ .global = table_global }, loc);
    var index_value: *Value = matched.state_init;
    if (width == 8) {
        index_value = matched.state_init;
    } else if (matched.direction == .right) {
        const mask_value = try builder.constant(state_ty, 0xff, loc);
        index_value = try builder.binary(.and_, state_ty, matched.state_init, mask_value, loc);
    } else {
        const shift_value = try builder.constant(state_ty, width - 8, loc);
        index_value = try builder.binary(.lshr, state_ty, matched.state_init, shift_value, loc);
    }

    var offset_value: *Value = index_value;
    if (state_ty.bits < 64) {
        offset_value = try builder.emit(.zext, i64_ty, &.{index_value}, .none, loc);
    }
    if (bytes_per > 1) {
        const scale_value = try builder.constant(i64_ty, bytes_per, loc);
        offset_value = try builder.binary(.mul, i64_ty, offset_value, scale_value, loc);
    }
    const table_ptr = try builder.emit(.ptradd, ptr_ty, &.{ addr, offset_value }, .none, loc);
    const memory_info = ir.MemoryInfo{
        .alignment = @intCast(bytes_per),
        .volatile_ = false,
        .alias_class = 0,
        .scope = 0,
        .scope_kind = .none,
    };
    const table_value = try builder.emit(.load, state_ty, &.{table_ptr}, .{ .memory = memory_info }, loc);

    var new_state = table_value;
    if (width >= 16) {
        const eight = try builder.constant(state_ty, 8, loc);
        const shift_op: ir.Op = if (matched.direction == .right) .lshr else .shl;
        const shifted = try builder.binary(shift_op, state_ty, matched.state_init, eight, loc);
        new_state = try builder.binary(.xor, state_ty, shifted, table_value, loc);
    }

    const new_args = try alloc.alloc(?*Value, matched.shape.exit_edge.args.len);
    for (matched.shape.exit_edge.args, 0..) |maybe, index| {
        const arg = maybe orelse unreachable;
        if (arg == matched.state_param) {
            new_args[index] = new_state;
        } else {
            new_args[index] = arg;
        }
    }

    pattern.replaceOutsideUses(func, matched.shape.loop, matched.state_param, new_state);
    const empty_args = try pattern.zeroArgs(func);
    matched.shape.outside_edge.* = .{ .block = entry, .args = empty_args };
    try builder.branch(.{ .block = exit_block, .args = new_args }, loc);

    const marker = try std.fmt.allocPrint(alloc, "{s}_{d}", .{ pattern.marker_prefix, matched.shape.header.id });
    matched.shape.header.name = marker;
    return true;
}
