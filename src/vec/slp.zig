const std = @import("std");
const ir = @import("../ir/ir.zig");
const edit = @import("../opt/edit.zig");
const slp_memory = @import("slp_memory.zig");
const slp_tree = @import("slp_tree.zig");
const vec_unit = @import("vec_unit");
const vec_query = @import("vec_query.zig");

const Value = ir.Value;
const Block = ir.Block;
const Type = ir.Type;
const Function = ir.Function;

const max_lanes = slp_tree.max_lanes;
const PlanNode = slp_tree.PlanNode;
const MatchContext = slp_tree.MatchContext;
const matchNode = slp_tree.matchNode;
const flagsEmpty = slp_memory.flagsEmpty;
const resolvePointer = slp_memory.resolvePointer;
const rootOf = slp_memory.rootOf;
const mayAlias = slp_memory.mayAlias;

const StoreEntry = struct {
    store: *Value,
    base: *Value,
    offset: i128,
};

const Run = struct {
    entries: std.ArrayList(StoreEntry) = .empty,
    ty: *const Type,
    elem_size: u32,
    base: *Value,
};

const max_widths = 16;

pub fn vectorizeSlp(
    temp: std.mem.Allocator,
    func: *Function,
    opt_level: u8,
    unit: ?*const vec_unit.VecUnit,
) std.mem.Allocator.Error!bool {
    if (opt_level < 3) return false;
    const target_unit = unit orelse return false;
    if (func.entry == null) return false;

    const initial_count: usize = @intCast(func.next_value_id);
    if (initial_count == 0) return false;

    const uses = try temp.alloc(u32, initial_count);
    defer temp.free(uses);
    @memset(uses, 0);
    for (func.values.items) |value| {
        countUses(uses, value);
    }

    const marks = try temp.alloc(u8, initial_count);
    defer temp.free(marks);
    @memset(marks, 0);

    var changed = false;
    for (func.blocks.items) |block| {
        var runs: std.ArrayList(Run) = .empty;
        defer {
            for (runs.items) |*run| {
                run.entries.deinit(temp);
            }
            runs.deinit(temp);
        }

        try collectRuns(temp, block, target_unit, &runs);
        for (runs.items) |*run| {
            if (try vectorizeRun(temp, func, block, run, uses, marks, target_unit)) {
                changed = true;
            }
        }
    }

    if (changed) edit.compactValues(func);
    return changed;
}

fn countUses(uses: []u32, value: *const Value) void {
    for (value.operands) |operand| incrementUse(uses, operand);
    for (value.frame_state) |operand| incrementUse(uses, operand);
    switch (value.extra) {
        .br => |edge| countEdgeUses(uses, edge),
        .brif => |info| {
            countEdgeUses(uses, info.then_edge);
            countEdgeUses(uses, info.else_edge);
        },
        else => {},
    }
}

fn countEdgeUses(uses: []u32, edge: ir.Edge) void {
    for (edge.args) |maybe_arg| {
        const arg = maybe_arg orelse continue;
        incrementUse(uses, arg);
    }
}

fn incrementUse(uses: []u32, value: *const Value) void {
    const id: usize = @intCast(value.id);
    if (id >= uses.len) return;
    uses[id] += 1;
}

fn collectRuns(
    temp: std.mem.Allocator,
    block: *Block,
    unit: *const vec_unit.VecUnit,
    runs: *std.ArrayList(Run),
) !void {
    var active: ?usize = null;
    var cur = block.first;
    while (cur) |value| : (cur = value.next) {
        if (isEligibleStore(value, block, unit)) |entry| {
            if (active) |index| {
                const run = &runs.items[index];
                const last = run.entries.items[run.entries.items.len - 1];
                const expected = std.math.add(i128, last.offset, @as(i128, run.elem_size)) catch null;
                const continues = entry.base == run.base and entry.store.operands[1].ty == run.ty and
                    expected != null and entry.offset == expected.?;
                if (continues) {
                    try run.entries.append(temp, entry);
                    continue;
                }
            }

            if (entry.offset == 0) {
                var run = Run{
                    .ty = entry.store.operands[1].ty,
                    .elem_size = entry.store.operands[1].ty.sizeBytes(),
                    .base = entry.base,
                };
                try run.entries.append(temp, entry);
                try runs.append(temp, run);
                active = runs.items.len - 1;
            }
            continue;
        }

        if (value.op.isPure()) continue;
        if (isPlainLoad(value) or isPlainStore(value)) continue;
        active = null;
    }
}

