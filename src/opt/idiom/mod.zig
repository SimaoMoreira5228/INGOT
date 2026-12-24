const std = @import("std");
const ir = @import("../../ir/mod.zig");

pub const bit = @import("bit/mod.zig");
const int_arith = @import("../../ir/int_arith.zig");
const loops_mod = @import("../../analysis/loops.zig");
const dominators = @import("../../analysis/dominators.zig");
const edit = @import("../../ir/edit.zig");
const loop_legality = @import("../../vec/loop/legality.zig");
const loop_memory = @import("../../vec/loop/memory.zig");

const Value = ir.Value;
const Block = ir.Block;
const Edge = ir.Edge;
const Type = ir.Type;
const Function = ir.Function;
const Loop = loops_mod.Loop;
const Loops = loops_mod.Loops;
const CmpPred = ir.CmpPred;

const marker_prefix = "__ingot_idiom";

const Kind = enum {
    memset,
    memcpy,
};

const Access = struct {
    instruction: *Value,
    root: *Value,
    const_offset: i128,
};

const Match = struct {
    kind: Kind,
    loop: *const Loop,
    header: *Block,
    body: *Block,
    latch: ?*Block,
    header_term: *Value,
    outside_edge: *Edge,
    exit_edge: *Edge,
    iv: *Value,
    bound: *Value,
    pred: CmpPred,
    initial_iv: *Value,
    initial_args: []?*Value,
    elem_ty: *const Type,
    elem_size: u32,
    store: *Value,
    load: ?*Value,
    fill_byte: ?u8,
    fill_value: ?*Value,
    dst: Access,
    src: ?Access,
};

pub fn recognizeIdioms(temp: std.mem.Allocator, func: *Function) std.mem.Allocator.Error!bool {
    if (func.gc_strategy != null) return false;
    var changed = false;
    var attempts: usize = 0;
    while (attempts < 64) : (attempts += 1) {
        if (!try recognizeOnce(temp, func)) break;
        changed = true;
    }
    return changed;
}

fn recognizeOnce(temp: std.mem.Allocator, func: *Function) std.mem.Allocator.Error!bool {
    if (func.entry == null) return false;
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
        const matched = try matchLoop(func, loop, &loops, &dom, blocks_by_id) orelse continue;
        try rewrite(func, matched);
        try edit.rebuildPreds(func);
        return true;
    }
    return false;
}

