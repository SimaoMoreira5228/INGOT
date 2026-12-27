const std = @import("std");
const ir = @import("../../ir/mod.zig");
const int_arith = @import("../../ir/int_arith.zig");
const loops_mod = @import("../../analysis/loops.zig");
const dominators = @import("../../analysis/dominators.zig");
const edit = @import("../../ir/edit.zig");
const unroll = @import("unroll.zig");
const plan = @import("runtime_unroll_plan.zig");

const Value = ir.Value;
const Block = ir.Block;
const Edge = ir.Edge;
const Function = ir.Function;
const Loop = loops_mod.Loop;
const Loops = loops_mod.Loops;
const Dominators = dominators.Dominators;
const CmpPred = ir.CmpPred;
const Canonical = plan.Canonical;

pub const marker_prefix = plan.marker_prefix;

const max_unroll_attempts: usize = 64;
const small_loop_instructions: usize = 48;
const merge_instruction_limit: usize = 12;
const small_factor: usize = 8;
const large_factor: usize = 2;
// NOTE: a loop known to run this few times is left to full unrolling and idiom recognition.
const short_distance: u64 = 32;

pub fn runtimeUnrollLoops(temp: std.mem.Allocator, func: *Function) !bool {
    if (func.entry == null) return false;

    var changed = false;
    var attempts: usize = 0;
    while (attempts < max_unroll_attempts) : (attempts += 1) {
        const did = try runtimeUnrollOnce(temp, func);
        if (!did) break;
        changed = true;
    }
    return changed;
}

fn runtimeUnrollOnce(temp: std.mem.Allocator, func: *Function) !bool {
    try edit.rebuildPreds(func);

    var loops = Loops.compute(temp, func) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingEntry => return false,
    };
    defer loops.deinit();
    if (loops.loops.len == 0) return false;

    var dom = Dominators.compute(temp, func) catch |err| switch (err) {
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
        if (try tryRuntimeUnroll(temp, func, loop, &loops, &dom, blocks_by_id)) return true;
    }
    return false;
}

fn lowBits(bytes: []const u8) u64 {
    var bits: u64 = 0;
    for (bytes[0..@min(bytes.len, 8)], 0..) |byte, i| bits |= @as(u64, byte) << @intCast(i * 8);
    return bits;
}

// NOTE: whether the counter starts and stops at constants that are close together, whichever way it runs.
fn isShort(canon: plan.Canonical) bool {
    if (canon.iv_index >= canon.outside_edge.args.len) return false;
    const start_value = canon.outside_edge.args[canon.iv_index] orelse return false;
    const start = unroll.constBytes(start_value) orelse return false;
    const bound = unroll.constBytes(canon.bound) orelse return false;
    const distance = lowBits(bound) -% lowBits(start);
    return @min(distance, 0 -% distance) <= short_distance;
}

