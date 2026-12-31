const std = @import("std");
const legality = @import("legality.zig");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");
const loop_memory = @import("memory.zig");
const loop_plan = @import("plan.zig");

const Value = ir.Value;
const Block = ir.Block;
const Type = ir.Type;
const Function = ir.Function;
const Plan = loop_plan.Plan;
const CmpPred = ir.CmpPred;

const EmitState = struct {
    temp: std.mem.Allocator,
    func: *Function,
    plan: *const Plan,
    ventry: *Block,
    vheader: *Block,
    vbody: *Block,
    tail: *Block,
    vh_params: []*Value,
    tr_params: []*Value,
    red_inits: []*Value,
    splat_keys: std.ArrayList(*Value),
    splat_vals: std.ArrayList(*Value),
    root_keys: std.ArrayList(*Value),
    root_vals: std.ArrayList(*Value),
    vec_values: []?*Value,
    next_accs: []*Value,
    void_ty: *const Type,
    i1_ty: *const Type,
    i64_ty: *const Type,
    ptr_ty: *const Type,
    lanes_const: *Value,
    vh_next_iv: *Value,
};

pub fn emit(temp: std.mem.Allocator, func: *Function, plan: *const Plan) std.mem.Allocator.Error!void {
    const ctx = func.module.ctx;
    const ctx_alloc = ctx.alloc;
    const value_snapshot: usize = @intCast(func.next_value_id);

    const void_ty = plan.header_term.ty;
    const i1_ty = try intType(ctx, 1);
    const i64_ty = try intType(ctx, 64);
    const ptr_ty = try ptrType(ctx);

    const ventry = try func.createBlock(null);
    ventry.name = try std.fmt.allocPrint(ctx_alloc, "{s}_pre_{d}", .{ loop_memory.marker_prefix, ventry.id });
    const vheader = try func.createBlock(null);
    vheader.name = try std.fmt.allocPrint(ctx_alloc, "{s}_vec_{d}", .{ loop_memory.marker_prefix, vheader.id });
    const vbody = try func.createBlock(null);
    vbody.name = try std.fmt.allocPrint(ctx_alloc, "{s}_body_{d}", .{ loop_memory.marker_prefix, vbody.id });
    const tail = try func.createBlock(null);
    tail.name = try std.fmt.allocPrint(ctx_alloc, "{s}_tail_{d}", .{ loop_memory.marker_prefix, tail.id });

    const red_count = plan.reductions.len;
    const vh_params = try temp.alloc(*Value, 1 + red_count);
    vh_params[0] = try vheader.addParam(plan.iv.ty, null);
    for (0..red_count) |index| {
        vh_params[1 + index] = try vheader.addParam(plan.vec_ty, null);
    }
    const tr_params = try temp.alloc(*Value, 1 + red_count);
    tr_params[0] = try tail.addParam(plan.iv.ty, null);
    for (0..red_count) |index| {
        tr_params[1 + index] = try tail.addParam(plan.vec_ty, null);
    }

    const vec_values = try temp.alloc(?*Value, value_snapshot);
    @memset(vec_values, null);
    const next_accs = try temp.alloc(*Value, red_count);
    for (0..red_count) |index| {
        next_accs[index] = vh_params[1 + index];
    }
    const red_inits = try temp.alloc(*Value, red_count);

    var state = EmitState{
        .temp = temp,
        .func = func,
        .plan = plan,
        .ventry = ventry,
        .vheader = vheader,
        .vbody = vbody,
        .tail = tail,
        .vh_params = vh_params,
        .tr_params = tr_params,
        .red_inits = red_inits,
        .splat_keys = .empty,
        .splat_vals = .empty,
        .root_keys = .empty,
        .root_vals = .empty,
        .vec_values = vec_values,
        .next_accs = next_accs,
        .void_ty = void_ty,
        .i1_ty = i1_ty,
        .i64_ty = i64_ty,
        .ptr_ty = ptr_ty,
        .lanes_const = undefined,
        .vh_next_iv = undefined,
    };

    const header_loc = plan.header_term.source_loc;

    state.lanes_const = try emitConstInt(&state, ventry, plan.iv.ty, @intCast(plan.lanes), header_loc);

    for (plan.reductions, 0..) |red, index| {
        const loc = red.update_value.source_loc orelse header_loc;
        const identity = try emitReductionIdentity(&state, ventry, red.op, loc);
        red_inits[index] = try emitSplat(&state, ventry, identity, plan.vec_ty, loc);
    }

    for (plan.splat_operands) |operand| {
        const loc = operand.source_loc orelse header_loc;
        const scalar = if (operand.block == plan.body)
            try copyConstant(&state, ventry, operand, loc)
        else
            operand;
        const splat = try emitSplat(&state, ventry, scalar, plan.vec_ty, loc);
        try state.splat_keys.append(temp, operand);
        try state.splat_vals.append(temp, splat);
    }

    const range = try emitVectorRange(&state);
    var guard = range.guard;
    if (plan.needs_guard) {
        const alias_guard = try emitGuard(&state);
        guard = try emitBinary(
            &state,
            ventry,
            .and_,
            i1_ty,
            guard,
            alias_guard,
            .{},
            .none,
            header_loc,
        );
    }

    var vector_entry = vheader;
    var vector_entry_args: []?*Value = &.{};
    var preheader: ?*Block = null;
    if (hasInvariantLoad(plan)) {
        const block = try func.createBlock(null);
        block.name = try std.fmt.allocPrint(ctx_alloc, "{s}_splat_{d}", .{ loop_memory.marker_prefix, block.id });
        preheader = block;
    }

    const init_vh_args = try ctx_alloc.alloc(?*Value, 1 + red_count);
    init_vh_args[0] = plan.initial_iv;
    for (0..red_count) |index| {
        init_vh_args[1 + index] = red_inits[index];
    }

    const scalar_args = try ctx_alloc.alloc(?*Value, plan.initial_args.len);
    @memcpy(scalar_args, plan.initial_args);
    if (preheader) |block| {
        // NOTE: only reached when the loop runs, so the loads cannot fault where the program would not.
        try emitInvariantLoads(&state, block);
        try emitBr(&state, block, .{ .block = vheader, .args = init_vh_args }, header_loc);
        vector_entry = block;
        vector_entry_args = try ctx_alloc.alloc(?*Value, 0);
    } else {
        vector_entry_args = init_vh_args;
    }
    try emitBrIf(
        &state,
        ventry,
        guard,
        .{ .block = vector_entry, .args = vector_entry_args },
        .{ .block = plan.header, .args = scalar_args },
        header_loc,
    );

    try emitVectorHeader(&state, range.limit);
    try emitVectorBody(&state);
    try emitTail(&state);

    const empty_args = try ctx_alloc.alloc(?*Value, 0);
    plan.outside_edge.* = .{ .block = ventry, .args = empty_args };
    plan.header.name = try std.fmt.allocPrint(ctx_alloc, "{s}_scalar_{d}", .{ loop_memory.marker_prefix, plan.header.id });
    try edit.rebuildPreds(func);
}