fn matchLoop(
    func: *Function,
    loop: *const Loop,
    loops: *const Loops,
    dom: *const dominators.Dominators,
    blocks_by_id: []?*Block,
) std.mem.Allocator.Error!?Match {
    if (loop.parent != null) return null;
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
            if (std.mem.startsWith(u8, name, marker_prefix)) return null;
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
    if (header.params.items.len != 1) return null;
    if (outside.args.len != 1 or backedge.args.len != 1) return null;
    const iv = header.params.items[0];
    const initial_iv = outside.args[0] orelse return null;
    const initial_args = outside.args;

    var cur_header = header.first;
    while (cur_header) |value| : (cur_header = value.next) {
        if (value == header.last) break;
        if (!allowedPure(value)) return null;
    }

    const header_term = header.last orelse return null;
    if (header_term.op != .brif or header_term.operands.len != 1) return null;
    const header_info = switch (header_term.extra) {
        .brif => |*info| info,
        else => return null,
    };
    const then_in = loops_mod.contains(loop, header_info.then_edge.block.id);
    const else_in = loops_mod.contains(loop, header_info.else_edge.block.id);
    if (then_in == else_in) return null;
    const continue_on_true = then_in;
    const continuation_edge = if (then_in) &header_info.then_edge else &header_info.else_edge;
    const exit_edge = if (then_in) &header_info.else_edge else &header_info.then_edge;
    if (loops_mod.contains(loop, exit_edge.block.id)) return null;
    if (exit_edge.args.len != 0) return null;

    const unwrapped = loop_legality.unwrapCondition(header_term.operands[0], header) orelse return null;
    const condition = unwrapped.condition;
    if (condition.block != header) return null;
    const inner_pred = switch (condition.extra) {
        .cmp => |cmp| cmp,
        else => return null,
    };
    const raw_pred = if (unwrapped.invert) loop_legality.negatePred(inner_pred) else inner_pred;
    const lhs = condition.operands[0];
    const rhs = condition.operands[1];

    var iv_on_left = false;
    var bound: *Value = undefined;
    if (lhs == iv) {
        bound = rhs;
        iv_on_left = true;
    } else if (rhs == iv) {
        bound = lhs;
        iv_on_left = false;
    } else return null;

    if (!iv.ty.isInt() or iv.ty.bits != 64) return null;
    if (!bound.ty.eql(iv.ty)) return null;
    if (!loop_legality.cleanValue(bound)) return null;
    if (definedInLoop(bound, loop)) return null;
    if (initial_iv.secret or initial_iv.frame_state.len != 0) return null;
    if (loop_memory.constIntValue(initial_iv) != 0) return null;

    var pred = if (continue_on_true) raw_pred else loop_legality.negatePred(raw_pred);
    if (!iv_on_left) pred = loop_legality.flipPred(pred);
    if (pred != .slt and pred != .ult) return null;

    const body = continuation_edge.block;
    if (body == header) return null;
    if (body.params.items.len != 0 or continuation_edge.args.len != 0) return null;
    if (body.preds.items.len != 1 or body.preds.items[0].block != header) return null;
    const body_term = body.last orelse return null;
    if (body_term.op != .br) return null;
    const body_br = switch (body_term.extra) {
        .br => |edge| edge,
        else => return null,
    };

    var latch: ?*Block = null;
    if (body_br.block == header) {
        if (loop.blocks.len != 2) return null;
    } else {
        if (loop.blocks.len != 3) return null;
        const candidate = body_br.block;
        if (candidate == header or candidate == body) return null;
        if (!loops_mod.contains(loop, candidate.id)) return null;
        if (candidate.params.items.len != 0) return null;
        if (candidate.preds.items.len != 1 or candidate.preds.items[0].block != body) return null;
        const candidate_term = candidate.last orelse return null;
        if (candidate_term.op != .br) return null;
        const candidate_br = switch (candidate_term.extra) {
            .br => |edge| edge,
            else => return null,
        };
        if (candidate_br.block != header) return null;
        latch = candidate;
    }

    const back_iv = backedge.args[0] orelse return null;
    if (back_iv.op != .add or !back_iv.ty.eql(iv.ty)) return null;
    if (!loop_legality.cleanValue(back_iv)) return null;
    if (ir.flagsToBits(back_iv.flags) != 0) return null;
    if (back_iv.operands.len != 2) return null;
    const step_ok = isOne(back_iv.operands[1]) and back_iv.operands[0] == iv or
        isOne(back_iv.operands[0]) and back_iv.operands[1] == iv;
    if (!step_ok) return null;
    if (back_iv.block == null or !loops_mod.contains(loop, back_iv.block.?.id)) return null;

    if (hasOutsideLoopUse(func, loop)) return null;

    var loads: [4]*Value = undefined;
    var load_count: usize = 0;
    var stores: [4]*Value = undefined;
    var store_count: usize = 0;
    const scan_ok = try scanMemory(body, latch, &loads, &load_count, &stores, &store_count);
    if (!scan_ok) return null;
    if (store_count != 1) return null;

    const store = stores[0];
    const stored = store.operands[1];
    const store_ty = stored.ty;
    if (!store_ty.isInt()) return null;
    const elem_size: u32 = store_ty.sizeBytes();
    if (elem_size != 1 and elem_size != 2 and elem_size != 4 and elem_size != 8) return null;
    if (store.operands.len != 2 or !store.operands[0].ty.isPointer()) return null;
    const store_mem = memoryInfo(store) orelse return null;
    if (store_mem.volatile_) return null;
    const resolved_store = loop_memory.resolveAccess(store.operands[0], iv, loop, store_ty) orelse return null;
    if (resolved_store.elem_size != elem_size) return null;
    const dst = Access{
        .instruction = store,
        .root = resolved_store.root,
        .const_offset = resolved_store.const_offset,
    };

    if (load_count == 0) {
        if (store.operands.len != 2) return null;
        if (!loop_legality.cleanValue(store)) return null;
        if (ir.flagsToBits(store.flags) != 0) return null;
        var fill_byte: ?u8 = null;
        var fill_value: ?*Value = null;
        if (elem_size == 1) {
            if (!stored.ty.isInt() or stored.ty.bits != 8) return null;
            if (stored.secret or !isInvariantExpression(stored, loop, 0)) return null;
            fill_value = stored;
        } else {
            if (stored.op != .const_int) return null;
            const bytes = switch (stored.extra) {
                .int_const => |b| b,
                else => return null,
            };
            if (bytes.len != elem_size) return null;
            const first = bytes[0];
            for (bytes[1..]) |byte| {
                if (byte != first) return null;
            }
            fill_byte = first;
        }
        if (!validRoot(dst.root) or !validOffset(dst.const_offset)) return null;
        if (symbolDefined(func.module, "memset")) return null;
        return Match{
            .kind = .memset,
            .loop = loop,
            .header = header,
            .body = body,
            .latch = latch,
            .header_term = header_term,
            .outside_edge = outside,
            .exit_edge = exit_edge,
            .iv = iv,
            .bound = bound,
            .pred = pred,
            .initial_iv = initial_iv,
            .initial_args = initial_args,
            .elem_ty = store_ty,
            .elem_size = elem_size,
            .store = store,
            .load = null,
            .fill_byte = fill_byte,
            .fill_value = fill_value,
            .dst = dst,
            .src = null,
        };
    }

    if (load_count != 1) return null;
    const load = loads[0];
    const stored_source = stripIdentityCast(stored) orelse return null;
    if (stored_source != load) return null;
    if (!load.ty.eql(store_ty)) return null;
    if (!loop_legality.cleanValue(store) or !loop_legality.cleanValue(load)) return null;
    if (ir.flagsToBits(store.flags) != 0 or ir.flagsToBits(load.flags) != 0) return null;
    const load_mem = memoryInfo(load) orelse return null;
    if (load_mem.volatile_) return null;
    if (load.operands.len != 1 or !load.operands[0].ty.isPointer()) return null;
    const resolved_load = loop_memory.resolveAccess(load.operands[0], iv, loop, store_ty) orelse return null;
    if (resolved_load.elem_size != elem_size) return null;
    const src = Access{
        .instruction = load,
        .root = resolved_load.root,
        .const_offset = resolved_load.const_offset,
    };

    if (!validRoot(dst.root) or !validOffset(dst.const_offset)) return null;
    if (!validRoot(src.root) or !validOffset(src.const_offset)) return null;
    if (symbolDefined(func.module, "memcpy")) return null;
    return Match{
        .kind = .memcpy,
        .loop = loop,
        .header = header,
        .body = body,
        .latch = latch,
        .header_term = header_term,
        .outside_edge = outside,
        .exit_edge = exit_edge,
        .iv = iv,
        .bound = bound,
        .pred = pred,
        .initial_iv = initial_iv,
        .initial_args = initial_args,
        .elem_ty = store_ty,
        .elem_size = elem_size,
        .store = store,
        .load = load,
        .fill_byte = null,
        .fill_value = null,
        .dst = dst,
        .src = src,
    };
}

