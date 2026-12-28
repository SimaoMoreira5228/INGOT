const std = @import("std");
const ir = @import("../../ir/mod.zig");
const loops_mod = @import("../../analysis/loops.zig");
const dominators = @import("../../analysis/dominators.zig");
const edit = @import("../../ir/edit.zig");
const memory_ssa = @import("memory_ssa.zig");
const unroll = @import("../loop/unroll.zig");

const Value = ir.Value;
const Block = ir.Block;
const Edge = ir.Edge;
const Function = ir.Function;
const Loop = loops_mod.Loop;
const Loops = loops_mod.Loops;
const Dominators = dominators.Dominators;
const Access = memory_ssa.Access;

pub const exit_prefix = "__ingot_scalar_exit";
const max_iterations: usize = 64;
const max_loop_blocks: usize = 128;
const max_memory_sites: usize = 512;

const SiteKind = enum {
    load,
    store,
};

const Site = struct {
    value: *Value,
    kind: SiteKind,
    access: Access,
    ty: *const ir.Type,
};

const Match = struct {
    header: *Block,
    source: *Block,
    outside_edge: *Edge,
    exit_edge: *Edge,
    root: *Value,
    offset: i128,
    var_ty: *const ir.Type,
    mem: ir.MemoryInfo,
    sites: []Site,
    loc: ?ir.SourceLoc,
};

pub fn replaceLoopScalars(temp: std.mem.Allocator, func: *Function) !bool {
    if (func.entry == null) return false;
    if (func.gc_strategy != null) return false;

    var changed = false;
    var attempts: usize = 0;
    while (attempts < max_iterations) : (attempts += 1) {
        if (!try replaceOnce(temp, func)) break;
        changed = true;
    }
    return changed;
}

fn replaceOnce(temp: std.mem.Allocator, func: *Function) !bool {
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
        const matched = try matchLoop(temp, func, loop, &dom, blocks_by_id) orelse continue;
        try performVersion(temp, func, loop, matched, &dom, blocks_by_id);
        try edit.rebuildPreds(func);
        return true;
    }
    return false;
}