fn hasInvariantLoad(plan: *const Plan) bool {
    for (plan.accesses) |access| {
        if (access.kind == .invariant_load) return true;
    }
    return false;
}

fn emitInvariantLoads(st: *EmitState, block: *Block) std.mem.Allocator.Error!void {
    for (st.plan.accesses) |access| {
        if (access.kind != .invariant_load) continue;
        const loc = access.source_loc orelse st.plan.header_term.source_loc;
        const memory = ir.MemoryInfo{
            .alignment = access.alignment,
            .volatile_ = false,
            .alias_class = access.alias_class,
            .scope = access.scope,
            .scope_kind = access.scope_kind,
        };
        const extra: ir.Extra = .{ .memory = memory };
        const scalar = try emitValue(st, block, .load, st.plan.elem_ty, &.{access.root}, .{}, extra, loc);
        st.vec_values[access.instruction.id] = try emitSplat(st, block, scalar, st.plan.vec_ty, loc);
    }
}

const VectorRange = struct {
    limit: *Value,
    guard: *Value,
};

fn emitVectorRange(st: *EmitState) std.mem.Allocator.Error!VectorRange {
    const plan = st.plan;
    const loc = plan.header_term.source_loc orelse plan.bound.source_loc;
    const signed = plan.pred == .slt or plan.pred == .sle;
    const strict = plan.pred == .slt or plan.pred == .ult;
    const lanes: i128 = @intCast(plan.lanes);
    const required_sub: i128 = if (strict) lanes else lanes - 1;
    const bits = plan.iv.ty.bits;
    const min_value: i128 = if (signed)
        -(@as(i128, 1) << @intCast(bits - 1))
    else
        0;
    const max_value: i128 = if (signed)
        (@as(i128, 1) << @intCast(bits - 1)) - 1
    else
        (@as(i128, 1) << @intCast(bits)) - 1;
    const lower = min_value + required_sub;
    const upper = max_value - lanes + required_sub;

    const lower_const = try emitConstInt(st, st.ventry, plan.iv.ty, lower, loc);
    const upper_const = try emitConstInt(st, st.ventry, plan.iv.ty, upper, loc);
    const lower_pred: CmpPred = if (signed) .sge else .uge;
    const upper_pred: CmpPred = if (signed) .sle else .ule;
    const lower_ok = try emitIcmp(st, st.ventry, lower_pred, plan.bound, lower_const, st.i1_ty, loc);
    const upper_ok = try emitIcmp(st, st.ventry, upper_pred, plan.bound, upper_const, st.i1_ty, loc);
    const range_ok = try emitBinary(st, st.ventry, .and_, st.i1_ty, lower_ok, upper_ok, .{}, .none, loc);

    const sub_const = try emitConstInt(st, st.ventry, plan.iv.ty, required_sub, loc);
    const limit = try emitBinary(st, st.ventry, .sub, plan.iv.ty, plan.bound, sub_const, .{}, .none, loc);
    const enough_pred: CmpPred = if (signed) .sle else .ule;
    const enough = try emitIcmp(st, st.ventry, enough_pred, plan.initial_iv, limit, st.i1_ty, loc);
    const guard = try emitBinary(st, st.ventry, .and_, st.i1_ty, range_ok, enough, .{}, .none, loc);

    return .{ .limit = limit, .guard = guard };
}

