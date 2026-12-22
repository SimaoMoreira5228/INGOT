const std = @import("std");
const ir = @import("../ir/ir.zig");
const dominators = @import("../analysis/dominators.zig");
const loops_mod = @import("../analysis/loops.zig");
const gcm_schedule = @import("gcm_schedule.zig");

const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;
const Dominators = dominators.Dominators;
const Loops = loops_mod.Loops;
const Use = gcm_schedule.Use;

const Gcm = struct {
    func: *Function,
    dom: *const Dominators,
    loops: *const Loops,
    blocks_by_id: []const ?*Block,
    values_by_id: []const ?*Value,
    movable: []bool,
    uses: []const Use,
    use_start: []const u32,
    use_end: []const u32,
    place: []?*Block,
    depth: []const u32,
    topo: []const u32,
    topo_rank: []const u32,
    value_count: usize,

    fn isMovable(self: *const Gcm, id: u32) bool {
        return id < self.value_count and self.movable[id];
    }

    fn useBlock(self: *const Gcm, use: Use) ?*Block {
        if (self.isMovable(use.user.id)) {
            return self.place[use.user.id] orelse use.block;
        }
        return use.block;
    }

    fn operandBlock(self: *const Gcm, operand: *Value) ?*Block {
        if (operand.block == null) return null;
        if (self.isMovable(operand.id)) {
            return self.place[operand.id] orelse operand.block;
        }
        return operand.block;
    }

    fn operandsAvailableAt(self: *const Gcm, value: *const Value, target_id: u32) bool {
        for (value.operands) |operand| {
            const def_block = self.operandBlock(operand) orelse continue;
            if (!self.dom.dominatesId(def_block.id, target_id)) return false;
        }
        return true;
    }

    fn hoistOperandsAvailable(self: *const Gcm, value: *const Value, target_id: u32) bool {
        for (value.operands) |operand| {
            const def_block = self.operandBlock(operand) orelse continue;
            if (self.dom.dominatesId(def_block.id, target_id)) continue;
            if (!self.isMovable(operand.id)) return false;
            if (!isConstOp(operand.op)) return false;
            if (!self.usesDominatedBy(operand.id, target_id)) return false;
            if (!self.operandsAvailableAt(operand, target_id)) return false;
        }
        return true;
    }

    fn usesDominatedBy(self: *const Gcm, id: u32, target_id: u32) bool {
        const start = self.use_start[id];
        const end = self.use_end[id];
        for (self.uses[start..end]) |use| {
            const block = self.useBlock(use) orelse return false;
            if (!self.dom.dominatesId(target_id, block.id)) return false;
        }
        return true;
    }

    fn resetPlacements(self: *Gcm) void {
        for (self.topo) |id| {
            if (!self.isMovable(id)) continue;
            const value = self.values_by_id[id] orelse continue;
            self.place[id] = value.block;
        }
    }

    fn computeLate(self: *Gcm) void {
        var index = self.topo.len;
        while (index > 0) {
            index -= 1;
            const id = self.topo[index];
            if (!self.isMovable(id)) continue;
            const value = self.values_by_id[id] orelse continue;
            const original = value.block orelse continue;
            const start = self.use_start[id];
            const end = self.use_end[id];
            if (start == end) continue;

            var target_id: u32 = Dominators.none;
            var valid = true;
            for (self.uses[start..end]) |use| {
                const block = self.useBlock(use) orelse {
                    valid = false;
                    break;
                };
                if (block.id >= self.depth.len or self.dom.idom[block.id] == Dominators.none) {
                    valid = false;
                    break;
                }
                if (target_id == Dominators.none) {
                    target_id = block.id;
                } else {
                    target_id = lcaBlockId(target_id, block.id, self.dom.idom, self.depth);
                }
            }
            if (!valid or target_id == Dominators.none) {
                self.place[id] = original;
                continue;
            }
            if (target_id >= self.blocks_by_id.len) {
                self.place[id] = original;
                continue;
            }
            const target = self.blocks_by_id[target_id] orelse {
                self.place[id] = original;
                continue;
            };
            if (!self.operandsAvailableAt(value, target_id)) {
                self.place[id] = original;
                continue;
            }
            self.place[id] = target;
        }
    }

    fn hoistLoops(self: *Gcm) void {
        if (self.loops.loops.len == 0 or self.topo.len == 0) return;

        var changed = true;
        var rounds: usize = 0;
        while (changed and rounds <= self.topo.len) : (rounds += 1) {
            changed = false;
            for (self.topo) |id| {
                if (!self.isMovable(id)) continue;
                const value = self.values_by_id[id] orelse continue;
                if (isConstOp(value.op)) continue;
                var moved = true;
                var hops: usize = 0;
                while (moved and hops <= self.loops.loops.len) : (hops += 1) {
                    moved = false;
                    const current = self.place[id] orelse break;
                    const loop_slot = self.loops.blockLoop(current.id) orelse break;
                    const loop_index: usize = @intCast(loop_slot);
                    if (loop_index >= self.loops.loops.len) break;
                    const loop = &self.loops.loops[loop_index];
                    const header_id = loop.header_id;
                    if (header_id >= self.dom.idom.len) break;
                    const destination_id = self.dom.idom[header_id];
                    if (destination_id == Dominators.none or destination_id == header_id) break;
                    if (destination_id >= self.blocks_by_id.len) break;
                    if (self.loops.contains(loop_index, destination_id)) break;
                    if (!self.dom.dominatesId(destination_id, current.id)) break;
                    const destination = self.blocks_by_id[destination_id] orelse break;
                    if (!self.usesDominatedBy(id, destination_id)) break;
                    if (!self.hoistOperandsAvailable(value, destination_id)) break;
                    for (value.operands) |operand| {
                        if (!self.isMovable(operand.id)) continue;
                        if (!isConstOp(operand.op)) continue;
                        const def_block = self.operandBlock(operand) orelse continue;
                        if (self.dom.dominatesId(def_block.id, destination_id)) continue;
                        self.place[operand.id] = destination;
                    }
                    self.place[id] = destination;
                    changed = true;
                    moved = true;
                }
            }
        }
    }

    fn loopDepthOf(self: *const Gcm, block_id: u32) u32 {
        const slot = self.loops.blockLoop(block_id) orelse return 0;
        const index: usize = @intCast(slot);
        if (index >= self.loops.loops.len) return 0;
        return self.loops.loops[index].depth + 1;
    }

    fn isPreserveCandidate(self: *const Gcm, block: *Block, value: *Value) bool {
        if (value.isTerminator() or !self.isMovable(value.id)) return false;
        const target = self.place[value.id] orelse return false;
        if (target == block) return false;
        return self.loopDepthOf(target.id) >= self.loopDepthOf(block.id);
    }

    fn preserveUnconditionalBlocks(self: *Gcm) void {
        for (self.func.blocks.items) |block| {
            if (block == self.func.entry) continue;
            if (block.id >= self.dom.idom.len) continue;
            if (self.dom.idom[block.id] == Dominators.none) continue;
            if (block.preds.items.len != 1) continue;
            const terminator = block.last orelse continue;
            if (terminator.op != .br) continue;

            var total: usize = 0;
            var remaining: usize = 0;
            var candidates: usize = 0;
            var cur = block.first;
            while (cur) |value| : (cur = value.next) {
                if (value.isTerminator()) continue;
                total += 1;
                if (!self.isMovable(value.id) or self.place[value.id] == block) {
                    remaining += 1;
                    continue;
                }
                if (self.isPreserveCandidate(block, value)) candidates += 1;
            }
            if (total == 0 or remaining != 0 or candidates == 0) continue;

            var legal = true;
            cur = block.first;
            while (cur) |value| : (cur = value.next) {
                if (!self.isPreserveCandidate(block, value)) continue;
                for (value.operands) |operand| {
                    if (self.isMovable(operand.id) and operand.block == block and
                        self.isPreserveCandidate(block, operand))
                    {
                        continue;
                    }
                    const def_block = self.operandBlock(operand) orelse continue;
                    if (!self.dom.dominatesId(def_block.id, block.id)) {
                        legal = false;
                        break;
                    }
                }
                if (!legal) break;
                const start = self.use_start[value.id];
                const end = self.use_end[value.id];
                for (self.uses[start..end]) |use| {
                    if (self.isMovable(use.user.id) and use.user.block == block and
                        self.isPreserveCandidate(block, use.user))
                    {
                        continue;
                    }
                    const use_block = self.useBlock(use) orelse {
                        legal = false;
                        break;
                    };
                    if (!self.dom.dominatesId(block.id, use_block.id)) {
                        legal = false;
                        break;
                    }
                }
                if (!legal) break;
            }
            if (!legal) continue;

            cur = block.first;
            while (cur) |value| : (cur = value.next) {
                if (!self.isPreserveCandidate(block, value)) continue;
                self.place[value.id] = block;
            }
        }
    }

    fn validatePlacements(self: *const Gcm) bool {
        for (self.topo) |id| {
            if (!self.isMovable(id)) continue;
            const value = self.values_by_id[id] orelse return false;
            const target = self.place[id] orelse return false;
            if (target.id >= self.dom.idom.len or self.dom.idom[target.id] == Dominators.none) return false;
            if (!self.usesDominatedBy(id, target.id)) return false;
            if (!self.operandsAvailableAt(value, target.id)) return false;
        }
        return true;
    }
};