fn matchLoop(
    temp: std.mem.Allocator,
    func: *Function,
    loop: *const Loop,
    dom: *const Dominators,
    blocks_by_id: []?*Block,
) !?Match {
    if (loop.blocks.len < 2 or loop.blocks.len > max_loop_blocks) return null;
    if (loop.header_id >= blocks_by_id.len) return null;
    const header = blocks_by_id[loop.header_id] orelse return null;
    if (header == func.entry) return null;
    if (!dom.isReachable(header)) return null;

    for (loop.blocks) |block_id| {
        if (block_id >= blocks_by_id.len) return null;
        const block = blocks_by_id[block_id] orelse return null;
        if (!dom.dominatesId(header.id, block.id)) return null;
        if (block.name) |name| {
            if (isGeneratedMarker(name)) return null;
        }
        const term = block.last orelse return null;
        if (term.op != .br and term.op != .brif) return null;
        if (term.secret or term.frame_state.len != 0 or term.trap_code != 0) return null;
        if (block != header) {
            for (block.preds.items) |pred| {
                if (!loops_mod.contains(loop, pred.block.id)) return null;
            }
            switch (term.extra) {
                .br => |edge| {
                    if (!loops_mod.contains(loop, edge.block.id)) return null;
                },
                .brif => |info| {
                    if (!loops_mod.contains(loop, info.then_edge.block.id)) return null;
                    if (!loops_mod.contains(loop, info.else_edge.block.id)) return null;
                },
                else => return null,
            }
        }
    }

    var outside_edge: ?*Edge = null;
    var source: ?*Block = null;
    var backedge: ?*Edge = null;
    var outside_count: usize = 0;
    var backedge_count: usize = 0;
    for (header.preds.items) |pred| {
        const term = pred.block.last orelse return null;
        const edge = func.edgePtr(term, pred.edge) orelse return null;
        if (edge.block != header) return null;
        if (loops_mod.contains(loop, pred.block.id)) {
            backedge_count += 1;
            backedge = edge;
        } else {
            outside_count += 1;
            outside_edge = edge;
            source = pred.block;
        }
    }
    if (outside_count != 1 or backedge_count != 1) return null;
    const outside = outside_edge orelse return null;
    const source_block = source orelse return null;
    const back = backedge orelse return null;
    if (source_block.id >= blocks_by_id.len) return null;
    if (!dom.dominatesId(source_block.id, header.id)) return null;
    if (outside.args.len != header.params.items.len) return null;
    if (back.args.len != header.params.items.len) return null;

    const header_term = header.last orelse return null;
    if (header_term.op != .brif or header_term.operands.len != 1) return null;
    const header_info = switch (header_term.extra) {
        .brif => |*info| info,
        else => return null,
    };
    const then_in = loops_mod.contains(loop, header_info.then_edge.block.id);
    const else_in = loops_mod.contains(loop, header_info.else_edge.block.id);
    if (then_in == else_in) return null;
    const continuation_edge = if (then_in) &header_info.then_edge else &header_info.else_edge;
    const exit_edge = if (then_in) &header_info.else_edge else &header_info.then_edge;
    if (!loops_mod.contains(loop, continuation_edge.block.id)) return null;
    if (loops_mod.contains(loop, exit_edge.block.id)) return null;
    if (exit_edge.args.len != exit_edge.block.params.items.len) return null;
    for (exit_edge.args) |maybe| {
        if (maybe == null) return null;
    }

    var sites: std.ArrayList(Site) = .empty;
    defer sites.deinit(temp);

    for (loop.blocks) |block_id| {
        const block = blocks_by_id[block_id] orelse continue;
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.isTerminator()) break;
            if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return null;
            if (rejectOp(value.op)) return null;

            if (value.op == .load) {
                if (sites.items.len >= max_memory_sites) return null;
                if (memory_ssa.isVolatile(value)) return null;
                if (!isRegisterType(value.ty)) return null;
                const access = memory_ssa.accessOfLoad(value) orelse return null;
                try sites.append(temp, .{
                    .value = value,
                    .kind = .load,
                    .access = access,
                    .ty = value.ty,
                });
            } else if (value.op == .store) {
                if (sites.items.len >= max_memory_sites) return null;
                if (memory_ssa.isVolatile(value)) return null;
                if (value.operands.len != 2) return null;
                const stored = value.operands[1];
                if (!isRegisterType(stored.ty)) return null;
                const access = memory_ssa.accessOfStore(value) orelse return null;
                try sites.append(temp, .{
                    .value = value,
                    .kind = .store,
                    .access = access,
                    .ty = stored.ty,
                });
            }
        }
    }
    if (sites.items.len < 2) return null;

    for (sites.items) |candidate| {
        if (!candidateEligible(loop, &candidate, source_block, dom)) continue;
        var load_count: usize = 0;
        var store_count: usize = 0;
        var conflict = false;

        for (sites.items) |site| {
            if (sameLocation(candidate, site)) {
                if (!candidate.ty.eql(site.ty)) {
                    conflict = true;
                    break;
                }
                if (site.kind == .load) {
                    load_count += 1;
                } else {
                    store_count += 1;
                }
                continue;
            }
            if (accessesMayOverlap(func.module, candidate.access, site.access)) {
                conflict = true;
                break;
            }
        }
        if (conflict or load_count == 0 or store_count == 0) continue;

        var target_sites: std.ArrayList(Site) = .empty;
        for (sites.items) |site| {
            if (sameLocation(candidate, site)) {
                try target_sites.append(temp, site);
            }
        }
        const owned_sites = try target_sites.toOwnedSlice(temp);
        return .{
            .header = header,
            .source = source_block,
            .outside_edge = outside,
            .exit_edge = exit_edge,
            .root = candidate.access.root_value.?,
            .offset = candidate.access.offset.?,
            .var_ty = candidate.ty,
            .mem = candidate.access.mem,
            .sites = owned_sites,
            .loc = candidate.value.source_loc orelse header_term.source_loc,
        };
    }
    return null;
}

fn isGeneratedMarker(name: []const u8) bool {
    const prefixes = [_][]const u8{
        "__ingot_runtime_unroll",
        "__ingot_loop_vec",
        "__ingot_unswitch",
        "__ingot_check_fast",
        "__ingot_bit_idiom",
        "__ingot_idiom",
        "__ingot_rotate_guard",
    };
    for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return true;
    }
    return false;
}

fn rejectOp(op: ir.Op) bool {
    return switch (op) {
        .call,
        .safepoint_poll,
        .alloca,
        .global_addr,
        .gc_load_ref,
        .gc_store_ref,
        .atomic_load,
        .atomic_store,
        .atomic_rmw,
        .atomic_cmpxchg,
        .fence,
        .asm_,
        .trap,
        .unreachable_,
        .ret,
        .check_bounds,
        .check_null,
        .add_trap_s,
        .add_trap_u,
        .sub_trap_s,
        .sub_trap_u,
        .mul_trap_s,
        .mul_trap_u,
        .udiv,
        .sdiv,
        .urem,
        .srem,
        .fptosi,
        .fptoui,
        => true,
        else => false,
    };
}