fn scanMemory(
    body: *Block,
    latch: ?*Block,
    loads: *[4]*Value,
    load_count: *usize,
    stores: *[4]*Value,
    store_count: *usize,
) std.mem.Allocator.Error!bool {
    const blocks = [2]?*Block{ body, latch };
    for (blocks) |maybe_block| {
        const block = maybe_block orelse continue;
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.isTerminator()) continue;
            if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return false;
            switch (value.op) {
                .load => {
                    if (!allowedPureMemory(value)) return false;
                    if (load_count.* >= loads.len) return false;
                    if (latch != null and block == latch.?) return false;
                    loads[load_count.*] = value;
                    load_count.* += 1;
                },
                .store => {
                    if (!allowedPureMemory(value)) return false;
                    if (store_count.* >= stores.len) return false;
                    if (latch != null and block == latch.?) return false;
                    stores[store_count.*] = value;
                    store_count.* += 1;
                },
                else => {
                    if (!allowedPure(value)) return false;
                    if (value.op == .ptradd and value.flags.inbounds) return false;
                },
            }
        }
    }
    return true;
}

fn allowedPureMemory(value: *const Value) bool {
    if (ir.flagsToBits(value.flags) != 0) return false;
    const mem = memoryInfo(value) orelse return false;
    if (mem.volatile_) return false;
    if (mem.alignment == 0 or !std.math.isPowerOfTwo(mem.alignment)) return false;
    if (value.operands.len == 0) return false;
    if (!value.operands[0].ty.isPointer()) return false;
    return true;
}