fn emitVectorHeader(st: *EmitState, limit: *Value) std.mem.Allocator.Error!void {
    const plan = st.plan;
    const loc = plan.header_term.source_loc orelse plan.bound.source_loc;
    const current_iv = st.vh_params[0];
    const signed = plan.pred == .slt or plan.pred == .sle;
    const limit_pred: CmpPred = if (signed) .sle else .ule;
    const condition = try emitIcmp(st, st.vheader, limit_pred, current_iv, limit, st.i1_ty, loc);
    const next_iv = try emitBinary(st, st.vheader, .add, plan.iv.ty, current_iv, st.lanes_const, .{}, .none, loc);

    const ctx_alloc = st.func.module.ctx.alloc;
    const tail_args = try ctx_alloc.alloc(?*Value, 1 + plan.reductions.len);
    tail_args[0] = current_iv;
    for (0..plan.reductions.len) |index| {
        tail_args[1 + index] = st.vh_params[1 + index];
    }
    try emitBrIf(
        st,
        st.vheader,
        condition,
        .{ .block = st.vbody, .args = try ctx_alloc.alloc(?*Value, 0) },
        .{ .block = st.tail, .args = tail_args },
        loc,
    );
    st.vh_next_iv = next_iv;
}

fn emitVectorBody(st: *EmitState) std.mem.Allocator.Error!void {
    const plan = st.plan;
    const loc_fallback = plan.header_term.source_loc;
    for (plan.steps) |step| {
        switch (step) {
            .load => |access_index| {
                const access = plan.accesses[access_index];
                const loc = access.source_loc orelse loc_fallback;
                const pointer = try emitVectorAddress(st, access, st.vh_params[0], loc);
                const memory = ir.MemoryInfo{
                    .alignment = access.alignment,
                    .volatile_ = false,
                    .alias_class = access.alias_class,
                    .scope = access.scope,
                    .scope_kind = access.scope_kind,
                };
                const loaded = try emitValue(
                    st,
                    st.vbody,
                    .load,
                    plan.vec_ty,
                    &.{pointer},
                    .{},
                    .{ .memory = memory },
                    loc,
                );
                st.vec_values[access.instruction.id] = loaded;
            },
            .store => |access_index| {
                const access = plan.accesses[access_index];
                const instruction = access.instruction;
                const loc = access.source_loc orelse loc_fallback;
                const stored = try translateOperand(st, instruction.operands[1]);
                const pointer = try emitVectorAddress(st, access, st.vh_params[0], loc);
                const memory = ir.MemoryInfo{
                    .alignment = access.alignment,
                    .volatile_ = false,
                    .alias_class = access.alias_class,
                    .scope = access.scope,
                    .scope_kind = access.scope_kind,
                };
                _ = try emitValue(
                    st,
                    st.vbody,
                    .store,
                    st.void_ty,
                    &.{ pointer, stored },
                    .{},
                    .{ .memory = memory },
                    loc,
                );
            },
            .data => |value| {
                const loc = value.source_loc orelse loc_fallback;
                var operands: [2]*Value = undefined;
                for (value.operands, 0..) |operand, index| {
                    operands[index] = try translateOperand(st, operand);
                }
                const translated = try emitValue(
                    st,
                    st.vbody,
                    value.op,
                    plan.vec_ty,
                    operands[0..value.operands.len],
                    .{},
                    .none,
                    loc,
                );
                st.vec_values[value.id] = translated;
            },
            .reduction => |reduction_index| {
                const red = plan.reductions[reduction_index];
                const loc = red.update_value.source_loc orelse loc_fallback;
                const operand = try translateOperand(st, red.operand);
                const next = try emitValue(
                    st,
                    st.vbody,
                    red.op,
                    plan.vec_ty,
                    &.{ st.next_accs[reduction_index], operand },
                    red.flags,
                    .none,
                    loc,
                );
                st.next_accs[reduction_index] = next;
            },
        }
    }

    const ctx_alloc = st.func.module.ctx.alloc;
    const back_args = try ctx_alloc.alloc(?*Value, 1 + plan.reductions.len);
    back_args[0] = st.vh_next_iv;
    for (0..plan.reductions.len) |index| {
        back_args[1 + index] = st.next_accs[index];
    }
    try emitBr(st, st.vbody, .{ .block = st.vheader, .args = back_args }, loc_fallback);
}