fn tryRuntimeUnroll(
    temp: std.mem.Allocator,
    func: *Function,
    loop: *const Loop,
    loops: *const Loops,
    dom: *const Dominators,
    blocks_by_id: []?*Block,
) !bool {
    const canon = plan.analyzeCanonical(func, loop, loops, dom, blocks_by_id) orelse return false;
    const header = canon.header;
    if (isShort(canon)) return false;
    const factor = if (canon.instruction_count <= small_loop_instructions) small_factor else large_factor;
    const old_value_count: usize = @intCast(func.next_value_id);
    const block_count = blocks_by_id.len;
    const ctx_alloc = func.module.ctx.alloc;
    const header_term = header.last orelse return false;
    const void_ty = header_term.ty;

    const main = try func.createBlock(null);
    main.name = try std.fmt.allocPrint(ctx_alloc, "{s}_main_{d}", .{ marker_prefix, main.id });
    for (header.params.items) |param| {
        _ = try main.addParam(param.ty, null);
    }

    const remainder = try func.createBlock(null);
    remainder.name = try std.fmt.allocPrint(ctx_alloc, "{s}_remainder_{d}", .{ marker_prefix, remainder.id });
    for (header.params.items) |param| {
        _ = try remainder.addParam(param.ty, null);
    }

    const header_copies = try temp.alloc(*Block, factor);
    const main_clones = try temp.alloc(?*Block, factor * block_count);
    @memset(main_clones, null);
    for (0..factor) |k| {
        header_copies[k] = try func.createBlock(null);
        for (loop.blocks) |block_id| {
            const original = blocks_by_id[block_id] orelse return false;
            if (original == header) continue;
            main_clones[k * block_count + block_id] = try unroll.createCloneBlock(func, original);
        }
    }

    const remainder_clones = try temp.alloc(?*Block, block_count);
    @memset(remainder_clones, null);
    for (loop.blocks) |block_id| {
        const original = blocks_by_id[block_id] orelse return false;
        if (original == header) continue;
        remainder_clones[block_id] = try unroll.createCloneBlock(func, original);
    }

    canon.outside_edge.block = main;

    const step_const = try func.newValue(
        .const_int,
        canon.iv.ty,
        &.{},
        .{},
        .{ .int_const = try ctx_alloc.dupe(u8, canon.step_bytes) },
    );
    step_const.source_loc = header_term.source_loc;
    try func.appendInst(main, step_const);

    const guard = try buildGuard(func, canon, main, step_const, factor);
    const main_args = try ctx_alloc.alloc(?*Value, main.params.items.len);
    for (main.params.items, 0..) |param, index| {
        main_args[index] = param;
    }
    try unroll.appendBrIf(
        func,
        main,
        void_ty,
        guard,
        .{ .block = header_copies[0], .args = &.{} },
        .{ .block = remainder, .args = main_args },
        header_term.source_loc,
    );

    const value_map = try temp.alloc(?*Value, old_value_count);
    const current_header = try temp.alloc(*Value, header.params.items.len);
    const next_header = try temp.alloc(*Value, header.params.items.len);
    for (main.params.items, 0..) |param, index| {
        current_header[index] = param;
    }

    for (0..factor) |k| {
        @memset(value_map, null);
        for (header.params.items, current_header) |param, mapped| {
            if (param.id >= value_map.len) return error.InvalidOperand;
            value_map[param.id] = mapped;
        }
        for (loop.blocks) |block_id| {
            const original = blocks_by_id[block_id] orelse return false;
            if (original == header) continue;
            const clone = main_clones[k * block_count + block_id] orelse return false;
            for (original.params.items, 0..) |param, index| {
                if (param.id >= value_map.len) return error.InvalidOperand;
                if (index >= clone.params.items.len) return error.InvalidEdge;
                value_map[param.id] = clone.params.items[index];
            }
        }
        for (loop.blocks) |block_id| {
            const original = blocks_by_id[block_id] orelse return false;
            const clone = if (original == header)
                header_copies[k]
            else
                main_clones[k * block_count + block_id] orelse return false;
            try unroll.createCloneInstructions(func, original, clone, value_map);
        }
        clearClonedNames(loop, blocks_by_id, value_map);
        for (loop.blocks) |block_id| {
            const original = blocks_by_id[block_id] orelse return false;
            try unroll.linkCloneOperands(ctx_alloc, original, value_map);
        }
        for (loop.blocks) |block_id| {
            const original = blocks_by_id[block_id] orelse return false;
            const clone = if (original == header)
                header_copies[k]
            else
                main_clones[k * block_count + block_id] orelse return false;
            const term = original.last orelse return false;
            if (original == header) {
                const mapped_edge = try mapMainEdge(
                    ctx_alloc,
                    value_map,
                    canon.continuation_edge.*,
                    k,
                    factor,
                    header,
                    header_copies,
                    main,
                    main_clones,
                    block_count,
                );
                try unroll.appendBr(func, clone, term.ty, mapped_edge, term.source_loc);
                continue;
            }
            switch (term.extra) {
                .br => |edge| {
                    const mapped_edge = try mapMainEdge(
                        ctx_alloc,
                        value_map,
                        edge,
                        k,
                        factor,
                        header,
                        header_copies,
                        main,
                        main_clones,
                        block_count,
                    );
                    try unroll.appendBr(func, clone, term.ty, mapped_edge, term.source_loc);
                },
                .brif => |info| {
                    if (term.operands.len != 1) return false;
                    const condition = unroll.mapValue(value_map, term.operands[0]);
                    const then_edge = try mapMainEdge(
                        ctx_alloc,
                        value_map,
                        info.then_edge,
                        k,
                        factor,
                        header,
                        header_copies,
                        main,
                        main_clones,
                        block_count,
                    );
                    const else_edge = try mapMainEdge(
                        ctx_alloc,
                        value_map,
                        info.else_edge,
                        k,
                        factor,
                        header,
                        header_copies,
                        main,
                        main_clones,
                        block_count,
                    );
                    try unroll.appendBrIf(
                        func,
                        clone,
                        term.ty,
                        condition,
                        then_edge,
                        else_edge,
                        term.source_loc,
                    );
                },
                else => return false,
            }
        }
        if (k + 1 < factor) {
            for (canon.backedge.args, 0..) |maybe_arg, index| {
                const arg = maybe_arg orelse return false;
                next_header[index] = unroll.mapValue(value_map, arg);
            }
            @memcpy(current_header, next_header);
        }
    }

    @memset(value_map, null);
    for (remainder.params.items, 0..) |param, index| {
        const original_param = header.params.items[index];
        if (original_param.id >= value_map.len) return error.InvalidOperand;
        value_map[original_param.id] = param;
    }
    for (loop.blocks) |block_id| {
        const original = blocks_by_id[block_id] orelse return false;
        if (original == header) continue;
        const clone = remainder_clones[block_id] orelse return false;
        for (original.params.items, 0..) |param, index| {
            if (param.id >= value_map.len) return error.InvalidOperand;
            if (index >= clone.params.items.len) return error.InvalidEdge;
            value_map[param.id] = clone.params.items[index];
        }
    }
    for (loop.blocks) |block_id| {
        const original = blocks_by_id[block_id] orelse return false;
        const clone = if (original == header) remainder else remainder_clones[block_id] orelse return false;
        try unroll.createCloneInstructions(func, original, clone, value_map);
    }
    clearClonedNames(loop, blocks_by_id, value_map);
    for (loop.blocks) |block_id| {
        const original = blocks_by_id[block_id] orelse return false;
        try unroll.linkCloneOperands(ctx_alloc, original, value_map);
    }
    for (loop.blocks) |block_id| {
        const original = blocks_by_id[block_id] orelse return false;
        const clone = if (original == header) remainder else remainder_clones[block_id] orelse return false;
        const term = original.last orelse return false;
        if (original == header) {
            if (term.op != .brif or term.operands.len != 1) return false;
            const condition = unroll.mapValue(value_map, term.operands[0]);
            const then_original = func.edgePtr(term, .then_) orelse return false;
            const else_original = func.edgePtr(term, .else_) orelse return false;
            const then_edge = try mapRemainderEdge(
                ctx_alloc,
                value_map,
                then_original.*,
                loop,
                header,
                remainder,
                remainder_clones,
                block_count,
            );
            const else_edge = try mapRemainderEdge(
                ctx_alloc,
                value_map,
                else_original.*,
                loop,
                header,
                remainder,
                remainder_clones,
                block_count,
            );
            try unroll.appendBrIf(
                func,
                clone,
                term.ty,
                condition,
                then_edge,
                else_edge,
                term.source_loc,
            );
            continue;
        }
        switch (term.extra) {
            .br => |edge| {
                const mapped_edge = try mapRemainderEdge(
                    ctx_alloc,
                    value_map,
                    edge,
                    loop,
                    header,
                    remainder,
                    remainder_clones,
                    block_count,
                );
                try unroll.appendBr(func, clone, term.ty, mapped_edge, term.source_loc);
            },
            .brif => |info| {
                if (term.operands.len != 1) return false;
                const condition = unroll.mapValue(value_map, term.operands[0]);
                const then_edge = try mapRemainderEdge(
                    ctx_alloc,
                    value_map,
                    info.then_edge,
                    loop,
                    header,
                    remainder,
                    remainder_clones,
                    block_count,
                );
                const else_edge = try mapRemainderEdge(
                    ctx_alloc,
                    value_map,
                    info.else_edge,
                    loop,
                    header,
                    remainder,
                    remainder_clones,
                    block_count,
                );
                try unroll.appendBrIf(
                    func,
                    clone,
                    term.ty,
                    condition,
                    then_edge,
                    else_edge,
                    term.source_loc,
                );
            },
            else => return false,
        }
    }

    replaceOutsideUses(func, loop, header, value_map, old_value_count);

    for (loop.blocks) |block_id| {
        const old = blocks_by_id[block_id] orelse continue;
        var cur = old.first;
        while (cur) |value| : (cur = value.next) {
            value.block = null;
        }
        for (old.params.items) |param| {
            param.block = null;
        }
        old.first = null;
        old.last = null;
        unroll.removeBlockFromFunction(func, old);
    }
    edit.compactValues(func);
    try edit.rebuildPreds(func);
    if (canon.instruction_count <= merge_instruction_limit) {
        try mergeGeneratedBlocks(func, block_count);
    }
    edit.compactValues(func);
    try edit.rebuildPreds(func);
    return true;
}

