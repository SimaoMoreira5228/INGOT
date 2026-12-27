const std = @import("std");
const ir = @import("../../ir/mod.zig");

const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;

pub const Use = struct {
    user: *Value,
    block: *Block,
};

pub const ScheduleOutcome = struct {
    ok: bool,
    changed: bool = false,
    offending_id: u32 = std.math.maxInt(u32),
};

const OrderKey = struct {
    gap: u32,
    original: u32,
    topo: u32,
    id: u32,

    fn order(_: void, self: OrderKey, other: OrderKey) std.math.Order {
        if (self.gap != other.gap) return std.math.order(self.gap, other.gap);
        if (self.original != other.original) return std.math.order(self.original, other.original);
        if (self.topo != other.topo) return std.math.order(self.topo, other.topo);
        return std.math.order(self.id, other.id);
    }
};

const ReadyQueue = std.PriorityQueue(OrderKey, void, OrderKey.order);

pub const Input = struct {
    func: *Function,
    blocks_by_id: []const ?*Block,
    values_by_id: []const ?*Value,
    movable: []const bool,
    uses: []const Use,
    use_start: []const u32,
    use_end: []const u32,
    place: []const ?*Block,
    topo: []const u32,
    topo_rank: []const u32,
    value_count: usize,

    fn isMovable(self: *const Input, id: u32) bool {
        return id < self.value_count and self.movable[id];
    }

    fn orderKey(
        self: *const Input,
        id: u32,
        block_id: u32,
        gap: []const u32,
        original_pos: []const u32,
    ) OrderKey {
        const value = self.values_by_id[id];
        const in_block = value != null and value.?.block != null and value.?.block.?.id == block_id;
        return .{
            .gap = gap[id],
            .original = if (in_block) original_pos[id] else std.math.maxInt(u32),
            .topo = self.topo_rank[id],
            .id = id,
        };
    }
};

