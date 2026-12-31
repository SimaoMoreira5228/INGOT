const std = @import("std");
const ir = @import("../../ir/mod.zig");
const int_arith = @import("../../ir/int_arith.zig");
const loops_mod = @import("../../analysis/loops.zig");
const dominators = @import("../../analysis/dominators.zig");
const edit = @import("../../ir/edit.zig");

const Value = ir.Value;
const Block = ir.Block;
const Type = ir.Type;
const Edge = ir.Edge;

const OutsideEdge = struct {
    edge: *Edge,
    pred: *Block,
    initial: *Value,
};

const Replaced = struct {
    temp: std.mem.Allocator,
    forwards: ir.Forwarding = .{},
};

pub fn reduceStrength(temp: std.mem.Allocator, func: *ir.Function) !bool {
    if (func.entry == null) return false;

    var changed = false;
    var replaced: Replaced = .{ .temp = temp };
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| {
            const next = value.next;
            replaced.forwards.resolveSlots(value.operands);
            if (try reduceConstantOp(func, &replaced, block, value)) changed = true;
            cur = next;
        }
    }
    replaced.forwards.apply(func);

    const derived = try reduceInductionMuls(temp, func);
    changed = changed or derived;
    return changed;
}

fn reduceConstantOp(func: *ir.Function, replaced: *Replaced, block: *Block, value: *Value) !bool {
    if (!value.ty.isInt()) return false;
    if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return false;
    var flags = value.flags;
    if (value.op == .sdiv or value.op == .udiv) flags.exact = false;
    // NOTE: a shift without the wrap flags is defined wherever the flagged multiply was.
    if (value.op == .mul) {
        flags.nsw = false;
        flags.nuw = false;
    }
    if (ir.flagsToBits(flags) != 0) return false;
    if (value.operands.len != 2) return false;
    if (!value.operands[0].ty.eql(value.ty) or !value.operands[1].ty.eql(value.ty)) return false;

    switch (value.op) {
        .mul => return try reduceMul(func, block, value),
        .udiv => return try reduceUdiv(func, replaced, block, value),
        .urem => return try reduceUrem(func, block, value),
        .sdiv => return try reduceSdiv(func, replaced, block, value),
        .srem => return try reduceSrem(func, replaced, block, value),
        .lshr => return try reduceFieldExtract(func, block, value),
        else => return false,
    }
}

fn reduceMul(func: *ir.Function, block: *Block, value: *Value) !bool {
    var x: *Value = undefined;
    var factor: *Value = undefined;
    if (isConst(value.operands[1])) {
        x = value.operands[0];
        factor = value.operands[1];
    } else if (isConst(value.operands[0])) {
        x = value.operands[1];
        factor = value.operands[0];
    } else {
        return false;
    }
    const bytes = constBytes(factor) orelse return false;
    const shift = int_arith.pow2Log2(value.ty, bytes) orelse return false;
    if (shift >= value.ty.bits) return false;

    const shift_const = try emitShiftConst(func, block, value, value.ty, shift);
    try rewriteBinary(func, value, .shl, x, shift_const);
    return true;
}

fn reduceUdiv(func: *ir.Function, replaced: *Replaced, block: *Block, value: *Value) !bool {
    if (!isConst(value.operands[1])) return false;
    const divisor = value.operands[1];
    const bytes = constBytes(divisor) orelse return false;
    const shift = int_arith.pow2Log2(value.ty, bytes) orelse return reduceUdivOther(func, replaced, block, value);
    if (shift >= value.ty.bits) return false;

    const shift_const = try emitShiftConst(func, block, value, value.ty, shift);
    const exact = value.flags.exact;
    try rewriteBinary(func, value, .lshr, value.operands[0], shift_const);
    value.flags.exact = exact;
    return true;
}