fn allowedPure(value: *const Value) bool {
    if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return false;
    if (ir.flagsToBits(value.flags) != 0) return false;
    return switch (value.op) {
        .const_int, .const_null, .icmp, .and_, .or_, .xor, .add, .sub, .mul, .shl, .lshr, .ashr, .ptradd, .bitcast, .sext, .zext, .trunc => true,
        else => false,
    };
}

fn memoryInfo(value: *const Value) ?ir.MemoryInfo {
    return switch (value.extra) {
        .memory => |info| info,
        else => null,
    };
}

fn isOne(value: *const Value) bool {
    if (value.op != .const_int) return false;
    const bytes = switch (value.extra) {
        .int_const => |b| b,
        else => return false,
    };
    return int_arith.isOne(bytes);
}

fn stripIdentityCast(start: *Value) ?*Value {
    var current = start;
    var depth: usize = 0;
    while (depth < 8) : (depth += 1) {
        if (current.op != .trunc) return current;
        if (current.operands.len != 1) return null;
        const inner = current.operands[0];
        if (inner.op != .zext and inner.op != .sext) return null;
        if (inner.operands.len != 1) return null;
        const source = inner.operands[0];
        if (!source.ty.eql(current.ty)) return null;
        current = source;
    }
    return null;
}

fn isInvariantExpression(value: *const Value, loop: *const Loop, depth: usize) bool {
    if (depth > 64) return false;
    if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return false;
    const block = value.block orelse return true;
    if (!loops_mod.contains(loop, block.id)) return true;
    if (!allowedPure(value)) return false;
    for (value.operands) |operand| {
        if (!isInvariantExpression(operand, loop, depth + 1)) return false;
    }
    return true;
}

fn definedInLoop(value: *const Value, loop: *const Loop) bool {
    const block = value.block orelse return false;
    return loops_mod.contains(loop, block.id);
}

fn hasOutsideLoopUse(func: *Function, loop: *const Loop) bool {
    for (func.blocks.items) |block| {
        if (loops_mod.contains(loop, block.id)) continue;
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            for (value.operands) |operand| {
                if (operand.block) |def_block| {
                    if (loops_mod.contains(loop, def_block.id)) return true;
                }
            }
            for (value.frame_state) |operand| {
                if (operand.block) |def_block| {
                    if (loops_mod.contains(loop, def_block.id)) return true;
                }
            }
            switch (value.extra) {
                .br => |edge| if (edgeUsesLoopValue(edge, loop)) return true,
                .brif => |info| {
                    if (edgeUsesLoopValue(info.then_edge, loop)) return true;
                    if (edgeUsesLoopValue(info.else_edge, loop)) return true;
                },
                else => {},
            }
        }
    }
    return false;
}

fn edgeUsesLoopValue(edge: Edge, loop: *const Loop) bool {
    for (edge.args) |maybe| {
        const arg = maybe orelse continue;
        if (arg.block) |def_block| {
            if (loops_mod.contains(loop, def_block.id)) return true;
        }
    }
    return false;
}

fn validRoot(root: *Value) bool {
    if (root.secret) return false;
    if (root.ty.isPointer()) return true;
    return root.ty.isInt() and root.ty.bits == 64;
}

fn validOffset(offset: i128) bool {
    return std.math.cast(i64, offset) != null;
}

fn symbolDefined(module: *ir.Module, name: []const u8) bool {
    if (module.findFunction(name) != null) return true;
    for (module.globals.items) |global| {
        if (std.mem.eql(u8, global.name, name)) return true;
    }
    return false;
}