pub fn scheduleBlocks(temp: std.mem.Allocator, state: *const Input) !ScheduleOutcome {
    const block_count: usize = @intCast(state.func.next_block_id);
    const value_count = state.value_count;
    const sentinel = std.math.maxInt(u32);

    const skel_index = try temp.alloc(u32, value_count);
    defer temp.free(skel_index);
    @memset(skel_index, sentinel);

    const original_pos = try temp.alloc(u32, value_count);
    defer temp.free(original_pos);
    @memset(original_pos, sentinel);

    const skel_counts = try temp.alloc(u32, block_count);
    defer temp.free(skel_counts);
    @memset(skel_counts, 0);

    for (state.func.blocks.items) |block| {
        if (block.id >= block_count) continue;
        var index: u32 = 0;
        var original_index: u32 = 0;
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.id < value_count) original_pos[value.id] = original_index;
            original_index += 1;
            if (state.isMovable(value.id)) continue;
            if (value.id < value_count) skel_index[value.id] = index;
            index += 1;
        }
        skel_counts[block.id] = index;
    }

    const assigned_counts = try temp.alloc(u32, block_count);
    defer temp.free(assigned_counts);
    @memset(assigned_counts, 0);

    var total_assigned: usize = 0;
    for (state.topo) |id| {
        if (!state.isMovable(id)) continue;
        const target = state.place[id] orelse return .{ .ok = false, .offending_id = id };
        if (target.id >= block_count) return .{ .ok = false, .offending_id = id };
        if (state.blocks_by_id[target.id] == null) return .{ .ok = false, .offending_id = id };
        assigned_counts[target.id] += 1;
        total_assigned += 1;
    }
    if (total_assigned == 0) return .{ .ok = true, .changed = false };

    const assigned_start = try temp.alloc(u32, block_count);
    defer temp.free(assigned_start);
    const assigned_end = try temp.alloc(u32, block_count);
    defer temp.free(assigned_end);
    const fill_cursor = try temp.alloc(u32, block_count);
    defer temp.free(fill_cursor);

    var offset: usize = 0;
    for (0..block_count) |bid| {
        assigned_start[bid] = @intCast(offset);
        offset += assigned_counts[bid];
        assigned_end[bid] = @intCast(offset);
        fill_cursor[bid] = assigned_start[bid];
    }

    const assigned_ids = try temp.alloc(u32, total_assigned);
    defer temp.free(assigned_ids);
    for (state.topo) |id| {
        if (!state.isMovable(id)) continue;
        const target = state.place[id].?;
        const cursor = fill_cursor[target.id];
        assigned_ids[cursor] = id;
        fill_cursor[target.id] = cursor + 1;
    }

    const lower = try temp.alloc(u32, value_count);
    defer temp.free(lower);
    const upper = try temp.alloc(u32, value_count);
    defer temp.free(upper);
    const gap = try temp.alloc(u32, value_count);
    defer temp.free(gap);
    const indeg = try temp.alloc(u32, value_count);
    defer temp.free(indeg);
    const ordered_ids = try temp.alloc(u32, total_assigned);
    defer temp.free(ordered_ids);
    var ready: ReadyQueue = .empty;
    defer ready.deinit(temp);

    for (0..block_count) |bid| {
        const start = assigned_start[bid];
        const end = assigned_end[bid];
        if (start == end) continue;
        const skel_len = skel_counts[bid];
        if (skel_len == 0) return .{ .ok = false, .offending_id = assigned_ids[start] };
        const upper_base = skel_len - 1;

        for (assigned_ids[start..end]) |id| {
            const value = state.values_by_id[id] orelse return .{ .ok = false, .offending_id = id };
            var lo: u32 = 0;
            var hi: u32 = upper_base;

            for (value.operands) |operand| {
                if (state.isMovable(operand.id)) continue;
                if (operand.op == .param) continue;
                const operand_block = operand.block orelse continue;
                if (operand_block.id != bid) continue;
                if (operand.id >= value_count) continue;
                const index = skel_index[operand.id];
                if (index == sentinel) continue;
                if (index + 1 > lo) lo = index + 1;
            }

            const use_begin = state.use_start[id];
            const use_finish = state.use_end[id];
            for (state.uses[use_begin..use_finish]) |use| {
                if (state.isMovable(use.user.id)) continue;
                const user_block = use.user.block orelse continue;
                if (user_block.id != bid) continue;
                if (use.user.id >= value_count) continue;
                const index = skel_index[use.user.id];
                if (index == sentinel) continue;
                if (index < hi) hi = index;
            }

            lower[id] = lo;
            upper[id] = hi;
            gap[id] = hi;
            if (lo > hi) return .{ .ok = false, .offending_id = id };
        }

        var reverse_index = end;
        while (reverse_index > start) {
            reverse_index -= 1;
            const id = assigned_ids[reverse_index];
            const value = state.values_by_id[id] orelse return .{ .ok = false, .offending_id = id };
            const user_gap = gap[id];
            for (value.operands) |operand| {
                if (!state.isMovable(operand.id)) continue;
                const operand_target = state.place[operand.id] orelse continue;
                if (operand_target.id != bid) continue;
                if (gap[operand.id] > user_gap) gap[operand.id] = user_gap;
            }
        }

        for (assigned_ids[start..end]) |id| {
            if (gap[id] < lower[id]) return .{ .ok = false, .offending_id = id };
            indeg[id] = 0;
        }

        for (assigned_ids[start..end]) |id| {
            const value = state.values_by_id[id] orelse return .{ .ok = false, .offending_id = id };
            for (value.operands) |operand| {
                if (!state.isMovable(operand.id)) continue;
                const operand_target = state.place[operand.id] orelse continue;
                if (operand_target.id != bid) continue;
                indeg[id] += 1;
            }
            if (indeg[id] == 0) try ready.push(temp, state.orderKey(id, @intCast(bid), gap, original_pos));
        }

        var out_index: usize = start;
        while (out_index < end) : (out_index += 1) {
            const next = ready.pop() orelse return .{ .ok = false, .offending_id = assigned_ids[start] };
            const chosen = next.id;
            ordered_ids[out_index] = chosen;
            indeg[chosen] = sentinel;

            const use_begin = state.use_start[chosen];
            const use_finish = state.use_end[chosen];
            for (state.uses[use_begin..use_finish]) |use| {
                const user_id = use.user.id;
                if (user_id >= value_count) continue;
                if (!state.isMovable(user_id)) continue;
                const target = state.place[user_id] orelse continue;
                if (target.id != bid) continue;
                if (indeg[user_id] == sentinel or indeg[user_id] == 0) continue;
                indeg[user_id] -= 1;
                if (indeg[user_id] == 0) try ready.push(temp, state.orderKey(user_id, @intCast(bid), gap, original_pos));
            }
        }
    }

    var total_instructions: usize = total_assigned;
    for (0..block_count) |bid| {
        total_instructions += skel_counts[bid];
    }

    const final_order = try temp.alloc(*Value, total_instructions);
    defer temp.free(final_order);
    const block_start = try temp.alloc(u32, block_count);
    defer temp.free(block_start);
    const block_len = try temp.alloc(u32, block_count);
    defer temp.free(block_len);
    @memset(block_start, 0);
    @memset(block_len, 0);

    var out_pos: usize = 0;
    for (state.func.blocks.items) |block| {
        if (block.id >= block_count) continue;
        const bid = block.id;
        const start = assigned_start[bid];
        const end = assigned_end[bid];
        var assigned_index: usize = start;
        block_start[bid] = @intCast(out_pos);
        var skel_pos: u32 = 0;
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (state.isMovable(value.id)) continue;
            while (assigned_index < end and gap[ordered_ids[assigned_index]] == skel_pos) {
                const aid = ordered_ids[assigned_index];
                const assigned_value = state.values_by_id[aid] orelse return .{ .ok = false, .offending_id = aid };
                final_order[out_pos] = assigned_value;
                out_pos += 1;
                assigned_index += 1;
            }
            final_order[out_pos] = value;
            out_pos += 1;
            skel_pos += 1;
        }
        if (assigned_index != end) {
            return .{ .ok = false, .offending_id = ordered_ids[assigned_index] };
        }
        block_len[bid] = @intCast(out_pos - block_start[bid]);
    }

    var changed = false;
    for (state.func.blocks.items) |block| {
        if (block.id >= block_count) continue;
        const bid = block.id;
        const start: usize = block_start[bid];
        const len: usize = block_len[bid];
        var index: usize = 0;
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (index >= len or final_order[start + index] != value) {
                changed = true;
                break;
            }
            index += 1;
        }
        if (index != len) changed = true;
    }
    if (!changed) return .{ .ok = true, .changed = false };

    for (state.func.blocks.items) |block| {
        if (block.id >= block_count) continue;
        const bid = block.id;
        const start: usize = block_start[bid];
        const len: usize = block_len[bid];
        block.first = if (len > 0) final_order[start] else null;
        block.last = if (len > 0) final_order[start + len - 1] else null;
        var index: usize = 0;
        while (index < len) : (index += 1) {
            const value = final_order[start + index];
            value.block = block;
            value.prev = if (index > 0) final_order[start + index - 1] else null;
            value.next = if (index + 1 < len) final_order[start + index + 1] else null;
        }
    }
    return .{ .ok = true, .changed = true };
}