fn replaceOutsideUses(
    func: *Function,
    loop: *const Loop,
    header: *Block,
    value_map: []const ?*Value,
    old_value_count: usize,
) void {
    var cur = header.first;
    while (cur) |value| : (cur = value.next) {
        if (value.isTerminator()) break;
        const id: usize = @intCast(value.id);
        if (id >= old_value_count) break;
        const replacement = value_map[id] orelse continue;
        replaceOutsideValue(func, loop, value, replacement);
    }
    for (header.params.items) |param| {
        const id: usize = @intCast(param.id);
        if (id >= old_value_count) continue;
        const replacement = value_map[id] orelse continue;
        replaceOutsideValue(func, loop, param, replacement);
    }
}

fn replaceOutsideValue(func: *Function, loop: *const Loop, old: *Value, new: *Value) void {
    if (old == new) return;
    for (func.blocks.items) |block| {
        if (loops_mod.contains(loop, block.id)) continue;
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            for (value.operands) |*operand| {
                if (operand.* == old) operand.* = new;
            }
            const frame_state = @constCast(value.frame_state);
            for (frame_state) |*operand| {
                if (operand.* == old) operand.* = new;
            }
            var value_edges = value.edges();
            while (value_edges.next()) |edge| {
                replaceInEdgeArgs(edge.args, old, new);
            }
        }
    }
}