// NOTE: a left shift undone by the same logical right shift only clears the top bits.
fn reduceFieldExtract(func: *ir.Function, block: *Block, value: *Value) !bool {
    const inner = value.operands[0];
    if (inner.op != .shl or inner.secret or inner.frame_state.len != 0 or ir.flagsToBits(inner.flags) != 0) return false;
    if (value.ty.bits > 64 or !isConst(value.operands[1]) or !isConst(inner.operands[1])) return false;
    const amount = ir.intConstToU64(constBytes(value.operands[1]).?) orelse return false;
    if (ir.intConstToU64(constBytes(inner.operands[1]).?) != amount) return false;
    if (amount == 0 or amount >= value.ty.bits) return false;

    const kept = @as(u64, std.math.maxInt(u64)) >> @intCast(64 - value.ty.bits + amount);
    const mask = try emitNumber(func, block, value, value.ty, kept);
    try rewriteBinary(func, value, .and_, inner.operands[0], mask);
    return true;
}

fn positiveDivisor(value: *const Value) ?u64 {
    const bits = value.ty.bits;
    if (bits < 2 or bits > 64 or !isConst(value.operands[1])) return null;
    const divisor = ir.intConstToU64(constBytes(value.operands[1]).?) orelse return null;
    if (divisor == 0 or divisor >> @intCast(bits - 1) != 0) return null;
    return divisor;
}

fn emitNumber(func: *ir.Function, block: *Block, before: *Value, ty: *const Type, number: i128) !*Value {
    const bytes = ir.intConstFromI128(func.module.ctx.alloc, ty, number) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable,
    };
    return emitConst(func, block, before, ty, bytes);
}

fn emit(
    func: *ir.Function,
    block: *Block,
    before: *Value,
    op: ir.Op,
    ty: *const Type,
    operands: []const *Value,
) !*Value {
    const value = try func.newValue(op, ty, operands, .{}, .none);
    value.source_loc = before.source_loc;
    edit.insertBefore(block, before, value);
    return value;
}

fn replace(replaced: *Replaced, block: *Block, value: *Value, with: *Value) !void {
    try replaced.forwards.put(replaced.temp, value, with);
    edit.removeInstruction(block, value);
}

fn emitBias(func: *ir.Function, block: *Block, value: *Value, x: *Value, shift: u32) !*Value {
    const ty = value.ty;
    const top = try emitNumber(func, block, value, ty, ty.bits - 1);
    const sign = try emit(func, block, value, .ashr, ty, &.{ x, top });
    const keep = try emitNumber(func, block, value, ty, ty.bits - shift);
    const bias = try emit(func, block, value, .lshr, ty, &.{ sign, keep });
    return emit(func, block, value, .add, ty, &.{ x, bias });
}

fn reduceSdiv(func: *ir.Function, replaced: *Replaced, block: *Block, value: *Value) !bool {
    const divisor = positiveDivisor(value) orelse return false;
    const ty = value.ty;
    const x = value.operands[0];
    if (divisor == 1) {
        try replace(replaced, block, value, x);
        return true;
    }
    const shift: u32 = @ctz(divisor);
    const odd = divisor >> @intCast(shift);

    if (value.flags.exact) {
        var quotient = x;
        if (shift != 0) {
            const amount = try emitNumber(func, block, value, ty, shift);
            quotient = try emit(func, block, value, .ashr, ty, &.{ x, amount });
            // NOTE: a bit shifted out is a remainder, so the shift must stay poison where the division was.
            quotient.flags.exact = true;
        }
        if (odd != 1) {
            var inverse: u64 = odd;
            for (0..5) |_| inverse *%= 2 -% odd *% inverse;
            if (ty.bits < 64) inverse &= (@as(u64, 1) << @intCast(ty.bits)) - 1;
            const factor = try emitNumber(func, block, value, ty, inverse);
            quotient = try emit(func, block, value, .mul, ty, &.{ quotient, factor });
        }
        try replace(replaced, block, value, quotient);
        return true;
    }

    if (odd == 1) {
        const biased = try emitBias(func, block, value, x, shift);
        const amount = try emitNumber(func, block, value, ty, shift);
        try rewriteBinary(func, value, .ashr, biased, amount);
        return true;
    }

    if (!hasNarrowDivision(ty)) return false;
    const wide = try wideType(func);
    const log: u32 = 64 - @clz(divisor - 1);
    const top_bit: u32 = ty.bits - 1;
    const magic = (@as(u64, 1) << @intCast(top_bit + log)) / divisor + 1;
    const extended = try emit(func, block, value, .sext, wide, &.{x});
    const factor = try emitNumber(func, block, value, wide, magic);
    const product = try emit(func, block, value, .mul, wide, &.{ extended, factor });
    const amount = try emitNumber(func, block, value, wide, top_bit + log);
    const high = try emit(func, block, value, .ashr, wide, &.{ product, amount });
    const floor = try emit(func, block, value, .trunc, ty, &.{high});
    const top = try emitNumber(func, block, value, ty, top_bit);
    const negative = try emit(func, block, value, .lshr, ty, &.{ x, top });
    try rewriteBinary(func, value, .add, floor, negative);
    return true;
}