fn emitTail(st: *EmitState) std.mem.Allocator.Error!void {
    const plan = st.plan;
    const loc_fallback = plan.header_term.source_loc;
    const scalar_accs = try st.temp.alloc(*Value, plan.reductions.len);

    for (plan.reductions, 0..) |red, index| {
        const loc = red.update_value.source_loc orelse loc_fallback;
        const vector_acc = st.tr_params[1 + index];
        var horizontal = try emitExtract(st, st.tail, vector_acc, 0, plan.elem_ty, loc);
        var lane: u32 = 1;
        while (lane < plan.lanes) : (lane += 1) {
            const lane_value = try emitExtract(st, st.tail, vector_acc, lane, plan.elem_ty, loc);
            horizontal = try emitBinary(
                st,
                st.tail,
                red.op,
                plan.elem_ty,
                horizontal,
                lane_value,
                red.flags,
                .none,
                loc,
            );
        }
        const initial = plan.initial_args[red.header_index].?;
        scalar_accs[index] = try emitBinary(
            st,
            st.tail,
            red.op,
            plan.elem_ty,
            initial,
            horizontal,
            red.flags,
            .none,
            loc,
        );
    }

    const ctx_alloc = st.func.module.ctx.alloc;
    const args = try ctx_alloc.alloc(?*Value, plan.header.params.items.len);
    for (plan.roles, 0..) |role, index| {
        switch (role) {
            .iv => args[index] = st.tr_params[0],
            .reduction => |reduction_index| args[index] = scalar_accs[reduction_index],
            .invariant => |initial| args[index] = initial,
        }
    }
    try emitBr(st, st.tail, .{ .block = plan.header, .args = args }, loc_fallback);
}

fn translateOperand(st: *EmitState, operand: *Value) std.mem.Allocator.Error!*Value {
    const plan = st.plan;
    var key = operand;
    if (key.op == .param and key.block == plan.header) {
        if (key.param_index >= plan.roles.len) unreachable;
        switch (plan.roles[key.param_index]) {
            .invariant => |initial| key = initial,
            else => unreachable,
        }
    }
    if (operand.id < st.vec_values.len) {
        if (st.vec_values[operand.id]) |translated| return translated;
    }
    for (st.splat_keys.items, 0..) |candidate, index| {
        if (candidate == key) return st.splat_vals.items[index];
    }
    unreachable;
}