fn isEligibleStore(value: *Value, block: *Block, unit: *const vec_unit.VecUnit) ?StoreEntry {
    if (value.op != .store) return null;
    if (value.block != block) return null;
    if (value.operands.len != 2) return null;
    if (!value.ty.isVoid()) return null;
    if (!flagsEmpty(value)) return null;
    if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return null;

    const memory = switch (value.extra) {
        .memory => |info| info,
        else => return null,
    };
    if (memory.volatile_) return null;

    const stored = value.operands[1];
    const ty = stored.ty;
    if (!isSupportedScalar(ty, unit)) return null;
    const elem_size = ty.sizeBytes();
    if (memory.alignment < elem_size) return null;
    if (!std.math.isPowerOfTwo(memory.alignment)) return null;

    const resolved = resolvePointer(value.operands[0]) orelse return null;
    return .{
        .store = value,
        .base = resolved.base,
        .offset = resolved.offset,
    };
}

fn isSupportedScalar(ty: *const Type, unit: *const vec_unit.VecUnit) bool {
    const lane = vec_query.scalarLane(ty) orelse return false;
    return unit.hasLane(lane.elem_kind, lane.bits);
}

fn laneChoices(unit: *const vec_unit.VecUnit, ty: *const Type, out: *[max_widths]u16) []u16 {
    const lane = vec_query.scalarLane(ty) orelse return out[0..0];
    var count: usize = 0;
    for (unit.total_widths) |width| {
        if (width == 0) continue;
        if (@rem(width, lane.bits) != 0) continue;
        const lane_count = @as(u32, width) / @as(u32, lane.bits);
        if (lane_count < 2 or lane_count > max_lanes) continue;
        const lanes: u16 = @intCast(lane_count);
        var duplicate = false;
        for (out[0..count]) |existing| {
            if (existing == lanes) duplicate = true;
        }
        if (duplicate) continue;
        if (count < out.len) {
            out[count] = lanes;
            count += 1;
        }
    }
    var index: usize = 1;
    while (index < count) : (index += 1) {
        const value = out[index];
        var cursor = index;
        while (cursor > 0 and out[cursor - 1] < value) : (cursor -= 1) {
            out[cursor] = out[cursor - 1];
        }
        out[cursor] = value;
    }
    return out[0..count];
}

fn vectorizeRun(
    temp: std.mem.Allocator,
    func: *Function,
    block: *Block,
    run: *Run,
    uses: []const u32,
    marks: []u8,
    unit: *const vec_unit.VecUnit,
) std.mem.Allocator.Error!bool {
    var choice_buffer: [max_widths]u16 = undefined;
    const choices = laneChoices(unit, run.ty, &choice_buffer);
    var changed = false;
    var pos: usize = 0;
    while (pos < run.entries.items.len) {
        const remaining = run.entries.items.len - pos;
        var picked: usize = 0;
        for (choices) |candidate| {
            const lanes: usize = candidate;
            if (lanes > remaining) continue;
            if (try vectorizeGroup(temp, func, block, run, pos, lanes, uses, marks, unit)) {
                picked = lanes;
                break;
            }
        }
        if (picked == 0) break;
        changed = true;
        pos += picked;
    }
    return changed;
}