fn reduceSrem(func: *ir.Function, replaced: *Replaced, block: *Block, value: *Value) !bool {
    const divisor = positiveDivisor(value) orelse return false;
    const ty = value.ty;
    const x = value.operands[0];
    if (divisor == 1) {
        try replace(replaced, block, value, try emitNumber(func, block, value, ty, 0));
        return true;
    }
    if (divisor & (divisor - 1) == 0) {
        const biased = try emitBias(func, block, value, x, @ctz(divisor));
        const mask = try emitNumber(func, block, value, ty, -@as(i128, divisor));
        const whole = try emit(func, block, value, .and_, ty, &.{ biased, mask });
        try rewriteBinary(func, value, .sub, x, whole);
        return true;
    }
    if (!hasNarrowDivision(ty)) return false;
    const quotient = try emit(func, block, value, .sdiv, ty, &.{ x, value.operands[1] });
    if (!try reduceSdiv(func, replaced, block, quotient)) unreachable;
    const reduced = value.prev.?;
    const back = try emit(func, block, value, .mul, ty, &.{ reduced, value.operands[1] });
    try rewriteBinary(func, value, .sub, x, back);
    return true;
}

fn wideType(func: *ir.Function) !*const Type {
    return func.module.ctx.typeInt(64) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable,
    };
}

fn hasNarrowDivision(ty: *const Type) bool {
    return ty.bits == 8 or ty.bits == 16 or ty.bits == 32;
}

fn emitShift(func: *ir.Function, block: *Block, before: *Value, op: ir.Op, x: *Value, amount: u32) !*Value {
    if (amount == 0) return x;
    const count = try emitNumber(func, block, before, x.ty, amount);
    return emit(func, block, before, op, x.ty, &.{ x, count });
}

fn emitUnsignedQuotient(func: *ir.Function, block: *Block, value: *Value) !?*Value {
    const ty = value.ty;
    if (!hasNarrowDivision(ty) or !isConst(value.operands[1])) return null;
    const divisor = ir.intConstToU64(constBytes(value.operands[1]).?) orelse return null;
    if (divisor < 3 or divisor & (divisor - 1) == 0) return null;
    const x = value.operands[0];

    if (divisor >> @intCast(ty.bits - 1) != 0) {
        const bool_ty = func.module.ctx.typeInt(1) catch return error.OutOfMemory;
        const reaches = try emit(func, block, value, .icmp, bool_ty, &.{ x, value.operands[1] });
        reaches.extra = .{ .cmp = .uge };
        return try emit(func, block, value, .zext, ty, &.{reaches});
    }

    const wide = try wideType(func);
    const plan = UnsignedDivision.init(ty.bits, divisor);
    const extended = try emit(func, block, value, .zext, wide, &.{x});
    const numerator = try emitShift(func, block, value, .lshr, extended, plan.pre_shift);
    const factor = try emitNumber(func, block, value, wide, plan.magic);
    var high = try emit(func, block, value, .mul, wide, &.{ numerator, factor });
    if (plan.add_numerator) {
        const upper = try emitShift(func, block, value, .lshr, high, 32);
        high = try emit(func, block, value, .add, wide, &.{ upper, numerator });
    }
    const quotient = try emitShift(func, block, value, .lshr, high, plan.post_shift);
    return try emit(func, block, value, .trunc, ty, &.{quotient});
}