fn replaceInEdgeArgs(args: []?*Value, old: *Value, new: *Value) void {
    for (args) |*maybe_arg| {
        const arg = maybe_arg.* orelse continue;
        if (arg == old) maybe_arg.* = new;
    }
}

pub fn mergeGeneratedBlocks(func: *Function, min_block_id: usize) !void {
    var merged = true;
    while (merged) {
        merged = false;
        var index: usize = 0;
        while (index < func.blocks.items.len) {
            const block = func.blocks.items[index];
            if (block.id < min_block_id) {
                index += 1;
                continue;
            }
            if (try mergeSuccessor(func, block, min_block_id)) {
                merged = true;
                try edit.rebuildPreds(func);
                index = 0;
                continue;
            }
            index += 1;
        }
    }
}

fn mergeSuccessor(func: *Function, block: *Block, min_block_id: usize) !bool {
    const term = block.last orelse return false;
    if (term.op != .br) return false;
    const edge = switch (term.extra) {
        .br => |br_edge| br_edge,
        else => return false,
    };
    const target = edge.block;
    if (target == block or target.id < min_block_id) return false;
    if (target.preds.items.len != 1) return false;
    if (target.preds.items[0].block != block) return false;
    if (target.params.items.len != edge.args.len) return false;

    for (target.params.items, 0..) |param, param_index| {
        const arg = edge.args[param_index] orelse return false;
        func.replaceAllUses(param, arg);
    }

    edit.unlinkInstruction(block, term);
    term.block = null;

    var cur = target.first;
    while (cur) |inst| {
        const next = inst.next;
        try func.appendInst(block, inst);
        cur = next;
    }
    for (target.params.items) |param| {
        param.block = null;
        param.param_index = 0;
    }
    target.first = null;
    target.last = null;
    unroll.removeBlockFromFunction(func, target);
    return true;
}

fn buildGuard(
    func: *Function,
    canon: Canonical,
    main: *Block,
    step_const: *Value,
    factor: usize,
) !*Value {
    const i1_ty = canon.condition_ty;
    const pred = if (canon.continue_on_true) canon.pred else plan.negatePred(canon.pred);
    const loc = canon.header.last.?.source_loc;

    if (factor >= 2 and canon.iv_on_left and canon.iv.ty.bits >= 8 and int_arith.isOne(canon.step_bytes)) {
        const add_monotonic = canon.update_op == .add and
            (pred == .slt or pred == .sle or pred == .ult or pred == .ule);
        const sub_monotonic = canon.update_op == .sub and
            (pred == .sgt or pred == .sge or pred == .ugt or pred == .uge);
        if (add_monotonic or sub_monotonic) {
            return buildMonotonicGuard(func, canon, main, factor, pred, add_monotonic);
        }
    }

    var current_iv = main.params.items[canon.iv_index];
    var guard: ?*Value = null;

    for (0..factor) |k| {
        if (k > 0) {
            const operands = [_]*Value{ current_iv, step_const };
            const next_iv = try func.newValue(canon.update_op, canon.iv.ty, &operands, .{}, .none);
            next_iv.source_loc = loc;
            try func.appendInst(main, next_iv);
            current_iv = next_iv;
        }
        const cmp_operands = if (canon.iv_on_left)
            [_]*Value{ current_iv, canon.bound }
        else
            [_]*Value{ canon.bound, current_iv };
        const comparison = try func.newValue(.icmp, i1_ty, &cmp_operands, .{}, .{ .cmp = pred });
        comparison.source_loc = loc;
        try func.appendInst(main, comparison);
        if (guard) |previous| {
            const and_operands = [_]*Value{ previous, comparison };
            const combined = try func.newValue(.and_, i1_ty, &and_operands, .{}, .none);
            combined.source_loc = loc;
            try func.appendInst(main, combined);
            guard = combined;
        } else {
            guard = comparison;
        }
    }
    return guard.?;
}