fn emitVectorAddress(st: *EmitState, access: loop_memory.ResolvedAccess, current_iv: *Value, loc: ?ir.SourceLoc) std.mem.Allocator.Error!*Value {
    const iv_value = if (st.plan.iv.ty.bits == 64)
        current_iv
    else blk: {
        const op: ir.Op = switch (access.iv_ext) {
            .sext => .sext,
            .zext => .zext,
            .none => unreachable,
        };
        break :blk try emitValue(st, st.vbody, op, st.i64_ty, &.{current_iv}, .{}, .none, loc);
    };

    const elem_size = access.elem_size;
    var scaled = iv_value;
    if (elem_size > 1) {
        if (std.math.isPowerOfTwo(elem_size)) {
            const shift_amount: i128 = @intCast(@ctz(elem_size));
            const shift_const = try emitConstInt(st, st.vbody, st.i64_ty, shift_amount, loc);
            scaled = try emitBinary(st, st.vbody, .shl, st.i64_ty, iv_value, shift_const, .{}, .none, loc);
        } else {
            const factor = try emitConstInt(st, st.vbody, st.i64_ty, @intCast(elem_size), loc);
            scaled = try emitBinary(st, st.vbody, .mul, st.i64_ty, iv_value, factor, .{}, .none, loc);
        }
    }

    var offset = scaled;
    if (access.const_offset != 0) {
        const constant = std.math.cast(i64, access.const_offset) orelse unreachable;
        const offset_const = try emitConstInt(st, st.vbody, st.i64_ty, constant, loc);
        offset = try emitBinary(st, st.vbody, .add, st.i64_ty, scaled, offset_const, .{}, .none, loc);
    }

    const root = access.root;
    if (root.ty.isPointer()) {
        return emitValue(st, st.vbody, .ptradd, root.ty, &.{ root, offset }, .{}, .none, loc);
    }
    const address = try emitBinary(st, st.vbody, .add, root.ty, root, offset, .{}, .none, loc);
    return emitValue(st, st.vbody, .bitcast, st.ptr_ty, &.{address}, .{}, .none, loc);
}