// NOTE: the quotient by a divisor that is no power of two and below half the range, in 64-bit arithmetic.
const UnsignedDivision = struct {
    pre_shift: u32 = 0,
    magic: u64,
    add_numerator: bool = false,
    post_shift: u32,

    fn init(bits: u16, divisor: u64) UnsignedDivision {
        const width: u32 = bits;
        const log: u32 = 64 - @clz(divisor - 1);
        if (width < 32) {
            return .{ .magic = roundedUp(width + log, divisor), .post_shift = width + log };
        }

        // NOTE: exact one bit early if rounding up overshoots by little enough.
        const short = roundedUp(31 + log, divisor);
        if (short * divisor - (@as(u64, 1) << @intCast(31 + log)) <= @as(u64, 1) << @intCast(log - 1)) {
            return .{ .magic = short, .post_shift = 31 + log };
        }

        const even: u32 = @ctz(divisor);
        if (even != 0) {
            const odd = divisor >> @intCast(even);
            const odd_log: u32 = 64 - @clz(odd - 1);
            const shift = width - even + odd_log;
            return .{ .pre_shift = even, .magic = roundedUp(shift, odd), .post_shift = shift };
        }

        // NOTE: the magic number has 33 bits; its top bit is added back after the multiply.
        const low = roundedUp(32 + log, divisor) - (1 << 32);
        return .{ .magic = low, .add_numerator = true, .post_shift = log };
    }

    fn roundedUp(shift: u32, divisor: u64) u64 {
        return @intCast(((@as(u128, 1) << @intCast(shift)) + divisor - 1) / divisor);
    }
};

fn reduceUdivOther(func: *ir.Function, replaced: *Replaced, block: *Block, value: *Value) !bool {
    const quotient = try emitUnsignedQuotient(func, block, value) orelse return false;
    try replace(replaced, block, value, quotient);
    return true;
}

fn reduceUrem(func: *ir.Function, block: *Block, value: *Value) !bool {
    if (!isConst(value.operands[1])) return false;
    const divisor = value.operands[1];
    const bytes = constBytes(divisor) orelse return false;
    const shift = int_arith.pow2Log2(value.ty, bytes) orelse {
        const quotient = try emitUnsignedQuotient(func, block, value) orelse return false;
        const back = try emit(func, block, value, .mul, value.ty, &.{ quotient, divisor });
        try rewriteBinary(func, value, .sub, value.operands[0], back);
        return true;
    };
    if (shift >= value.ty.bits) return false;

    const alloc = func.module.ctx.alloc;
    const mask = try int_arith.subOne(alloc, value.ty, bytes);
    const mask_const = try emitConst(func, block, value, value.ty, mask);
    try rewriteBinary(func, value, .and_, value.operands[0], mask_const);
    return true;
}

fn emitShiftConst(
    func: *ir.Function,
    block: *Block,
    before: *Value,
    ty: *const Type,
    shift: u32,
) !*Value {
    const alloc = func.module.ctx.alloc;
    const bytes = ir.intConstFromI128(alloc, ty, @intCast(shift)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable,
    };
    return try emitConst(func, block, before, ty, bytes);
}

fn emitConst(
    func: *ir.Function,
    block: *Block,
    before: *Value,
    ty: *const Type,
    bytes: []const u8,
) !*Value {
    const value = try func.newValue(.const_int, ty, &.{}, .{}, .{ .int_const = bytes });
    value.source_loc = before.source_loc;
    edit.insertBefore(block, before, value);
    return value;
}

