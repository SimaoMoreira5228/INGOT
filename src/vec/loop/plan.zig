const std = @import("std");
const ir = @import("../../ir/mod.zig");
const int_arith = @import("../../ir/int_arith.zig");
const loops_mod = @import("../../analysis/loops.zig");
const dominators = @import("../../analysis/dominators.zig");
const unroll = @import("../../opt/loop/unroll.zig");
const loop_memory = @import("memory.zig");
const vec_unit = @import("vec_unit");
const vec_query = @import("../query.zig");

const legality = @import("legality.zig");
const unwrapCondition = legality.unwrapCondition;
const negatePred = legality.negatePred;
const flipPred = legality.flipPred;
const isHeaderParam = legality.isHeaderParam;
const cleanValue = legality.cleanValue;
const flagsEmpty = legality.flagsEmpty;
const reductionOpLegal = legality.reductionOpLegal;
const reductionOpLegalForElem = legality.reductionOpLegalForElem;
const dataOpAllowed = legality.dataOpAllowed;
const dataArity = legality.dataArity;
const countUsesInLoop = legality.countUsesInLoop;
const containsBlockId = legality.containsBlockId;
const hasOutsideUseOfBodyValue = legality.hasOutsideUseOfBodyValue;
const collectLive = legality.collectLive;
const markAddressChain = legality.markAddressChain;
const addressValueOnlyUsedForAddresses = legality.addressValueOnlyUsedForAddresses;

const Value = ir.Value;
const Block = ir.Block;
const Edge = ir.Edge;
const Type = ir.Type;
const Function = ir.Function;
const Loop = loops_mod.Loop;
const Loops = loops_mod.Loops;
const Dominators = dominators.Dominators;
const CmpPred = ir.CmpPred;

const max_lanes: u32 = 32;

pub const ParamRole = union(enum) {
    iv,
    reduction: usize,
    invariant: *Value,
};

pub const Reduction = struct {
    header_index: usize,
    header_param: *Value,
    op: ir.Op,
    flags: ir.Flags,
    operand: *Value,
    update_value: *Value,
};

pub const Step = union(enum) {
    load: usize,
    store: usize,
    data: *Value,
    reduction: usize,
};

pub const Plan = struct {
    header: *Block,
    body: *Block,
    latch: ?*Block,
    outside_edge: *Edge,
    backedge_edge: *Edge,
    header_term: *Value,
    condition_ty: *const Type,
    iv: *Value,
    iv_index: usize,
    bound: *Value,
    pred: CmpPred,
    initial_iv: *Value,
    initial_args: []?*Value,
    roles: []ParamRole,
    elem_ty: *const Type,
    elem_size: u32,
    vec_ty: *const Type,
    lanes: u32,
    lane: vec_unit.Lane,
    reductions: []Reduction,
    accesses: []loop_memory.ResolvedAccess,
    steps: []Step,
    splat_operands: []*Value,
    needs_guard: bool,
};