fn isRegisterType(ty: *const ir.Type) bool {
    if (ty.isVector()) return !ty.scalable and !(ty.elem.?.isInt() and ty.elem.?.bits == 1);
    return ty.isInt() or ty.isFloat() or ty.isPointer();
}

fn candidateEligible(
    loop: *const Loop,
    candidate: *const Site,
    source: *const Block,
    dom: *const Dominators,
) bool {
    const access = candidate.access;
    if (!isRegisterType(candidate.ty)) return false;
    if (access.mem.volatile_) return false;
    if (access.root_value == null) return false;
    if (access.root.kind == .unknown) return false;
    if (access.offset == null or access.size == null) return false;
    if (access.offset.? < 0) return false;
    if (std.math.cast(i64, access.offset.?) == null) return false;
    if (!memory_ssa.safeAccessBounds(access)) return false;

    const root = access.root_value.?;
    const root_block = root.block orelse return false;
    if (loops_mod.contains(loop, root_block.id)) return false;
    if (!root.ty.isPointer()) return false;
    if (access.root.kind == .global) {
        const global = switch (root.extra) {
            .global => |g| g,
            else => return false,
        };
        if (global.is_const) return false;
    }
    if (root_block.id == source.id) return true;
    return dom.dominatesId(root_block.id, source.id);
}

fn sameLocation(a: Site, b: Site) bool {
    if (a.access.root.kind != b.access.root.kind) return false;
    if (a.access.root.id != b.access.root.id) return false;
    if (a.access.offset == null or b.access.offset == null) return false;
    if (a.access.offset.? != b.access.offset.?) return false;
    if (a.access.size == null or b.access.size == null) return false;
    if (a.access.size.? != b.access.size.?) return false;
    if (a.access.mem.alias_class != b.access.mem.alias_class) return false;
    if (a.access.mem.scope != b.access.mem.scope) return false;
    if (a.access.mem.scope_kind != b.access.mem.scope_kind) return false;
    return true;
}

fn accessesMayOverlap(module: *const ir.Module, a: Access, b: Access) bool {
    if (a.root.kind == b.root.kind and a.root.id == b.root.id) {
        if (a.offset == null or b.offset == null) return true;
        if (a.size == null or b.size == null) return true;
        const a_end = std.math.add(i128, a.offset.?, @as(i128, a.size.?)) catch return true;
        const b_end = std.math.add(i128, b.offset.?, @as(i128, b.size.?)) catch return true;
        return a.offset.? < b_end and b.offset.? < a_end;
    }
    if (a.root.kind != .unknown and b.root.kind != .unknown) return false;
    return memory_ssa.accessMayAlias(module, a, b);
}