fn rewriteBinary(
    func: *ir.Function,
    value: *Value,
    op: ir.Op,
    lhs: *Value,
    rhs: *Value,
) !void {
    const operands = try func.module.ctx.alloc.dupe(*Value, &.{ lhs, rhs });
    value.op = op;
    value.operands = operands;
    value.flags = .{};
    value.extra = .none;
}

fn reduceInductionMuls(temp: std.mem.Allocator, func: *ir.Function) !bool {
    try edit.rebuildPreds(func);

    var loops = loops_mod.Loops.compute(temp, func) catch |err| switch (err) {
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

    var changed = false;
    var replaced: Replaced = .{ .temp = temp };
    for (loops.loops) |*loop| {
        if (try reduceLoop(func, &replaced, loop, &dom, blocks_by_id)) changed = true;
    }
    replaced.forwards.apply(func);
    edit.removeValues(func, &replaced.forwards);
    return changed;
}

fn reduceLoop(
    func: *ir.Function,
    replaced: *Replaced,
    loop: *const loops_mod.Loop,
    dom: *const dominators.Dominators,
    blocks_by_id: []?*Block,
) !bool {
    const temp = replaced.temp;
    if (loop.header_id >= blocks_by_id.len) return false;
    const header = blocks_by_id[loop.header_id] orelse return false;
    if (header.last == null) return false;
    if (header == func.entry) return false;

    const original_param_count = header.params.items.len;
    if (original_param_count == 0) return false;

    var changed = false;
    var param_index: usize = 0;
    while (param_index < original_param_count) : (param_index += 1) {
        const iv = header.params.items[param_index];
        if (iv.op != .param or !iv.ty.isInt()) continue;
        if (iv.secret or iv.frame_state.len != 0 or iv.trap_code != 0) continue;

        var analysis = try analyzeInduction(replaced, func, loop, dom, blocks_by_id, header, iv, param_index) orelse continue;
        defer {
            for (analysis.groups.items) |*group| group.muls.deinit(temp);
            analysis.groups.deinit(temp);
            analysis.outside.deinit(temp);
        }

        for (analysis.groups.items) |group| {
            if (group.ty == iv.ty and int_arith.isOne(group.factor_bytes)) {
                for (group.muls.items) |mul_value| {
                    try replaced.forwards.put(temp, mul_value, iv);
                    if (mul_value.block) |mul_block| edit.removeInstruction(mul_block, mul_value);
                }
                changed = true;
                continue;
            }
            try deriveInduction(func, replaced, header, iv, analysis, group);
            changed = true;
        }
    }
    return changed;
}

// NOTE: gives the products their own induction variable, stepped by the step times the factor.
fn deriveInduction(
    func: *ir.Function,
    replaced: *Replaced,
    header: *Block,
    iv: *Value,
    analysis: InductionAnalysis,
    group: FactorGroup,
) !void {
    const derived = try header.addParam(group.ty, null);
    const index: usize = derived.param_index;

    for (analysis.outside.items) |entry| {
        const term = entry.pred.last orelse return error.InvalidEdge;
        if (index >= entry.edge.args.len) return error.InvalidEdge;
        entry.edge.args[index] = try emitProduct(func, entry.pred, term, group, iv.ty, entry.initial);
    }

    const term = analysis.backedge_pred.last orelse return error.InvalidEdge;
    const increment = try emitProduct(func, analysis.backedge_pred, term, group, iv.ty, analysis.step);
    const update = try emit(func, analysis.backedge_pred, term, analysis.update_op, group.ty, &.{ derived, increment });
    if (index >= analysis.backedge_edge.args.len) return error.InvalidEdge;
    analysis.backedge_edge.args[index] = update;

    for (group.muls.items) |mul_value| {
        try replaced.forwards.put(replaced.temp, mul_value, derived);
        if (mul_value.block) |mul_block| edit.removeInstruction(mul_block, mul_value);
    }
}

fn emitProduct(
    func: *ir.Function,
    block: *Block,
    before: *Value,
    group: FactorGroup,
    narrow: *const Type,
    value: *const Value,
) !*Value {
    const alloc = func.module.ctx.alloc;
    const bytes = constBytes(value) orelse unreachable;
    const wide = if (group.ty == narrow) bytes else try signExtended(alloc, narrow, group.ty, bytes);
    const product = try int_arith.mulMod(alloc, group.ty, group.factor_bytes, wide);
    return emitConst(func, block, before, group.ty, product);
}

fn signExtended(alloc: std.mem.Allocator, narrow: *const Type, wide: *const Type, bytes: []const u8) ![]u8 {
    const out = try alloc.alloc(u8, wide.sizeBytes());
    const sign = narrow.bits - 1;
    const negative = bytes[sign / 8] >> @intCast(sign % 8) & 1 != 0;
    for (0..wide.bits) |bit| {
        const set = if (bit < narrow.bits) bytes[bit / 8] >> @intCast(bit % 8) & 1 != 0 else negative;
        if (bit % 8 == 0) out[bit / 8] = 0;
        if (set) out[bit / 8] |= @as(u8, 1) << @intCast(bit % 8);
    }
    return out;
}

const FactorGroup = struct {
    // NOTE: wider than the induction variable when the products multiply its sign extension.
    ty: *const Type,
    factor_bytes: []const u8,
    muls: std.ArrayList(*Value),
};

const InductionAnalysis = struct {
    outside: std.ArrayList(OutsideEdge),
    groups: std.ArrayList(FactorGroup),
    backedge_edge: *Edge,
    backedge_pred: *Block,
    update_op: ir.Op,
    step: *Value,
};

fn analyzeInduction(
    replaced: *Replaced,
    func: *ir.Function,
    loop: *const loops_mod.Loop,
    dom: *const dominators.Dominators,
    blocks_by_id: []?*Block,
    header: *Block,
    iv: *Value,
    param_index: usize,
) !?InductionAnalysis {
    const temp = replaced.temp;
    var outside: std.ArrayList(OutsideEdge) = .empty;
    errdefer outside.deinit(temp);
    var backedge_edge: ?*Edge = null;
    var backedge_pred: ?*Block = null;

    for (header.preds.items) |pred| {
        const term = pred.block.last orelse return cleanupOutside(&outside, temp);
        const edge = func.edgePtr(term, pred.edge) orelse return cleanupOutside(&outside, temp);
        if (edge.block != header) return cleanupOutside(&outside, temp);
        if (param_index >= edge.args.len) return cleanupOutside(&outside, temp);
        replaced.forwards.resolveArgs(edge.args);
        if (loops_mod.contains(loop, pred.block.id)) {
            if (backedge_edge != null) return cleanupOutside(&outside, temp);
            if (!dom.dominatesId(header.id, pred.block.id)) return cleanupOutside(&outside, temp);
            backedge_edge = edge;
            backedge_pred = pred.block;
        } else {
            const arg = edge.args[param_index] orelse return cleanupOutside(&outside, temp);
            if (!isConst(arg)) return cleanupOutside(&outside, temp);
            if (!arg.ty.eql(iv.ty)) return cleanupOutside(&outside, temp);
            try outside.append(temp, .{ .edge = edge, .pred = pred.block, .initial = arg });
        }
    }

    if (outside.items.len == 0) return cleanupOutside(&outside, temp);
    const back_edge = backedge_edge orelse return cleanupOutside(&outside, temp);
    const back_pred = backedge_pred orelse return cleanupOutside(&outside, temp);
    const back_arg = back_edge.args[param_index] orelse return cleanupOutside(&outside, temp);

    replaced.forwards.resolveSlots(back_arg.operands);
    const update = matchInductionUpdate(back_arg, iv) orelse return cleanupOutside(&outside, temp);
    const step_bytes = constBytes(update.step) orelse return cleanupOutside(&outside, temp);
    if (!update.step.ty.eql(iv.ty)) return cleanupOutside(&outside, temp);
    if (int_arith.allZero(step_bytes)) return cleanupOutside(&outside, temp);

    var groups: std.ArrayList(FactorGroup) = .empty;
    errdefer {
        for (groups.items) |*group| group.muls.deinit(temp);
        groups.deinit(temp);
    }

    for (loop.blocks) |block_id| {
        if (block_id >= blocks_by_id.len) continue;
        const block = blocks_by_id[block_id] orelse continue;
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            replaced.forwards.resolveSlots(value.operands);
            const factor = matchInductionMul(value, iv, update.wraps) orelse continue;
            const factor_bytes = constBytes(factor) orelse continue;
            if (int_arith.allZero(factor_bytes)) continue;

            var found: ?usize = null;
            for (groups.items, 0..) |group, index| {
                if (group.ty == value.ty and std.mem.eql(u8, group.factor_bytes, factor_bytes)) {
                    found = index;
                    break;
                }
            }
            if (found) |index| {
                try groups.items[index].muls.append(temp, value);
            } else {
                var muls: std.ArrayList(*Value) = .empty;
                try muls.append(temp, value);
                try groups.append(temp, .{ .ty = value.ty, .factor_bytes = factor_bytes, .muls = muls });
            }
        }
    }

    if (groups.items.len == 0) {
        for (groups.items) |*group| group.muls.deinit(temp);
        groups.deinit(temp);
        return cleanupOutside(&outside, temp);
    }

    return .{
        .outside = outside,
        .groups = groups,
        .backedge_edge = back_edge,
        .backedge_pred = back_pred,
        .update_op = update.op,
        .step = update.step,
    };
}