pub fn analyze(
    temp: std.mem.Allocator,
    func: *Function,
    loop: *const Loop,
    loops: *const Loops,
    dom: *const Dominators,
    blocks_by_id: []?*Block,
    unit: *const vec_unit.VecUnit,
) std.mem.Allocator.Error!?Plan {
    if (loop.blocks.len < 2 or loop.blocks.len > 3) return null;
    for (loops.loops) |other| {
        if (other.header_id == loop.header_id) continue;
        if (loops_mod.contains(loop, other.header_id)) return null;
    }

    if (loop.header_id >= blocks_by_id.len) return null;
    const header = blocks_by_id[loop.header_id] orelse return null;
    if (header == func.entry) return null;

    for (loop.blocks) |block_id| {
        if (block_id >= blocks_by_id.len) return null;
        const block = blocks_by_id[block_id] orelse return null;
        if (!dom.dominatesId(header.id, block.id)) return null;
        if (block.name) |name| {
            if (std.mem.startsWith(u8, name, loop_memory.marker_prefix)) return null;
            if (std.mem.startsWith(u8, name, "__ingot_runtime_unroll")) return null;
        }
        for (block.params.items) |param| {
            if (param.ty.isVector()) return null;
        }
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op == .safepoint_poll) return null;
            if (value.ty.isVector()) return null;
        }
    }

    var outside_edge: ?*Edge = null;
    var backedge_edge: ?*Edge = null;
    for (header.preds.items) |pred| {
        const term = pred.block.last orelse return null;
        const edge = func.edgePtr(term, pred.edge) orelse return null;
        if (edge.block != header) return null;
        if (loops_mod.contains(loop, pred.block.id)) {
            if (backedge_edge != null) return null;
            backedge_edge = edge;
        } else {
            if (outside_edge != null) return null;
            outside_edge = edge;
        }
    }
    const outside = outside_edge orelse return null;
    const backedge = backedge_edge orelse return null;
    if (header.params.items.len == 0) return null;
    if (outside.args.len != header.params.items.len) return null;
    if (backedge.args.len != header.params.items.len) return null;
    for (outside.args) |maybe| {
        if (maybe == null) return null;
    }
    for (backedge.args) |maybe| {
        if (maybe == null) return null;
    }

    const header_term = header.last orelse return null;
    if (header_term.op != .brif or header_term.operands.len != 1) return null;
    const header_info = switch (header_term.extra) {
        .brif => |info| info,
        else => return null,
    };
    const then_in = loops_mod.contains(loop, header_info.then_edge.block.id);
    const else_in = loops_mod.contains(loop, header_info.else_edge.block.id);
    if (then_in == else_in) return null;

    const continue_on_true = then_in;
    const continuation_edge = if (then_in) &header_info.then_edge else &header_info.else_edge;
    const exit_edge = if (then_in) &header_info.else_edge else &header_info.then_edge;
    if (loops_mod.contains(loop, exit_edge.block.id)) return null;

    const unwrapped = unwrapCondition(header_term.operands[0], header) orelse return null;
    const condition = unwrapped.condition;
    const inner_pred = switch (condition.extra) {
        .cmp => |cmp| cmp,
        else => return null,
    };
    const raw_pred = if (unwrapped.invert) negatePred(inner_pred) else inner_pred;
    const lhs = condition.operands[0];
    const rhs = condition.operands[1];

    var iv: *Value = undefined;
    var bound: *Value = undefined;
    var iv_on_left = false;
    if (isHeaderParam(lhs, header) and !unroll.definedInLoop(rhs, loop)) {
        iv = lhs;
        bound = rhs;
        iv_on_left = true;
    } else if (isHeaderParam(rhs, header) and !unroll.definedInLoop(lhs, loop)) {
        iv = rhs;
        bound = lhs;
        iv_on_left = false;
    } else {
        return null;
    }
    if (!iv.ty.isInt() or !bound.ty.eql(iv.ty)) return null;
    if (iv.ty.bits != 32 and iv.ty.bits != 64) return null;
    if (!cleanValue(bound)) return null;
    if (bound.block) |bound_block| {
        if (!dom.dominatesId(bound_block.id, header.id)) return null;
    }

    var pred = if (continue_on_true) raw_pred else negatePred(raw_pred);
    if (!iv_on_left) pred = flipPred(pred);
    if (pred != .slt and pred != .sle and pred != .ult and pred != .ule) return null;

    const iv_index = iv.param_index;
    if (iv_index >= header.params.items.len or header.params.items[iv_index] != iv) return null;
    const initial_iv = outside.args[iv_index] orelse return null;
    if (!unroll.isConstOp(initial_iv) or !initial_iv.ty.eql(iv.ty)) return null;

    const back_iv = backedge.args[iv_index] orelse return null;
    if (back_iv.op != .add or !back_iv.ty.eql(iv.ty)) return null;
    if (!cleanValue(back_iv) or !flagsEmpty(back_iv)) return null;
    if (back_iv.operands.len != 2) return null;
    if (back_iv.block == null or !loops_mod.contains(loop, back_iv.block.?.id)) return null;
    var step: ?*Value = null;
    if (back_iv.operands[0] == iv and unroll.isConstOp(back_iv.operands[1])) {
        step = back_iv.operands[1];
    } else if (back_iv.operands[1] == iv and unroll.isConstOp(back_iv.operands[0])) {
        step = back_iv.operands[0];
    }
    const step_value = step orelse return null;
    if (!step_value.ty.eql(iv.ty)) return null;
    const step_bytes = unroll.constBytes(step_value) orelse return null;
    if (!int_arith.isOne(step_bytes)) return null;

    const body = continuation_edge.block;
    if (body == header) return null;
    if (body.params.items.len != 0) return null;
    if (continuation_edge.args.len != 0) return null;
    const body_term = body.last orelse return null;
    if (body_term.op != .br) return null;
    const body_br = switch (body_term.extra) {
        .br => |edge| edge,
        else => return null,
    };

    var latch: ?*Block = null;
    var backedge_pred = body;
    if (body_br.block == header) {
        if (loop.blocks.len != 2) return null;
        backedge_pred = body;
    } else {
        if (loop.blocks.len != 3) return null;
        const candidate = body_br.block;
        if (candidate == header or candidate == body) return null;
        if (!loops_mod.contains(loop, candidate.id)) return null;
        if (candidate.params.items.len != 0) return null;
        const candidate_term = candidate.last orelse return null;
        if (candidate_term.op != .br) return null;
        const candidate_br = switch (candidate_term.extra) {
            .br => |edge| edge,
            else => return null,
        };
        if (candidate_br.block != header) return null;
        if (candidate.preds.items.len != 1 or candidate.preds.items[0].block != body) return null;
        latch = candidate;
        backedge_pred = candidate;
        if (body_br.block != candidate) return null;
    }
    if (body.preds.items.len != 1 or body.preds.items[0].block != header) return null;
    if (backedge_pred != body and backedge_pred != latch.?) return null;
    if (loop.blocks.len == 2) {
        if (!containsBlockId(loop.blocks, header.id) or !containsBlockId(loop.blocks, body.id)) return null;
    } else {
        if (!containsBlockId(loop.blocks, header.id) or
            !containsBlockId(loop.blocks, body.id) or
            !containsBlockId(loop.blocks, latch.?.id)) return null;
    }
    if (latch) |latch_block| {
        for (latch_block.preds.items) |pred_item| {
            if (pred_item.block != body) return null;
        }
        if (latch_block.last == null or latch_block.last.?.op != .br) return null;
    }

    const initial_args = try temp.alloc(?*Value, header.params.items.len);
    @memcpy(initial_args, outside.args);

    const roles = try temp.alloc(ParamRole, header.params.items.len);
    @memset(roles, ParamRole{ .iv = {} });
    roles[iv_index] = .iv;

    var reductions: std.ArrayList(Reduction) = .empty;
    for (header.params.items, 0..) |param, index| {
        if (index == iv_index) continue;
        if (!cleanValue(param)) return null;
        const back_arg = backedge.args[index] orelse return null;
        if (back_arg == param) {
            roles[index] = .{ .invariant = initial_args[index].? };
            continue;
        }
        if (back_arg.block == null or back_arg.block.? != body) return null;
        if (!cleanValue(back_arg)) return null;
        if (!reductionOpLegal(back_arg.op, back_arg.ty, back_arg.flags)) return null;
        if (back_arg.operands.len != 2) return null;
        if (!back_arg.ty.eql(param.ty)) return null;
        const operand = if (back_arg.operands[0] == param)
            back_arg.operands[1]
        else if (back_arg.operands[1] == param)
            back_arg.operands[0]
        else
            return null;
        if (operand == param) return null;
        const reduction_index = reductions.items.len;
        roles[index] = .{ .reduction = reduction_index };
        try reductions.append(temp, .{
            .header_index = index,
            .header_param = param,
            .op = back_arg.op,
            .flags = back_arg.flags,
            .operand = operand,
            .update_value = back_arg,
        });
    }

    for (header.params.items, 0..) |param, index| {
        if (index == iv_index) continue;
        const count = try countUsesInLoop(func, loop, header, param);
        switch (roles[index]) {
            .reduction => |ri| {
                if (count != 1) return null;
                const red = reductions.items[ri];
                if (red.update_value.operands[0] != param and red.update_value.operands[1] != param) return null;
                const update_uses = try countUsesInLoop(func, loop, header, red.update_value);
                if (update_uses != 1) return null;
            },
            .invariant => {},
            .iv => {},
        }
    }

    if (hasOutsideUseOfBodyValue(func, loop, header)) return null;

    var body_live = try collectLive(temp, loop, body, latch);
    defer body_live.deinit();

    var iv_update_value: ?*Value = null;
    if (back_iv.block) |update_block| {
        if (update_block == body or (latch != null and update_block == latch.?)) {
            iv_update_value = back_iv;
        }
    }
    const update_value = iv_update_value orelse return null;

    var memory_list = try collectMemoryInstructions(temp, body);
    defer memory_list.deinit(temp);
    const anchor = if (memory_list.items.len == 0) return null else memory_list.items[0];
    const elem_ty = if (anchor.op == .load) anchor.ty else anchor.operands[1].ty;
    if (!elem_ty.isInt() and elem_ty.kind != .float) return null;
    if (elem_ty.isVector() or elem_ty.isTuple() or elem_ty.isVoid()) return null;
    const elem_size = elem_ty.sizeBytes();
    if (elem_size == 0) return null;
    const lane = vec_query.scalarLane(elem_ty) orelse return null;
    if (!unit.hasLane(lane.elem_kind, lane.bits)) return null;

    for (reductions.items) |red| {
        if (!red.update_value.ty.eql(elem_ty)) return null;
        if (!red.header_param.ty.eql(elem_ty)) return null;
        if (!red.operand.ty.eql(elem_ty)) return null;
        if (!reductionOpLegalForElem(red.op, elem_ty)) return null;
    }

    var access_tmp: std.ArrayList(loop_memory.ResolvedAccess) = .empty;
    var access_map = std.AutoHashMap(*Value, usize).init(temp);
    defer access_map.deinit();
    var addr_set = std.AutoHashMap(*Value, void).init(temp);
    defer addr_set.deinit();

    for (memory_list.items) |instruction| {
        if (instruction.op == .load) {
            if (instruction.operands.len != 1) return null;
            if (!instruction.ty.eql(elem_ty)) return null;
            if (!cleanValue(instruction) or !flagsEmpty(instruction)) return null;
        } else {
            if (instruction.operands.len != 2 or !instruction.ty.isVoid()) return null;
            if (!instruction.operands[1].ty.eql(elem_ty)) return null;
            if (!cleanValue(instruction) or !flagsEmpty(instruction)) return null;
        }
        const memory = switch (instruction.extra) {
            .memory => |info| info,
            else => return null,
        };
        if (memory.volatile_) return null;
        if (memory.alignment == 0 or !std.math.isPowerOfTwo(memory.alignment)) return null;

        const pointer = instruction.operands[0];
        const invariant = instruction.op == .load and loop_memory.definedOutside(pointer, loop);
        var kind: loop_memory.AccessKind = .invariant_load;
        var root = pointer;
        var const_offset: i128 = 0;
        var iv_ext: loop_memory.IvExt = .none;
        if (!invariant) {
            const resolved = loop_memory.resolveAccess(pointer, iv, loop, elem_ty) orelse return null;
            if (resolved.elem_size != elem_size) return null;
            kind = if (instruction.op == .load) .load else .store;
            root = resolved.root;
            const_offset = resolved.const_offset;
            iv_ext = resolved.iv_ext;
        }
        const access = loop_memory.ResolvedAccess{
            .kind = kind,
            .instruction = instruction,
            .root = root,
            .const_offset = const_offset,
            .iv_ext = iv_ext,
            .elem_size = elem_size,
            .alignment = memory.alignment,
            .alias_class = memory.alias_class,
            .scope = memory.scope,
            .scope_kind = memory.scope_kind,
            .source_loc = instruction.source_loc,
        };
        const index = access_tmp.items.len;
        try access_tmp.append(temp, access);
        try access_map.put(instruction, index);
        try markAddressChain(temp, instruction.operands[0], body, iv, &addr_set);
    }

    var addr_iterator = addr_set.keyIterator();
    while (addr_iterator.next()) |key_ptr| {
        // NOTE: the vector loop steps its own counter, so `a[i + 1]` may share the value with `i++`.
        if (key_ptr.* == update_value) continue;
        if (!addressValueOnlyUsedForAddresses(func, body, &addr_set, key_ptr.*)) return null;
    }

    if (latch) |latch_block| {
        var cur_latch = latch_block.first;
        while (cur_latch) |value| : (cur_latch = value.next) {
            if (value.isTerminator()) break;
            if (value.op == .const_int or value.op == .const_float) continue;
            if (!body_live.contains(value)) continue;
            if (value == update_value) continue;
            return null;
        }
    }

    const seen_reductions = try temp.alloc(bool, reductions.items.len);
    @memset(seen_reductions, false);
    var builder = StepBuilder{
        .temp = temp,
        .func = func,
        .loop = loop,
        .header = header,
        .body = body,
        .elem_ty = elem_ty,
        .iv = iv,
        .roles = roles,
        .body_live = &body_live,
        .addr_set = &addr_set,
        .reductions = reductions.items,
        .access_index = &access_map,
        .accesses = access_tmp.items,
        .iv_update_value = update_value,
        .available = std.AutoHashMap(*Value, void).init(temp),
        .data_ops = .empty,
        .splats = .empty,
        .steps = .empty,
        .seen_reductions = seen_reductions,
    };
    defer builder.available.deinit();
    defer builder.data_ops.deinit(temp);
    defer builder.splats.deinit(temp);
    defer builder.steps.deinit(temp);

    if (!try builder.build()) return null;
    for (seen_reductions) |seen| {
        if (!seen) return null;
    }

    const choice = try chooseLanes(temp, func, unit, elem_ty, lane, access_tmp.items, builder.data_ops.items, reductions.items) orelse return null;

    var needs_guard = false;
    for (access_tmp.items, 0..) |a, i| {
        for (access_tmp.items[i + 1 ..]) |b| {
            switch (loop_memory.dependence(a, b)) {
                .independent, .same_lane => continue,
                .carried => return null,
                .checked_at_run_time => {},
            }
            needs_guard = true;
        }
    }
    if (needs_guard) {
        const initial_index = loop_memory.constIntValue(initial_iv) orelse return null;
        for (access_tmp.items) |access| {
            if (std.math.cast(i64, access.const_offset) == null) return null;
            const start_bytes = std.math.add(
                i128,
                std.math.mul(i128, initial_index, @as(i128, elem_size)) catch return null,
                access.const_offset,
            ) catch return null;
            if (std.math.cast(i64, start_bytes) == null) return null;
            if (!access.root.ty.isPointer()) {
                if (!(access.root.ty.isInt() and access.root.ty.bits == 64)) return null;
            }
            const moves = access.kind != .invariant_load;
            if (moves and iv.ty.bits != 64 and access.iv_ext == .none) return null;
        }
    }

    return .{
        .header = header,
        .body = body,
        .latch = latch,
        .outside_edge = outside,
        .backedge_edge = backedge,
        .header_term = header_term,
        .condition_ty = condition.ty,
        .iv = iv,
        .iv_index = iv_index,
        .bound = bound,
        .pred = pred,
        .initial_iv = initial_iv,
        .initial_args = initial_args,
        .roles = roles,
        .elem_ty = elem_ty,
        .elem_size = elem_size,
        .vec_ty = choice.ty,
        .lanes = choice.lanes,
        .lane = lane,
        .reductions = try reductions.toOwnedSlice(temp),
        .accesses = try access_tmp.toOwnedSlice(temp),
        .steps = try builder.steps.toOwnedSlice(temp),
        .splat_operands = try builder.splats.toOwnedSlice(temp),
        .needs_guard = needs_guard,
    };
}