pub fn isFloatingCandidate(value: *const Value) bool {
    if (value.block == null) return false;
    if (value.op == .param or value.op == .freeze) return false;
    if (!value.op.isPure()) return false;
    if (value.secret or value.frame_state.len != 0) return false;
    if (value.flags.volatile_) return false;
    if (value.flags.nsw or value.flags.nuw or value.flags.exact or value.flags.inbounds) return false;

    return switch (value.op) {
        .udiv, .sdiv, .urem, .srem, .fptosi, .fptoui => false,
        else => true,
    };
}

fn isConstOp(op: ir.Op) bool {
    return switch (op) {
        .const_int, .const_float, .const_null => true,
        else => false,
    };
}

pub fn placeFloatingValues(temp: std.mem.Allocator, func: *ir.Function) !bool {
    if (func.entry == null) return false;
    const block_count: usize = @intCast(func.next_block_id);
    const value_count: usize = @intCast(func.next_value_id);
    if (block_count == 0 or value_count == 0) return false;

    var dom = Dominators.compute(temp, func) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingEntry => return false,
    };
    defer dom.deinit();

    var loops = Loops.compute(temp, func) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingEntry => return false,
    };
    defer loops.deinit();

    const blocks_by_id = try temp.alloc(?*Block, block_count);
    defer temp.free(blocks_by_id);
    @memset(blocks_by_id, null);
    for (func.blocks.items) |block| {
        if (block.id < block_count) blocks_by_id[block.id] = block;
    }

    const values_by_id = try temp.alloc(?*Value, value_count);
    defer temp.free(values_by_id);
    @memset(values_by_id, null);
    for (func.values.items) |value| {
        if (value.id < value_count) values_by_id[value.id] = value;
    }

    const reachable = try temp.alloc(bool, block_count);
    defer temp.free(reachable);
    @memset(reachable, false);
    for (func.blocks.items) |block| {
        if (block.id >= block_count) continue;
        if (dom.idom[block.id] != Dominators.none) reachable[block.id] = true;
    }

    const candidate = try temp.alloc(bool, value_count);
    defer temp.free(candidate);
    @memset(candidate, false);
    for (func.blocks.items) |block| {
        if (block.id >= block_count or !reachable[block.id]) continue;
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.id >= value_count) continue;
            if (isFloatingCandidate(value)) candidate[value.id] = true;
        }
    }

    const use_count = try temp.alloc(u32, value_count);
    defer temp.free(use_count);
    @memset(use_count, 0);

    const unreachable_use = try temp.alloc(bool, value_count);
    defer temp.free(unreachable_use);
    @memset(unreachable_use, false);

    for (func.blocks.items) |block| {
        if (block.id >= block_count) continue;
        const block_reachable = reachable[block.id];
        var cur = block.first;
        while (cur) |user| : (cur = user.next) {
            for (user.operands) |operand| {
                countUse(operand, block_reachable, candidate, use_count, unreachable_use);
            }
            for (user.frame_state) |operand| {
                countUse(operand, block_reachable, candidate, use_count, unreachable_use);
            }
            switch (user.extra) {
                .br => |edge| countEdgeUses(edge, block_reachable, candidate, use_count, unreachable_use),
                .brif => |info| {
                    countEdgeUses(info.then_edge, block_reachable, candidate, use_count, unreachable_use);
                    countEdgeUses(info.else_edge, block_reachable, candidate, use_count, unreachable_use);
                },
                else => {},
            }
        }
    }

    const movable = try temp.alloc(bool, value_count);
    defer temp.free(movable);
    @memset(movable, false);

    const use_start = try temp.alloc(u32, value_count);
    defer temp.free(use_start);
    @memset(use_start, 0);

    const use_end = try temp.alloc(u32, value_count);
    defer temp.free(use_end);
    @memset(use_end, 0);

    var total_uses: usize = 0;
    for (0..value_count) |id| {
        if (!candidate[id]) continue;
        if (unreachable_use[id]) continue;
        if (use_count[id] == 0) continue;
        movable[id] = true;
        use_start[id] = @intCast(total_uses);
        total_uses += use_count[id];
        use_end[id] = @intCast(total_uses);
    }
    if (total_uses == 0) return false;

    const uses = try temp.alloc(Use, total_uses);
    defer temp.free(uses);

    const fill_cursor = try temp.alloc(u32, value_count);
    defer temp.free(fill_cursor);
    @memcpy(fill_cursor, use_start);

    for (func.blocks.items) |block| {
        if (block.id >= block_count or !reachable[block.id]) continue;
        var cur = block.first;
        while (cur) |user| : (cur = user.next) {
            for (user.operands) |operand| {
                fillUse(uses, fill_cursor, movable, operand, user, block);
            }
            for (user.frame_state) |operand| {
                fillUse(uses, fill_cursor, movable, operand, user, block);
            }
            switch (user.extra) {
                .br => |edge| fillEdgeUses(uses, fill_cursor, movable, edge, user, block),
                .brif => |info| {
                    fillEdgeUses(uses, fill_cursor, movable, info.then_edge, user, block);
                    fillEdgeUses(uses, fill_cursor, movable, info.else_edge, user, block);
                },
                else => {},
            }
        }
    }

    const dep_count = try temp.alloc(u32, value_count);
    defer temp.free(dep_count);
    @memset(dep_count, 0);

    for (0..value_count) |id| {
        if (!movable[id]) continue;
        const value = values_by_id[id] orelse {
            movable[id] = false;
            continue;
        };
        var deps: u32 = 0;
        for (value.operands) |operand| {
            if (operand.id < value_count and movable[operand.id]) deps += 1;
        }
        dep_count[id] = deps;
    }

    var movable_count: usize = 0;
    for (movable) |item| {
        if (item) movable_count += 1;
    }
    if (movable_count == 0) return false;

    const heap = try temp.alloc(u32, value_count);
    defer temp.free(heap);
    var heap_len: usize = 0;
    for (0..value_count) |id| {
        if (!movable[id]) continue;
        if (dep_count[id] == 0) heapPush(heap, &heap_len, @intCast(id));
    }

    const topo_ids = try temp.alloc(u32, value_count);
    defer temp.free(topo_ids);
    var topo_len: usize = 0;
    while (heap_len > 0) {
        const id = heapPop(heap, &heap_len);
        topo_ids[topo_len] = id;
        topo_len += 1;

        const start = use_start[id];
        const end = use_end[id];
        for (uses[start..end]) |use| {
            const user_id = use.user.id;
            if (user_id >= value_count) continue;
            if (!movable[user_id]) continue;
            if (dep_count[user_id] == 0) continue;
            dep_count[user_id] -= 1;
            if (dep_count[user_id] == 0) heapPush(heap, &heap_len, user_id);
        }
    }
    if (topo_len == 0) return false;

    if (topo_len < movable_count) {
        const in_topo = try temp.alloc(bool, value_count);
        defer temp.free(in_topo);
        @memset(in_topo, false);
        for (topo_ids[0..topo_len]) |id| in_topo[id] = true;
        for (0..value_count) |id| {
            if (movable[id] and !in_topo[id]) movable[id] = false;
        }
    }

    const depth = try temp.alloc(u32, block_count);
    defer temp.free(depth);
    @memset(depth, 0);
    for (dom.order) |block_id| {
        if (block_id >= block_count) continue;
        if (block_id == dom.entry_id) {
            depth[block_id] = 0;
            continue;
        }
        const parent = dom.idom[block_id];
        if (parent == Dominators.none or parent >= block_count) continue;
        depth[block_id] = depth[parent] + 1;
    }

    const topo_rank = try temp.alloc(u32, value_count);
    defer temp.free(topo_rank);
    @memset(topo_rank, 0);
    for (topo_ids[0..topo_len], 0..) |id, index| {
        topo_rank[id] = @intCast(index);
    }

    const place = try temp.alloc(?*Block, value_count);
    defer temp.free(place);
    @memset(place, null);

    var state = Gcm{
        .func = func,
        .dom = &dom,
        .loops = &loops,
        .blocks_by_id = blocks_by_id,
        .values_by_id = values_by_id,
        .movable = movable,
        .uses = uses,
        .use_start = use_start,
        .use_end = use_end,
        .place = place,
        .depth = depth,
        .topo = topo_ids[0..topo_len],
        .topo_rank = topo_rank,
        .value_count = value_count,
    };

    var attempts: usize = 0;
    while (attempts <= topo_len) : (attempts += 1) {
        state.resetPlacements();
        state.computeLate();
        state.hoistLoops();
        state.preserveUnconditionalBlocks();
        if (!state.validatePlacements()) return false;

        const schedule_input = gcm_schedule.Input{
            .func = state.func,
            .blocks_by_id = state.blocks_by_id,
            .values_by_id = state.values_by_id,
            .movable = state.movable,
            .uses = state.uses,
            .use_start = state.use_start,
            .use_end = state.use_end,
            .place = state.place,
            .topo = state.topo,
            .topo_rank = state.topo_rank,
            .value_count = state.value_count,
        };
        const outcome = try gcm_schedule.scheduleBlocks(temp, &schedule_input);
        if (outcome.ok) return outcome.changed;
        if (outcome.offending_id >= value_count) return false;
        if (!state.movable[outcome.offending_id]) return false;
        state.movable[outcome.offending_id] = false;
    }
    return false;
}