fn buildMonotonicGuard(
    func: *Function,
    canon: Canonical,
    main: *Block,
    factor: usize,
    pred: CmpPred,
    add_monotonic: bool,
) !*Value {
    const i1_ty = canon.condition_ty;
    const loc = canon.header.last.?.source_loc;
    const ctx_alloc = func.module.ctx.alloc;
    const span_bytes = try ctx_alloc.alloc(u8, canon.iv.ty.sizeBytes());
    @memset(span_bytes, 0);
    span_bytes[0] = @intCast(factor - 1);
    const span_const = try func.newValue(
        .const_int,
        canon.iv.ty,
        &.{},
        .{},
        .{ .int_const = span_bytes },
    );
    span_const.source_loc = loc;
    try func.appendInst(main, span_const);

    const iv0 = main.params.items[canon.iv_index];
    const last_operands = [_]*Value{ iv0, span_const };
    const last_iv = try func.newValue(canon.update_op, canon.iv.ty, &last_operands, .{}, .none);
    last_iv.source_loc = loc;
    try func.appendInst(main, last_iv);

    const signed = pred == .slt or pred == .sle or pred == .sgt or pred == .sge;
    const wrap_pred: CmpPred = if (add_monotonic)
        (if (signed) .sgt else .ugt)
    else
        (if (signed) .slt else .ult);
    const wrap_operands = if (add_monotonic)
        [_]*Value{ last_iv, iv0 }
    else
        [_]*Value{ last_iv, iv0 };
    const wrap_check = try func.newValue(.icmp, i1_ty, &wrap_operands, .{}, .{ .cmp = wrap_pred });
    wrap_check.source_loc = loc;
    try func.appendInst(main, wrap_check);

    const cond_operands = [_]*Value{ last_iv, canon.bound };
    const last_check = try func.newValue(.icmp, i1_ty, &cond_operands, .{}, .{ .cmp = pred });
    last_check.source_loc = loc;
    try func.appendInst(main, last_check);

    const and_operands = [_]*Value{ wrap_check, last_check };
    const guard = try func.newValue(.and_, i1_ty, &and_operands, .{}, .none);
    guard.source_loc = loc;
    try func.appendInst(main, guard);
    return guard;
}

fn clearClonedNames(loop: *const Loop, blocks_by_id: []?*Block, value_map: []?*Value) void {
    for (loop.blocks) |block_id| {
        const block = blocks_by_id[block_id] orelse continue;
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.isTerminator()) break;
            const id: usize = @intCast(value.id);
            if (id >= value_map.len) continue;
            const clone = value_map[id] orelse continue;
            clone.name = null;
        }
    }
}

fn mapMainEdge(
    alloc: std.mem.Allocator,
    value_map: []const ?*Value,
    edge: Edge,
    iteration: usize,
    factor: usize,
    header: *Block,
    header_copies: []const *Block,
    main: *Block,
    clones: []const ?*Block,
    block_count: usize,
) !Edge {
    if (edge.block == header) {
        if (iteration + 1 < factor) {
            return .{ .block = header_copies[iteration + 1], .args = &.{} };
        }
        return unroll.buildMappedEdge(alloc, value_map, edge, main);
    }
    const target_id: usize = @intCast(edge.block.id);
    if (target_id >= block_count) return error.InvalidEdge;
    const clone = clones[iteration * block_count + target_id] orelse return error.InvalidEdge;
    return unroll.buildMappedEdge(alloc, value_map, edge, clone);
}

fn mapRemainderEdge(
    alloc: std.mem.Allocator,
    value_map: []const ?*Value,
    edge: Edge,
    loop: *const Loop,
    header: *Block,
    remainder: *Block,
    clones: []const ?*Block,
    block_count: usize,
) !Edge {
    if (edge.block == header) {
        return unroll.buildMappedEdge(alloc, value_map, edge, remainder);
    }
    if (!loops_mod.contains(loop, edge.block.id)) {
        return unroll.buildMappedEdge(alloc, value_map, edge, edge.block);
    }
    const target_id: usize = @intCast(edge.block.id);
    if (target_id >= block_count) return error.InvalidEdge;
    const clone = clones[target_id] orelse return error.InvalidEdge;
    return unroll.buildMappedEdge(alloc, value_map, edge, clone);
}