fn vectorizeGroup(
    temp: std.mem.Allocator,
    func: *Function,
    block: *Block,
    run: *Run,
    pos: usize,
    lanes: usize,
    uses: []const u32,
    marks: []u8,
    unit: *const vec_unit.VecUnit,
) std.mem.Allocator.Error!bool {
    if (lanes < 2 or lanes > max_lanes) return false;
    const stores = run.entries.items[pos .. pos + lanes];
    const start_offset = stores[0].offset;
    if (start_offset < 0) return false;
    if (std.math.cast(i64, start_offset) == null) return false;

    const scalar_ty = run.ty;
    const elem_size = run.elem_size;
    for (stores, 0..) |entry, lane| {
        const expected = std.math.add(i128, start_offset, @as(i128, lane) * @as(i128, elem_size)) catch return false;
        if (entry.offset != expected) return false;
        if (entry.store.operands[1].ty != scalar_ty) return false;
    }

    const vec_ty = func.module.ctx.typeVector(@intCast(lanes), scalar_ty, false) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    if (!vec_query.typeSupported(unit, vec_ty)) return false;
    const elem_lane = vec_query.vectorLane(vec_ty) orelse return false;
    if (!unit.supports("store", elem_lane.elem_kind, elem_lane.bits)) return false;

    const first_memory = storeMemory(stores[0].store) orelse return false;
    var store_alignment = first_memory.alignment;
    for (stores[1..]) |entry| {
        const memory = storeMemory(entry.store) orelse return false;
        if (memory.alias_class != first_memory.alias_class) return false;
        if (memory.scope != first_memory.scope) return false;
        store_alignment = @min(store_alignment, memory.alignment);
    }

    var roots: [max_lanes]*Value = undefined;
    for (stores, 0..) |entry, lane| {
        roots[lane] = entry.store.operands[1];
    }

    var ctx = MatchContext{
        .temp = temp,
        .block = block,
        .scalar_ty = scalar_ty,
        .elem_size = elem_size,
        .lanes = lanes,
        .uses = uses,
        .unit = unit,
        .lane = elem_lane,
    };
    defer ctx.plan.deinit(temp);
    defer ctx.remove_values.deinit(temp);

    const root_index = (try matchNode(&ctx, roots[0..lanes], 0, stores[0].store.source_loc)) orelse return false;
    if (ctx.plan.items.len == 0) return false;

    var marked = false;
    defer if (marked) clearMarks(marks, &ctx.plan, &ctx.remove_values, stores);

    for (ctx.remove_values.items) |value| {
        markValue(marks, value, 1);
        if (value.op == .load) markValue(marks, value, 2);
    }
    for (stores) |entry| {
        markValue(marks, entry.store, 1);
    }
    for (ctx.plan.items) |node| {
        switch (node.kind) {
            .splat => markDependency(marks, block, node.scalar_operand.?),
            .load => markDependency(marks, block, node.base.?),
            .op => {},
        }
    }
    marked = true;

    const anchor_info = findAnchor(block, marks, stores[0].store, stores[lanes - 1].store) orelse return false;
    const group_memory = GroupMemory{
        .plan = &ctx.plan,
        .lanes = lanes,
        .elem_size = elem_size,
        .store_base = stores[0].base,
        .store_offset = start_offset,
    };
    if (!regionIsSafe(
        marks,
        anchor_info.earliest_group,
        anchor_info.compute_anchor,
        anchor_info.store_anchor,
        stores[lanes - 1].store,
        group_memory,
    )) {
        return false;
    }

    const results = try temp.alloc(*Value, ctx.plan.items.len);
    defer temp.free(results);

    for (ctx.plan.items, 0..) |node, index| {
        switch (node.kind) {
            .load => {
                const base = node.base.?;
                const pointer = try pointerWithOffset(
                    func,
                    block,
                    anchor_info.compute_anchor,
                    base,
                    node.start_offset,
                    node.source_loc,
                );
                const memory = ir.MemoryInfo{
                    .alignment = node.alignment,
                    .volatile_ = false,
                    .alias_class = node.alias_class,
                    .scope = node.scope,
                };
                const value = try func.newValue(.load, vec_ty, &.{pointer}, .{}, .{ .memory = memory });
                value.source_loc = node.source_loc;
                edit.insertBefore(block, anchor_info.compute_anchor, value);
                results[index] = value;
            },
            .splat => {
                const operand = node.scalar_operand.?;
                const value = try func.newValue(.splat, vec_ty, &.{operand}, .{}, .none);
                value.source_loc = node.source_loc;
                edit.insertBefore(block, anchor_info.compute_anchor, value);
                results[index] = value;
            },
            .op => {
                var operands: [2]*Value = undefined;
                const count: usize = node.operand_count;
                for (0..count) |operand_index| {
                    operands[operand_index] = results[node.operand_indices[operand_index]];
                }
                const value = try func.newValue(node.op, vec_ty, operands[0..count], .{}, .none);
                value.source_loc = node.source_loc;
                edit.insertBefore(block, anchor_info.compute_anchor, value);
                results[index] = value;
            },
        }
    }

    const store_loc = stores[0].store.source_loc;
    const store_pointer = try pointerWithOffset(
        func,
        block,
        anchor_info.store_anchor,
        stores[0].base,
        start_offset,
        store_loc,
    );
    const void_ty = func.module.ctx.typeVoid() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable,
    };
    const store_memory = ir.MemoryInfo{
        .alignment = store_alignment,
        .volatile_ = false,
        .alias_class = first_memory.alias_class,
        .scope = first_memory.scope,
    };
    const vector_store = try func.newValue(
        .store,
        void_ty,
        &.{ store_pointer, results[root_index] },
        .{},
        .{ .memory = store_memory },
    );
    vector_store.source_loc = store_loc;
    edit.insertBefore(block, anchor_info.store_anchor, vector_store);

    for (ctx.remove_values.items) |value| {
        if (value.block) |value_block| {
            edit.removeInstruction(value_block, value);
        }
    }
    for (stores) |entry| {
        if (entry.store.block) |store_block| {
            edit.removeInstruction(store_block, entry.store);
        }
    }

    return true;
}