fn countUse(
    operand: *Value,
    block_reachable: bool,
    candidate: []const bool,
    use_count: []u32,
    unreachable_use: []bool,
) void {
    if (operand.id >= candidate.len) return;
    if (!candidate[operand.id]) return;
    if (!block_reachable) {
        unreachable_use[operand.id] = true;
        return;
    }
    use_count[operand.id] += 1;
}

fn countEdgeUses(
    edge: ir.Edge,
    block_reachable: bool,
    candidate: []const bool,
    use_count: []u32,
    unreachable_use: []bool,
) void {
    for (edge.args) |maybe_arg| {
        const arg = maybe_arg orelse continue;
        countUse(arg, block_reachable, candidate, use_count, unreachable_use);
    }
}

fn fillUse(
    uses: []Use,
    cursor: []u32,
    movable: []const bool,
    operand: *Value,
    user: *Value,
    block: *Block,
) void {
    if (operand.id >= movable.len) return;
    if (!movable[operand.id]) return;
    const index = cursor[operand.id];
    if (index >= uses.len) return;
    uses[index] = .{ .user = user, .block = block };
    cursor[operand.id] = index + 1;
}

fn fillEdgeUses(
    uses: []Use,
    cursor: []u32,
    movable: []const bool,
    edge: ir.Edge,
    user: *Value,
    block: *Block,
) void {
    for (edge.args) |maybe_arg| {
        const arg = maybe_arg orelse continue;
        fillUse(uses, cursor, movable, arg, user, block);
    }
}