fn cleanupOutside(outside: *std.ArrayList(OutsideEdge), temp: std.mem.Allocator) ?InductionAnalysis {
    outside.deinit(temp);
    return null;
}

const InductionUpdate = struct {
    op: ir.Op,
    step: *Value,
    // NOTE: false when the step is `nsw`, so that sign extending distributes over it.
    wraps: bool,
};

fn matchInductionUpdate(value: *Value, iv: *Value) ?InductionUpdate {
    if (value.op != .add and value.op != .sub) return null;
    if (!value.ty.isInt() or !value.ty.eql(iv.ty)) return null;
    if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return null;
    if (value.operands.len != 2) return null;

    const step = if (value.operands[0] == iv)
        value.operands[1]
    else if (value.op == .add and value.operands[1] == iv)
        value.operands[0]
    else
        return null;
    if (!isConst(step)) return null;
    return .{ .op = value.op, .step = step, .wraps = !value.flags.nsw };
}

// NOTE: the factor of `iv * c`, or of `sext(iv) * c` when the induction variable cannot wrap.
fn matchInductionMul(value: *Value, iv: *Value, wraps: bool) ?*Value {
    if (value.op != .mul) return null;
    if (value.block == null) return null;
    if (!value.ty.isInt()) return null;
    if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return null;
    if (ir.flagsToBits(value.flags) != 0) return null;
    if (value.operands.len != 2) return null;

    for ([2][2]usize{ .{ 0, 1 }, .{ 1, 0 } }) |order| {
        const variable = value.operands[order[0]];
        const factor = value.operands[order[1]];
        if (!isConst(factor)) continue;
        if (variable == iv) return factor;
        const extended = variable.op == .sext and variable.operands[0] == iv and !variable.secret;
        if (extended and !wraps) return factor;
    }
    return null;
}

fn isConst(value: *const Value) bool {
    if (value.op != .const_int) return false;
    if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return false;
    return constBytes(value) != null;
}

fn constBytes(value: *const Value) ?[]const u8 {
    return switch (value.extra) {
        .int_const => |bytes| bytes,
        else => null,
    };
}