fn storeMemory(store: *Value) ?ir.MemoryInfo {
    return switch (store.extra) {
        .memory => |info| info,
        else => null,
    };
}

fn markValue(marks: []u8, value: *const Value, bit: u8) void {
    const id: usize = @intCast(value.id);
    if (id >= marks.len) return;
    marks[id] |= bit;
}

fn markDependency(marks: []u8, block: *Block, value: *const Value) void {
    if (value.block != block) return;
    if (value.op == .param) return;
    markValue(marks, value, 4);
}

fn clearMarks(
    marks: []u8,
    plan: *const std.ArrayList(PlanNode),
    remove_values: *const std.ArrayList(*Value),
    stores: []const StoreEntry,
) void {
    for (remove_values.items) |value| clearValueMark(marks, value);
    for (stores) |entry| clearValueMark(marks, entry.store);
    for (plan.items) |node| {
        switch (node.kind) {
            .splat => clearValueMark(marks, node.scalar_operand.?),
            .load => clearValueMark(marks, node.base.?),
            .op => {},
        }
    }
}

fn clearValueMark(marks: []u8, value: *const Value) void {
    const id: usize = @intCast(value.id);
    if (id >= marks.len) return;
    marks[id] = 0;
}

const AnchorInfo = struct {
    earliest_group: *Value,
    compute_anchor: *Value,
    store_anchor: *Value,
};

fn findAnchor(
    block: *Block,
    marks: []const u8,
    first_store: *Value,
    last_store: *Value,
) ?AnchorInfo {
    var earliest_group: ?*Value = null;
    var earliest_index: usize = std.math.maxInt(usize);
    var latest_dep_index: ?usize = null;
    var after_dep: ?*Value = null;
    var first_store_index: ?usize = null;
    var last_store_index: ?usize = null;

    var cur = block.first;
    var index: usize = 0;
    while (cur) |value| {
        const id: usize = @intCast(value.id);
        const bits: u8 = if (id < marks.len) marks[id] else 0;

        if ((bits & 1) != 0 and earliest_group == null) {
            earliest_group = value;
            earliest_index = index;
        }
        if ((bits & 4) != 0) {
            latest_dep_index = index;
            after_dep = value.next;
        }
        if (value == first_store) first_store_index = index;
        if (value == last_store) last_store_index = index;

        cur = value.next;
        index += 1;
    }

    const first = earliest_group orelse return null;
    const first_store_at = first_store_index orelse return null;
    const last_store_at = last_store_index orelse return null;

    var compute_anchor = first;
    var compute_index = earliest_index;
    if (latest_dep_index) |dep_index| {
        if (dep_index >= earliest_index) {
            const anchor = after_dep orelse return null;
            compute_anchor = anchor;
            compute_index = dep_index + 1;
        }
    }
    if (compute_index > last_store_at) return null;

    const store_anchor = if (compute_index >= first_store_at) compute_anchor else first_store;
    return .{
        .earliest_group = first,
        .compute_anchor = compute_anchor,
        .store_anchor = store_anchor,
    };
}

const GroupMemory = struct {
    plan: *const std.ArrayList(PlanNode),
    lanes: usize,
    elem_size: u32,
    store_base: *Value,
    store_offset: i128,
};

fn regionIsSafe(
    marks: []const u8,
    earliest: *Value,
    compute_anchor: *Value,
    store_anchor: *Value,
    last_store: *Value,
    group_memory: GroupMemory,
) bool {
    var cur: ?*Value = earliest;
    var seen_store = false;
    var reached_last = false;
    var saw_compute_anchor = false;
    var saw_store_anchor = false;

    while (cur) |value| {
        const id: usize = @intCast(value.id);
        const bits: u8 = if (id < marks.len) marks[id] else 0;
        const is_group = (bits & 1) != 0;
        const is_group_load = (bits & 2) != 0;

        if (value == compute_anchor) saw_compute_anchor = true;
        if (value == store_anchor) saw_store_anchor = true;

        if (!value.op.isPure() and !is_group) {
            const reordered_load = unmarkedLoadSafe(value, group_memory);
            const safe_store = value.op == .store and unmarkedStoreSafe(value, group_memory);
            if (!reordered_load and !safe_store) return false;
        }
        if (is_group_load and seen_store) return false;
        if (value.op == .store and is_group) seen_store = true;
        if (value == last_store) {
            reached_last = true;
            break;
        }
        cur = value.next;
    }

    return reached_last and saw_compute_anchor and saw_store_anchor;
}