const Builder = struct {
    func: *Function,
    i1_ty: *const Type,
    i32_ty: *const Type,
    i64_ty: *const Type,
    ptr_ty: *const Type,
    void_ty: *const Type,

    fn emit(self: *Builder, block: *Block, op: ir.Op, ty: *const Type, operands: []const *Value, extra: ir.Extra, loc: ?ir.SourceLoc) std.mem.Allocator.Error!*Value {
        const value = try self.func.newValue(op, ty, operands, .{}, extra);
        value.source_loc = loc;
        try self.func.appendInst(block, value);
        return value;
    }

    fn emitBinary(self: *Builder, block: *Block, op: ir.Op, ty: *const Type, lhs: *Value, rhs: *Value, loc: ?ir.SourceLoc) std.mem.Allocator.Error!*Value {
        return self.emit(block, op, ty, &.{ lhs, rhs }, .none, loc);
    }

    fn emitIcmp(self: *Builder, block: *Block, pred: CmpPred, lhs: *Value, rhs: *Value, loc: ?ir.SourceLoc) std.mem.Allocator.Error!*Value {
        return self.emit(block, .icmp, self.i1_ty, &.{ lhs, rhs }, .{ .cmp = pred }, loc);
    }

    fn emitConstInt(self: *Builder, block: *Block, ty: *const Type, value: i128, loc: ?ir.SourceLoc) std.mem.Allocator.Error!*Value {
        const alloc = self.func.module.ctx.alloc;
        const bytes = ir.intConstFromI128(alloc, ty, value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
        return self.emit(block, .const_int, ty, &.{}, .{ .int_const = bytes }, loc);
    }

    fn emitBr(self: *Builder, block: *Block, edge: Edge, loc: ?ir.SourceLoc) std.mem.Allocator.Error!void {
        _ = try self.emit(block, .br, self.void_ty, &.{}, .{ .br = edge }, loc);
    }

    fn emitBrIf(self: *Builder, block: *Block, cond: *Value, then_edge: Edge, else_edge: Edge, loc: ?ir.SourceLoc) std.mem.Allocator.Error!void {
        _ = try self.emit(block, .brif, self.void_ty, &.{cond}, .{ .brif = .{ .then_edge = then_edge, .else_edge = else_edge } }, loc);
    }
};

fn rewrite(func: *Function, matched: Match) std.mem.Allocator.Error!void {
    const ctx = func.module.ctx;
    const alloc = ctx.alloc;
    var builder = Builder{
        .func = func,
        .i1_ty = ctx.typeInt(1) catch unreachable,
        .i32_ty = ctx.typeInt(32) catch unreachable,
        .i64_ty = ctx.typeInt(64) catch unreachable,
        .ptr_ty = ctx.typePtr(0) catch unreachable,
        .void_ty = ctx.typeVoid() catch unreachable,
    };

    const loc = matched.store.source_loc orelse matched.header_term.source_loc;
    const entry = try func.createBlock(null);
    const guard_block = try func.createBlock(null);
    const call_block = try func.createBlock(null);
    const exit_block = matched.exit_edge.block;
    const empty_args = try alloc.alloc(?*Value, 0);

    const symbolic_name: []const u8 = if (matched.kind == .memset) "memset" else "memcpy";

    matched.outside_edge.* = .{ .block = entry, .args = empty_args };

    const cond0 = try builder.emitIcmp(entry, matched.pred, matched.initial_iv, matched.bound, loc);

    const dst_ptr = try buildStartPointer(&builder, entry, matched.dst, loc);
    var call_args_buf: [3]*Value = undefined;
    call_args_buf[0] = dst_ptr;
    if (matched.kind == .memset) {
        if (matched.fill_byte) |byte| {
            call_args_buf[1] = try builder.emitConstInt(entry, builder.i32_ty, @intCast(byte), loc);
        } else if (matched.fill_value) |value| {
            const materialized = try materializeInvariant(&builder, entry, value, matched.loop, loc);
            call_args_buf[1] = try builder.emit(entry, .zext, builder.i32_ty, &.{materialized}, .none, loc);
        } else unreachable;
        call_args_buf[2] = try buildSize(&builder, entry, matched.bound, matched.elem_size, builder.i64_ty, loc);
    } else {
        const src_access = matched.src orelse unreachable;
        const src_ptr = try buildStartPointer(&builder, entry, src_access, loc);
        call_args_buf[1] = src_ptr;
        call_args_buf[2] = try buildSize(&builder, entry, matched.bound, matched.elem_size, builder.i64_ty, loc);
    }

    var guard: ?*Value = null;
    if (matched.elem_size > 1) {
        const max_delta: i128 = @divTrunc(@as(i128, std.math.maxInt(i64)), @as(i128, matched.elem_size));
        const max_const = try builder.emitConstInt(entry, builder.i64_ty, max_delta, loc);
        guard = try builder.emitIcmp(entry, .ule, matched.bound, max_const, loc);
    }
    if (matched.kind == .memcpy) {
        const src_access = matched.src orelse unreachable;
        const disjoint_known = knownDisjointRoots(matched.dst.root, src_access.root);
        if (!disjoint_known) {
            const size_value = call_args_buf[2];
            const dst_end = try builder.emit(entry, .ptradd, builder.ptr_ty, &.{ dst_ptr, size_value }, .none, loc);
            const src_end = try builder.emit(entry, .ptradd, builder.ptr_ty, &.{ call_args_buf[1], size_value }, .none, loc);
            const first = try builder.emitIcmp(entry, .ule, dst_end, call_args_buf[1], loc);
            const second = try builder.emitIcmp(entry, .ule, src_end, dst_ptr, loc);
            const disjoint = try builder.emitBinary(entry, .or_, builder.i1_ty, first, second, loc);
            guard = if (guard) |existing|
                try builder.emitBinary(entry, .and_, builder.i1_ty, existing, disjoint, loc)
            else
                disjoint;
        }
    }

    try builder.emitBrIf(entry, cond0, .{ .block = guard_block, .args = empty_args }, .{ .block = exit_block, .args = empty_args }, loc);

    if (guard) |guard_value| {
        const fallback_args = try alloc.alloc(?*Value, matched.initial_args.len);
        @memcpy(fallback_args, matched.initial_args);
        try builder.emitBrIf(
            guard_block,
            guard_value,
            .{ .block = call_block, .args = empty_args },
            .{ .block = matched.header, .args = fallback_args },
            loc,
        );
    } else {
        try builder.emitBr(guard_block, .{ .block = call_block, .args = empty_args }, loc);
    }

    const call = try builder.emit(call_block, .call, builder.void_ty, call_args_buf[0..3], .{ .call = .{
        .cc = .c,
        .callee = .{ .symbol = symbolic_name },
        .tail = false,
    } }, loc);
    _ = call;
    try builder.emitBr(call_block, .{ .block = exit_block, .args = empty_args }, loc);

    const marker = try std.fmt.allocPrint(alloc, "{s}_{d}", .{ marker_prefix, matched.header.id });
    matched.header.name = marker;
}

fn materializeInvariant(
    builder: *Builder,
    block: *Block,
    value: *Value,
    loop: *const Loop,
    loc: ?ir.SourceLoc,
) std.mem.Allocator.Error!*Value {
    if (value.block) |def_block| {
        if (!loops_mod.contains(loop, def_block.id)) return value;
    } else return value;
    var operands: [2]*Value = undefined;
    if (value.operands.len > operands.len) unreachable;
    for (value.operands, 0..) |operand, index| {
        operands[index] = try materializeInvariant(builder, block, operand, loop, loc);
    }
    return builder.emit(block, value.op, value.ty, operands[0..value.operands.len], value.extra, loc);
}

fn buildStartPointer(builder: *Builder, block: *Block, access: Access, loc: ?ir.SourceLoc) std.mem.Allocator.Error!*Value {
    var root_ptr = access.root;
    if (!root_ptr.ty.isPointer()) {
        if (!root_ptr.ty.isInt() or root_ptr.ty.bits != 64) unreachable;
        root_ptr = try builder.emit(block, .bitcast, builder.ptr_ty, &.{root_ptr}, .none, loc);
    }
    const offset = std.math.cast(i64, access.const_offset) orelse unreachable;
    if (offset == 0) return root_ptr;
    const offset_value = try builder.emitConstInt(block, builder.i64_ty, offset, loc);
    return builder.emit(block, .ptradd, builder.ptr_ty, &.{ root_ptr, offset_value }, .none, loc);
}

fn buildSize(builder: *Builder, block: *Block, bound: *Value, elem_size: u32, i64_ty: *const Type, loc: ?ir.SourceLoc) std.mem.Allocator.Error!*Value {
    if (elem_size == 1) return bound;
    const size_const = try builder.emitConstInt(block, i64_ty, @intCast(elem_size), loc);
    return builder.emitBinary(block, .mul, i64_ty, bound, size_const, loc);
}

fn knownDisjointRoots(a: *Value, b: *Value) bool {
    const root_a = loop_memory.classifyRoot(a);
    const root_b = loop_memory.classifyRoot(b);
    if (!loop_memory.isKnownRoot(root_a) or !loop_memory.isKnownRoot(root_b)) return false;
    return !loop_memory.sameRoot(root_a, root_b);
}