fn performVersion(
    temp: std.mem.Allocator,
    func: *Function,
    loop: *const Loop,
    matched: Match,
    dom: *const Dominators,
    blocks_by_id: []?*Block,
) !void {
    const ctx_alloc = func.module.ctx.alloc;
    const void_ty = func.module.ctx.typeVoid() catch return error.OutOfMemory;
    const source_term = matched.source.last orelse return error.InvalidEdge;
    const header = matched.header;
    const loc = matched.loc;

    var pointer = matched.root;
    if (matched.offset != 0) {
        const i64_ty = func.module.ctx.typeInt(64) catch return error.OutOfMemory;
        const offset_bytes = ir.intConstFromI128(ctx_alloc, i64_ty, matched.offset) catch return error.OutOfMemory;
        const offset_value = try func.newValue(.const_int, i64_ty, &.{}, .{}, .{ .int_const = offset_bytes });
        offset_value.source_loc = loc;
        edit.insertBefore(matched.source, source_term, offset_value);

        pointer = try func.newValue(.ptradd, matched.root.ty, &.{ matched.root, offset_value }, .{}, .none);
        pointer.source_loc = loc;
        edit.insertBefore(matched.source, source_term, pointer);
    }

    const seed = try func.newValue(.load, matched.var_ty, &.{pointer}, .{}, .{ .memory = matched.mem });
    seed.source_loc = loc;
    edit.insertBefore(matched.source, source_term, seed);

    const block_slots = func.next_block_id;
    const param_of_block = try temp.alloc(?*Value, block_slots);
    defer temp.free(param_of_block);
    @memset(param_of_block, null);

    const header_param = try header.addParam(matched.var_ty, null);
    header_param.source_loc = loc;
    param_of_block[header.id] = header_param;

    for (loop.blocks) |block_id| {
        if (block_id == header.id or block_id >= block_slots) continue;
        const block = blocks_by_id[block_id] orelse continue;
        if (block.preds.items.len <= 1) continue;
        const param = try block.addParam(matched.var_ty, null);
        param.source_loc = loc;
        param_of_block[block_id] = param;
    }

    if (matched.outside_edge.args.len != header.params.items.len) return error.InvalidEdge;
    matched.outside_edge.args[header_param.param_index] = seed;

    var target_kind = std.AutoHashMap(*Value, SiteKind).init(temp);
    defer target_kind.deinit();
    for (matched.sites) |site| {
        try target_kind.put(site.value, site.kind);
    }

    const end_value = try temp.alloc(?*Value, block_slots);
    defer temp.free(end_value);
    @memset(end_value, null);

    var removed: std.ArrayList(*Value) = .empty;
    defer removed.deinit(temp);

    var uses = ir.UseIndex.init(temp);
    defer uses.deinit();

    for (dom.order) |block_id| {
        if (!loops_mod.contains(loop, block_id)) continue;
        if (block_id >= blocks_by_id.len) return error.InvalidEdge;
        const block = blocks_by_id[block_id] orelse continue;

        var current: *Value = undefined;
        if (block_id == header.id) {
            current = header_param;
        } else if (param_of_block[block_id]) |param| {
            current = param;
        } else {
            if (block.preds.items.len != 1) return error.InvalidEdge;
            const pred = block.preds.items[0].block;
            if (pred.id >= end_value.len) return error.InvalidEdge;
            current = end_value[pred.id] orelse return error.InvalidEdge;
        }

        var cur = block.first;
        while (cur) |value| {
            const next = value.next;
            if (value.isTerminator()) break;
            if (target_kind.get(value)) |kind| {
                switch (kind) {
                    .load => {
                        try uses.replace(func, value, current);
                        try removed.append(temp, value);
                    },
                    .store => {
                        if (value.operands.len != 2) return error.InvalidEdge;
                        current = value.operands[1];
                        try removed.append(temp, value);
                    },
                }
            }
            cur = next;
        }
        end_value[block_id] = current;
    }

    for (loop.blocks) |block_id| {
        if (block_id >= blocks_by_id.len) return error.InvalidEdge;
        const block = blocks_by_id[block_id] orelse continue;
        const final = end_value[block_id] orelse return error.InvalidEdge;
        const term = block.last orelse return error.InvalidEdge;
        if (term.edgeAt(0) == null) return error.InvalidEdge;
        var term_edges = term.edges();
        while (term_edges.next()) |edge| {
            try fillLoopEdge(edge, loop, param_of_block, final);
        }
    }

    const header_final = end_value[header.id] orelse return error.InvalidEdge;
    const exit_edge = matched.exit_edge;
    const exit_target = exit_edge.block;
    if (exit_edge.args.len != exit_target.params.items.len) return error.InvalidEdge;

    const writeback = try func.createBlock(null);
    writeback.name = try std.fmt.allocPrint(ctx_alloc, "{s}_{d}", .{ exit_prefix, writeback.id });
    const final_param = try writeback.addParam(matched.var_ty, null);
    final_param.source_loc = loc;
    for (exit_target.params.items) |target_param| {
        _ = try writeback.addParam(target_param.ty, null);
    }

    const new_args = try ctx_alloc.alloc(?*Value, exit_target.params.items.len + 1);
    new_args[0] = header_final;
    for (exit_edge.args, 0..) |maybe_arg, index| {
        new_args[index + 1] = maybe_arg orelse return error.InvalidEdge;
    }
    exit_edge.block = writeback;
    exit_edge.args = new_args;

    const store = try func.newValue(.store, void_ty, &.{ pointer, final_param }, .{}, .{ .memory = matched.mem });
    store.source_loc = loc;
    try func.appendInst(writeback, store);

    const forward_args = try ctx_alloc.alloc(?*Value, exit_target.params.items.len);
    for (exit_target.params.items, 0..) |_, index| {
        forward_args[index] = writeback.params.items[index + 1];
    }
    try unroll.appendBr(func, writeback, void_ty, .{ .block = exit_target, .args = forward_args }, loc);

    for (removed.items) |value| {
        const block = value.block orelse continue;
        edit.removeInstruction(block, value);
    }
    edit.compactValues(func);
}

fn fillLoopEdge(
    edge: *Edge,
    loop: *const Loop,
    param_of_block: []const ?*Value,
    final: *Value,
) !void {
    if (!loops_mod.contains(loop, edge.block.id)) return;
    if (edge.block.id >= param_of_block.len) return;
    const param = param_of_block[edge.block.id] orelse return;
    if (param.param_index >= edge.args.len) return error.InvalidEdge;
    edge.args[param.param_index] = final;
}