fn unmarkedLoadSafe(value: *const Value, group_memory: GroupMemory) bool {
    if (!isPlainLoad(value)) return false;
    if (value.operands.len != 1) return false;
    const resolved = resolvePointer(value.operands[0]) orelse return false;
    const load_size = value.ty.sizeBytes();
    if (load_size == 0) return false;
    const load_root = rootOf(resolved.base);
    const group_store_root = rootOf(group_memory.store_base);
    const group_store_size: u32 = @intCast(group_memory.lanes * group_memory.elem_size);
    if (mayAlias(
        load_root,
        resolved.offset,
        load_size,
        group_store_root,
        group_memory.store_offset,
        group_store_size,
    )) return false;
    return true;
}

fn unmarkedStoreSafe(value: *const Value, group_memory: GroupMemory) bool {
    if (!isPlainStore(value)) return false;
    const resolved = resolvePointer(value.operands[0]) orelse return false;
    const store_size = value.operands[1].ty.sizeBytes();
    if (store_size == 0) return false;
    const store_root = rootOf(resolved.base);
    const group_load_size: u32 = @intCast(group_memory.lanes * group_memory.elem_size);
    const group_store_size = group_load_size;

    for (group_memory.plan.items) |node| {
        if (node.kind != .load) continue;
        const load_root = rootOf(node.base.?);
        if (mayAlias(
            store_root,
            resolved.offset,
            store_size,
            load_root,
            node.start_offset,
            group_load_size,
        )) return false;
    }

    const group_store_root = rootOf(group_memory.store_base);
    if (mayAlias(
        store_root,
        resolved.offset,
        store_size,
        group_store_root,
        group_memory.store_offset,
        group_store_size,
    )) return false;
    return true;
}

fn isPlainStore(value: *const Value) bool {
    if (value.op != .store) return false;
    if (value.operands.len != 2) return false;
    if (!flagsEmpty(value)) return false;
    if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return false;
    const memory = switch (value.extra) {
        .memory => |info| info,
        else => return false,
    };
    if (memory.volatile_) return false;
    const ty = value.operands[1].ty;
    if (ty.isVoid() or ty.isTuple()) return false;
    if (ty.isVector() and ty.scalable) return false;
    return ty.sizeBytes() != 0;
}

fn isPlainLoad(value: *const Value) bool {
    if (value.op != .load) return false;
    if (!flagsEmpty(value)) return false;
    if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return false;
    const memory = switch (value.extra) {
        .memory => |info| info,
        else => return false,
    };
    if (memory.volatile_) return false;
    if (value.ty.isVoid() or value.ty.isTuple()) return false;
    if (value.ty.isVector() and value.ty.scalable) return false;
    return value.ty.sizeBytes() != 0;
}

fn pointerWithOffset(
    func: *Function,
    block: *Block,
    anchor: *Value,
    base: *Value,
    offset: i128,
    loc: ?ir.SourceLoc,
) std.mem.Allocator.Error!*Value {
    if (offset == 0) return base;

    const offset_value = std.math.cast(i64, offset) orelse unreachable;
    const i64_ty = func.module.ctx.typeInt(64) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable,
    };
    const bytes = try func.module.ctx.alloc.alloc(u8, 8);
    const raw: u64 = @bitCast(offset_value);
    for (bytes, 0..) |*byte, index| {
        const shift: u6 = @intCast(index * 8);
        byte.* = @truncate(raw >> shift);
    }
    const constant = try func.newValue(.const_int, i64_ty, &.{}, .{}, .{ .int_const = bytes });
    constant.source_loc = loc;
    edit.insertBefore(block, anchor, constant);

    const pointer = try func.newValue(.ptradd, base.ty, &.{ base, constant }, .{}, .none);
    pointer.source_loc = loc;
    edit.insertBefore(block, anchor, pointer);
    return pointer;
}