fn lcaBlockId(a: u32, b: u32, idom: []const u32, depth: []const u32) u32 {
    var x = a;
    var y = b;
    while (depth[x] > depth[y]) x = idom[x];
    while (depth[y] > depth[x]) y = idom[y];
    while (x != y) {
        x = idom[x];
        y = idom[y];
    }
    return x;
}

fn heapPush(heap: []u32, length: *usize, id: u32) void {
    var index = length.*;
    heap[index] = id;
    length.* += 1;
    while (index > 0) {
        const parent = (index - 1) / 2;
        if (heap[parent] <= heap[index]) break;
        const temporary = heap[parent];
        heap[parent] = heap[index];
        heap[index] = temporary;
        index = parent;
    }
}

fn heapPop(heap: []u32, length: *usize) u32 {
    const result = heap[0];
    length.* -= 1;
    if (length.* == 0) return result;

    heap[0] = heap[length.*];
    var index: usize = 0;
    while (true) {
        const left = index * 2 + 1;
        if (left >= length.*) break;
        const right = left + 1;
        var smallest = left;
        if (right < length.* and heap[right] < heap[left]) smallest = right;
        if (heap[index] <= heap[smallest]) break;
        const temporary = heap[index];
        heap[index] = heap[smallest];
        heap[smallest] = temporary;
        index = smallest;
    }
    return result;
}