fn collectMemoryInstructions(temp: std.mem.Allocator, body: *Block) std.mem.Allocator.Error!std.ArrayList(*Value) {
    var list: std.ArrayList(*Value) = .empty;
    var cur = body.first;
    while (cur) |value| : (cur = value.next) {
        if (value.isTerminator()) break;
        if (value.op == .load or value.op == .store) {
            try list.append(temp, value);
        }
    }
    return list;
}

const LaneChoice = struct {
    ty: *const Type,
    lanes: u32,
};

fn chooseLanes(
    temp: std.mem.Allocator,
    func: *Function,
    unit: *const vec_unit.VecUnit,
    elem_ty: *const Type,
    lane: vec_unit.Lane,
    accesses: []const loop_memory.ResolvedAccess,
    data_ops: []const *Value,
    reductions: []const Reduction,
) std.mem.Allocator.Error!?LaneChoice {
    if (unit.total_widths.len == 0) return null;
    const widths = try temp.alloc(u16, unit.total_widths.len);
    @memcpy(widths, unit.total_widths);
    sortWidthsDesc(widths);
    for (widths) |width| {
        if (width == 0) continue;
        if (@rem(@as(u32, width), @as(u32, lane.bits)) != 0) continue;
        const lanes_u32 = @as(u32, width) / @as(u32, lane.bits);
        if (lanes_u32 < 2 or lanes_u32 > max_lanes) continue;
        const vec_ty = func.module.ctx.typeVector(lanes_u32, elem_ty, false) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (!vec_query.typeSupported(unit, vec_ty)) continue;
        if (!planOpsSupported(unit, vec_ty, lane, accesses, data_ops, reductions)) continue;
        return .{ .ty = vec_ty, .lanes = lanes_u32 };
    }
    return null;
}