fn emitGuard(st: *EmitState) std.mem.Allocator.Error!*Value {
    const plan = st.plan;
    const loc = plan.header_term.source_loc orelse plan.bound.source_loc;
    const nonempty_pred: CmpPred = switch (plan.pred) {
        .slt => .sgt,
        .sle => .sge,
        .ult => .ugt,
        .ule => .uge,
        else => unreachable,
    };

    const nonempty = try emitIcmp(st, st.ventry, nonempty_pred, plan.bound, plan.initial_iv, st.i1_ty, loc);
    const delta = try emitBinary(st, st.ventry, .sub, plan.iv.ty, plan.bound, plan.initial_iv, .{}, .none, loc);
    const max_signed: i128 = if (plan.iv.ty.bits == 64)
        @as(i128, std.math.maxInt(i64))
    else if (plan.iv.ty.bits == 32)
        @as(i128, std.math.maxInt(i32))
    else
        unreachable;
    const max_delta: i128 = @divTrunc(max_signed, @as(i128, plan.elem_size)) - 1;
    const max_delta_const = try emitConstInt(st, st.ventry, plan.iv.ty, max_delta, loc);
    const range_ok = try emitIcmp(st, st.ventry, .ule, delta, max_delta_const, st.i1_ty, loc);
    var guard = try emitBinary(st, st.ventry, .and_, st.i1_ty, nonempty, range_ok, .{}, .none, loc);

    const accesses = plan.accesses;
    const starts = try st.temp.alloc(*Value, accesses.len);
    const ends = try st.temp.alloc(*Value, accesses.len);
    const initial_index = loop_memory.constIntValue(plan.initial_iv) orelse unreachable;
    const inclusive = plan.pred == .sle or plan.pred == .ule;
    const elem_size_const = try emitConstInt(st, st.ventry, st.i64_ty, @intCast(plan.elem_size), loc);

    for (accesses, 0..) |access, index| {
        const root_ptr = try rootPointer(st, access.root, loc);
        const const_offset: i64 = std.math.cast(i64, access.const_offset) orelse unreachable;
        const base = if (const_offset == 0)
            root_ptr
        else blk: {
            const offset_const = try emitConstInt(st, st.ventry, st.i64_ty, const_offset, loc);
            break :blk try emitValue(st, st.ventry, .ptradd, st.ptr_ty, &.{ root_ptr, offset_const }, .{}, .none, loc);
        };

        const start_bytes_i128 = std.math.add(
            i128,
            std.math.mul(i128, initial_index, @as(i128, plan.elem_size)) catch unreachable,
            access.const_offset,
        ) catch unreachable;
        const start_bytes = std.math.cast(i64, start_bytes_i128) orelse unreachable;
        starts[index] = if (start_bytes == 0)
            root_ptr
        else blk: {
            const start_const = try emitConstInt(st, st.ventry, st.i64_ty, start_bytes, loc);
            break :blk try emitValue(st, st.ventry, .ptradd, st.ptr_ty, &.{ root_ptr, start_const }, .{}, .none, loc);
        };

        if (access.kind == .invariant_load) {
            starts[index] = root_ptr;
            ends[index] = try emitValue(st, st.ventry, .ptradd, st.ptr_ty, &.{ root_ptr, elem_size_const }, .{}, .none, loc);
            continue;
        }

        const bound64 = try extendIndexToI64(st, plan.bound, access.iv_ext, loc);
        const scaled = try emitBinary(st, st.ventry, .mul, st.i64_ty, bound64, elem_size_const, .{}, .none, loc);
        var end = try emitValue(st, st.ventry, .ptradd, st.ptr_ty, &.{ base, scaled }, .{}, .none, loc);
        if (inclusive) {
            end = try emitValue(st, st.ventry, .ptradd, st.ptr_ty, &.{ end, elem_size_const }, .{}, .none, loc);
        }
        ends[index] = end;
    }

    for (accesses, 0..) |a, i| {
        for (accesses[i + 1 ..], i + 1..) |b, j| {
            if (loop_memory.dependence(a, b) != .checked_at_run_time) continue;
            const first = try emitIcmp(st, st.ventry, .ule, ends[i], starts[j], st.i1_ty, loc);
            const second = try emitIcmp(st, st.ventry, .ule, ends[j], starts[i], st.i1_ty, loc);
            const disjoint = try emitBinary(st, st.ventry, .or_, st.i1_ty, first, second, .{}, .none, loc);
            guard = try emitBinary(st, st.ventry, .and_, st.i1_ty, guard, disjoint, .{}, .none, loc);
        }
    }
    return guard;
}

fn rootPointer(st: *EmitState, root: *Value, loc: ?ir.SourceLoc) std.mem.Allocator.Error!*Value {
    for (st.root_keys.items, 0..) |candidate, index| {
        if (candidate == root) return st.root_vals.items[index];
    }
    const value = if (root.ty.eql(st.ptr_ty))
        root
    else
        try emitValue(st, st.ventry, .bitcast, st.ptr_ty, &.{root}, .{}, .none, loc);
    try st.root_keys.append(st.temp, root);
    try st.root_vals.append(st.temp, value);
    return value;
}

fn extendIndexToI64(st: *EmitState, value: *Value, ext: loop_memory.IvExt, loc: ?ir.SourceLoc) std.mem.Allocator.Error!*Value {
    if (value.ty.bits == 64) return value;
    const op: ir.Op = switch (ext) {
        .sext => .sext,
        .zext => .zext,
        .none => unreachable,
    };
    return emitValue(st, st.ventry, op, st.i64_ty, &.{value}, .{}, .none, loc);
}

fn emitReductionIdentity(st: *EmitState, block: *Block, op: ir.Op, loc: ?ir.SourceLoc) std.mem.Allocator.Error!*Value {
    const elem_ty = st.plan.elem_ty;
    if (elem_ty.isInt()) {
        const value: i128 = switch (op) {
            .add, .or_, .xor => 0,
            .mul => 1,
            .and_ => -1,
            else => unreachable,
        };
        return emitConstInt(st, block, elem_ty, value, loc);
    }
    const bits: u64 = switch (op) {
        .fadd => 0,
        .fmul => if (elem_ty.bits == 32) 0x3f800000 else 0x3ff0000000000000,
        else => unreachable,
    };
    return emitConstFloat(st, block, elem_ty, bits, loc);
}