const StepBuilder = struct {
    temp: std.mem.Allocator,
    func: *Function,
    loop: *const Loop,
    header: *Block,
    body: *Block,
    elem_ty: *const Type,
    iv: *Value,
    roles: []const ParamRole,
    body_live: *const std.AutoHashMap(*Value, void),
    addr_set: *const std.AutoHashMap(*Value, void),
    reductions: []const Reduction,
    access_index: *const std.AutoHashMap(*Value, usize),
    accesses: []const loop_memory.ResolvedAccess,
    iv_update_value: *Value,
    available: std.AutoHashMap(*Value, void),
    data_ops: std.ArrayList(*Value),
    splats: std.ArrayList(*Value),
    steps: std.ArrayList(Step),
    seen_reductions: []bool,

    fn build(self: *StepBuilder) std.mem.Allocator.Error!bool {
        var cur = self.body.first;
        while (cur) |value| : (cur = value.next) {
            if (value.isTerminator()) break;
            if (value.op == .load) {
                const access = self.access_index.get(value) orelse return false;
                try self.available.put(value, {});
                if (self.accesses[access].kind == .invariant_load) continue;
                try self.steps.append(self.temp, .{ .load = access });
                continue;
            }
            if (value.op == .store) {
                const access = self.access_index.get(value) orelse return false;
                if (!try self.classifyOperand(value.operands[1])) return false;
                try self.steps.append(self.temp, .{ .store = access });
                continue;
            }
            if (value.op == .const_int or value.op == .const_float) continue;
            if (value == self.iv_update_value) continue;
            if (self.addr_set.contains(value)) continue;
            if (!self.body_live.contains(value)) continue;
            if (self.reductionIndex(value)) |ri| {
                const red = self.reductions[ri];
                if (!try self.classifyOperand(red.operand)) return false;
                self.seen_reductions[ri] = true;
                try self.steps.append(self.temp, .{ .reduction = ri });
                continue;
            }
            if (!self.dataOpValid(value)) return false;
            for (value.operands) |operand| {
                if (!try self.classifyOperand(operand)) return false;
            }
            try self.available.put(value, {});
            try self.data_ops.append(self.temp, value);
            try self.steps.append(self.temp, .{ .data = value });
        }
        return true;
    }

    fn reductionIndex(self: *StepBuilder, value: *const Value) ?usize {
        for (self.reductions, 0..) |red, index| {
            if (red.update_value == value) return index;
        }
        return null;
    }

    fn dataOpValid(self: *StepBuilder, value: *Value) bool {
        if (!cleanValue(value) or !flagsEmpty(value)) return false;
        if (!value.ty.eql(self.elem_ty)) return false;
        if (!dataOpAllowed(value.op, self.elem_ty)) return false;
        if (value.operands.len != dataArity(value.op)) return false;
        for (value.operands) |operand| {
            if (!operand.ty.eql(self.elem_ty)) return false;
        }
        return true;
    }

    fn classifyOperand(self: *StepBuilder, operand: *Value) std.mem.Allocator.Error!bool {
        if (!operand.ty.eql(self.elem_ty)) return false;
        if (operand.op == .param and operand.block == self.header) {
            if (operand.param_index >= self.roles.len) return false;
            switch (self.roles[operand.param_index]) {
                .invariant => |initial| {
                    if (!initial.ty.eql(self.elem_ty) or !cleanValue(initial)) return false;
                    try self.addSplat(initial);
                    return true;
                },
                else => return false,
            }
        }
        if (operand.block) |block| {
            if (block == self.body) {
                if (operand.op == .const_int or operand.op == .const_float) {
                    if (!cleanValue(operand)) return false;
                    try self.addSplat(operand);
                    return true;
                }
                return self.available.contains(operand);
            }
            if (loops_mod.contains(self.loop, block.id)) return false;
        }
        if (!cleanValue(operand)) return false;
        try self.addSplat(operand);
        return true;
    }

    fn addSplat(self: *StepBuilder, operand: *Value) std.mem.Allocator.Error!void {
        for (self.splats.items) |existing| {
            if (existing == operand) return;
        }
        try self.splats.append(self.temp, operand);
    }
};