fn copyConstant(st: *EmitState, block: *Block, source: *Value, loc: ?ir.SourceLoc) std.mem.Allocator.Error!*Value {
    return emitValue(st, block, source.op, source.ty, &.{}, source.flags, source.extra, loc);
}

fn emitConstInt(st: *EmitState, block: *Block, ty: *const Type, value: i128, loc: ?ir.SourceLoc) std.mem.Allocator.Error!*Value {
    const ctx_alloc = st.func.module.ctx.alloc;
    const bytes = ir.intConstFromI128(ctx_alloc, ty, value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable,
    };
    return emitValue(st, block, .const_int, ty, &.{}, .{}, .{ .int_const = bytes }, loc);
}

fn emitConstFloat(st: *EmitState, block: *Block, ty: *const Type, bits: u64, loc: ?ir.SourceLoc) std.mem.Allocator.Error!*Value {
    return emitValue(st, block, .const_float, ty, &.{}, .{}, .{ .float_const = bits }, loc);
}

fn emitSplat(st: *EmitState, block: *Block, scalar: *Value, vec_ty: *const Type, loc: ?ir.SourceLoc) std.mem.Allocator.Error!*Value {
    return emitValue(st, block, .splat, vec_ty, &.{scalar}, .{}, .none, loc);
}

fn emitExtract(st: *EmitState, block: *Block, source: *Value, lane: u32, elem_ty: *const Type, loc: ?ir.SourceLoc) std.mem.Allocator.Error!*Value {
    return emitValue(st, block, .extract, elem_ty, &.{source}, .{}, .{ .extract_index = lane }, loc);
}

fn emitBinary(
    st: *EmitState,
    block: *Block,
    op: ir.Op,
    ty: *const Type,
    lhs: *Value,
    rhs: *Value,
    flags: ir.Flags,
    extra: ir.Extra,
    loc: ?ir.SourceLoc,
) std.mem.Allocator.Error!*Value {
    return emitValue(st, block, op, ty, &.{ lhs, rhs }, flags, extra, loc);
}

fn emitIcmp(
    st: *EmitState,
    block: *Block,
    pred: CmpPred,
    lhs: *Value,
    rhs: *Value,
    result_ty: *const Type,
    loc: ?ir.SourceLoc,
) std.mem.Allocator.Error!*Value {
    return emitValue(st, block, .icmp, result_ty, &.{ lhs, rhs }, .{}, .{ .cmp = pred }, loc);
}

fn emitBr(st: *EmitState, block: *Block, edge: ir.Edge, loc: ?ir.SourceLoc) std.mem.Allocator.Error!void {
    _ = try emitValue(st, block, .br, st.void_ty, &.{}, .{}, .{ .br = edge }, loc);
}

fn emitBrIf(
    st: *EmitState,
    block: *Block,
    condition: *Value,
    then_edge: ir.Edge,
    else_edge: ir.Edge,
    loc: ?ir.SourceLoc,
) std.mem.Allocator.Error!void {
    _ = try emitValue(
        st,
        block,
        .brif,
        st.void_ty,
        &.{condition},
        .{},
        .{ .brif = .{ .then_edge = then_edge, .else_edge = else_edge } },
        loc,
    );
}

fn emitValue(
    st: *EmitState,
    block: *Block,
    op: ir.Op,
    ty: *const Type,
    operands: []const *Value,
    flags: ir.Flags,
    extra: ir.Extra,
    loc: ?ir.SourceLoc,
) std.mem.Allocator.Error!*Value {
    const value = try st.func.newValue(op, ty, operands, legality.withoutWrapFlags(flags), extra);
    value.source_loc = loc;
    try st.func.appendInst(block, value);
    return value;
}

fn intType(ctx: *ir.Context, bits: u32) std.mem.Allocator.Error!*const Type {
    return ctx.typeInt(bits) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable,
    };
}

fn ptrType(ctx: *ir.Context) std.mem.Allocator.Error!*const Type {
    return ctx.typePtr(0) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable,
    };
}