fn planOpsSupported(
    unit: *const vec_unit.VecUnit,
    vec_ty: *const Type,
    lane: vec_unit.Lane,
    accesses: []const loop_memory.ResolvedAccess,
    data_ops: []const *Value,
    reductions: []const Reduction,
) bool {
    var has_load = false;
    var has_store = false;
    for (accesses) |access| {
        if (access.kind == .load) has_load = true;
        if (access.kind == .store) has_store = true;
    }
    if (has_load and !unit.supports("load", lane.elem_kind, lane.bits)) return false;
    if (has_store and !unit.supports("store", lane.elem_kind, lane.bits)) return false;
    if (!unit.supports("splat", lane.elem_kind, lane.bits)) return false;
    if (reductions.len > 0 and !unit.supports("extract", lane.elem_kind, lane.bits)) return false;
    for (data_ops) |value| {
        if (!vec_query.opSupported(unit, value.op, vec_ty)) return false;
    }
    for (reductions) |red| {
        if (!vec_query.opSupported(unit, red.op, vec_ty)) return false;
    }
    return true;
}

fn sortWidthsDesc(items: []u16) void {
    var index: usize = 1;
    while (index < items.len) : (index += 1) {
        const value = items[index];
        var cursor = index;
        while (cursor > 0 and items[cursor - 1] < value) : (cursor -= 1) {
            items[cursor] = items[cursor - 1];
        }
        items[cursor] = value;
    }
}
