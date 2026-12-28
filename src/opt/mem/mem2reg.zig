const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const dominators_mod = @import("../../analysis/dominators.zig");
const edit = @import("../../ir/edit.zig");

const Value = ir.Value;
const Block = ir.Block;
const Type = types.Type;
const Dominators = dominators_mod.Dominators;

const max_alloca_bytes: u64 = 1 << 30;

pub fn promoteScalarAllocas(temp: std.mem.Allocator, func: *ir.Function) !bool {
    const entry = func.entry orelse return false;

    var candidates: std.ArrayList(*Value) = .empty;
    defer candidates.deinit(temp);

    var cur = entry.first;
    while (cur) |v| : (cur = v.next) {
        if (v.op == .alloca) {
            try candidates.append(temp, v);
        }
    }
    if (candidates.items.len == 0) return false;

    try edit.rebuildPreds(func);

    var dom = Dominators.compute(temp, func) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingEntry => return false,
    };
    defer dom.deinit();

    for (entry.preds.items) |pred| {
        if (isReachable(&dom, pred.block)) return false;
    }

    const count: usize = @intCast(func.next_block_id);
    const blocks_by_id = try temp.alloc(?*Block, count);
    defer temp.free(blocks_by_id);
    @memset(blocks_by_id, null);
    for (func.blocks.items) |block| {
        if (block.id < count) {
            blocks_by_id[block.id] = block;
        }
    }

    const children = try temp.alloc(std.ArrayList(u32), count);
    defer {
        for (children) |*list| list.deinit(temp);
        temp.free(children);
    }
    for (children) |*list| {
        list.* = .empty;
    }
    for (dom.order) |block_id| {
        if (block_id == dom.entry_id) continue;
        const parent = dom.idom[block_id];
        if (parent == Dominators.none) continue;
        try children[parent].append(temp, block_id);
    }

    const df = try temp.alloc(std.ArrayList(u32), count);
    defer {
        for (df) |*list| list.deinit(temp);
        temp.free(df);
    }
    for (df) |*list| {
        list.* = .empty;
    }
    try computeDominanceFrontiers(temp, &dom, blocks_by_id, df);

    var state = State{
        .temp = temp,
        .func = func,
        .dom = &dom,
        .blocks_by_id = blocks_by_id,
        .children = children,
        .df = df,
        .param_of_block = try temp.alloc(?*Value, count),
        .live_in = try temp.alloc(bool, count),
        .use_before_store = try temp.alloc(bool, count),
        .has_store = try temp.alloc(bool, count),
        .in_idf = try temp.alloc(bool, count),
        .changed = false,
    };
    defer {
        temp.free(state.param_of_block);
        temp.free(state.live_in);
        temp.free(state.use_before_store);
        temp.free(state.has_store);
        temp.free(state.in_idf);
    }
    @memset(state.param_of_block, null);

    for (candidates.items) |alloca_value| {
        if (alloca_value.block != entry) continue;
        try state.processAlloca(alloca_value);
    }
    state.forwards.apply(func);

    if (state.changed) {
        edit.compactValues(func);
    }
    return state.changed;
}

const State = struct {
    temp: std.mem.Allocator,
    func: *ir.Function,
    dom: *const Dominators,
    blocks_by_id: []?*Block,
    children: []std.ArrayList(u32),
    df: []std.ArrayList(u32),
    param_of_block: []?*Value,
    live_in: []bool,
    use_before_store: []bool,
    has_store: []bool,
    in_idf: []bool,
    changed: bool,
    forwards: ir.Forwarding = .{},

    fn processAlloca(self: *State, alloca_value: *Value) !void {
        const info = switch (alloca_value.extra) {
            .alloca => |a| a,
            else => return,
        };

        if (alloca_value.secret or alloca_value.frame_state.len != 0) return;
        if (alloca_value.flags.volatile_) return;
        if (info.alignment == 0 or !std.math.isPowerOfTwo(info.alignment)) return;

        const total_bytes = allocaSize(alloca_value, info) orelse return;
        var usage = (try self.analyzeUses(alloca_value, info, total_bytes)) orelse return;
        defer usage.deinit(self.temp);

        if (usage.loads.items.len == 0) {
            removePromoted(alloca_value, &usage);
            self.changed = true;
            return;
        }

        const var_ty = usage.access_ty.?;

        var load_set = std.AutoHashMap(*Value, void).init(self.temp);
        defer load_set.deinit();
        for (usage.loads.items) |v| {
            try load_set.put(v, {});
        }

        var store_set = std.AutoHashMap(*Value, void).init(self.temp);
        defer store_set.deinit();
        for (usage.stores.items) |v| {
            try store_set.put(v, {});
        }

        @memset(self.param_of_block, null);
        @memset(self.live_in, false);
        @memset(self.use_before_store, false);
        @memset(self.has_store, false);
        @memset(self.in_idf, false);

        var def_blocks: std.ArrayList(u32) = .empty;
        defer def_blocks.deinit(self.temp);

        for (self.dom.order) |block_id| {
            const block = self.blocks_by_id[block_id] orelse continue;
            var seen_store = false;
            var use_before = false;
            var has_store = false;

            var cur = block.first;
            while (cur) |v| : (cur = v.next) {
                if (store_set.contains(v)) {
                    seen_store = true;
                    has_store = true;
                } else if (load_set.contains(v)) {
                    if (!seen_store) {
                        use_before = true;
                    }
                }
            }

            self.use_before_store[block_id] = use_before;
            self.has_store[block_id] = has_store;
            self.live_in[block_id] = use_before;
            if (has_store) {
                try def_blocks.append(self.temp, block_id);
            }
        }

        var liveness_changed = true;
        while (liveness_changed) {
            liveness_changed = false;
            var index = self.dom.order.len;
            while (index > 0) {
                index -= 1;
                const block_id = self.dom.order[index];
                const block = self.blocks_by_id[block_id] orelse continue;
                var live = self.use_before_store[block_id];
                if (!self.has_store[block_id]) {
                    var edge_index: u32 = 0;
                    while (successorAt(block, edge_index)) |successor| : (edge_index += 1) {
                        if (successor.id >= self.live_in.len) continue;
                        if (self.live_in[successor.id]) {
                            live = true;
                            break;
                        }
                    }
                }
                if (live != self.live_in[block_id]) {
                    self.live_in[block_id] = live;
                    liveness_changed = true;
                }
            }
        }

        var work: std.ArrayList(u32) = .empty;
        defer work.deinit(self.temp);
        for (def_blocks.items) |block_id| {
            try work.append(self.temp, block_id);
        }

        while (work.pop()) |block_id| {
            for (self.df[block_id].items) |frontier_id| {
                if (self.in_idf[frontier_id]) continue;
                self.in_idf[frontier_id] = true;
                if (!containsBlock(def_blocks.items, frontier_id)) {
                    try work.append(self.temp, frontier_id);
                }
            }
        }

        var phi_blocks: std.ArrayList(u32) = .empty;
        defer phi_blocks.deinit(self.temp);

        for (self.dom.order) |block_id| {
            if (!self.in_idf[block_id]) continue;
            if (!self.live_in[block_id]) continue;
            const block = self.blocks_by_id[block_id] orelse continue;
            const param = try block.addParam(var_ty, null);
            self.param_of_block[block_id] = param;
            try phi_blocks.append(self.temp, block_id);
        }

        const entry = self.func.entry orelse return;
        const first = entry.first orelse return;
        var zero = try createZeroConst(self.func, if (var_ty.isVector()) var_ty.elem.? else var_ty);
        edit.insertBefore(entry, first, zero);
        if (var_ty.isVector()) {
            const splat = try self.func.newValue(.splat, var_ty, &.{zero}, .{}, .none);
            edit.insertBefore(entry, first, splat);
            zero = splat;
        }

        var rename = RenameContext{
            .func = self.func,
            .blocks_by_id = self.blocks_by_id,
            .children = self.children,
            .param_of_block = self.param_of_block,
            .load_set = &load_set,
            .store_set = &store_set,
            .temp = self.temp,
            .forwards = &self.forwards,
        };
        try rename.renameBlock(entry, zero);

        for (phi_blocks.items) |block_id| {
            const block = self.blocks_by_id[block_id] orelse continue;
            const param = self.param_of_block[block_id] orelse continue;
            for (block.preds.items) |pred| {
                const term = pred.block.last orelse continue;
                const edge = self.func.edgePtr(term, pred.edge) orelse continue;
                if (param.param_index >= edge.args.len) continue;
                if (edge.args[param.param_index] == null) {
                    edge.args[param.param_index] = zero;
                }
            }
        }

        removePromoted(alloca_value, &usage);
        self.changed = true;
    }

    fn analyzeUses(
        self: *State,
        alloca_value: *Value,
        info: ir.AllocaInfo,
        total_bytes: u64,
    ) !?Usage {
        var tracked = std.AutoHashMap(*Value, void).init(self.temp);
        defer tracked.deinit();

        var queue: std.ArrayList(*Value) = .empty;
        defer queue.deinit(self.temp);

        var loads: std.ArrayList(*Value) = .empty;
        var stores: std.ArrayList(*Value) = .empty;
        var bitcasts: std.ArrayList(*Value) = .empty;
        var keep = false;
        defer if (!keep) {
            loads.deinit(self.temp);
            stores.deinit(self.temp);
            bitcasts.deinit(self.temp);
        };

        try tracked.put(alloca_value, {});
        try queue.append(self.temp, alloca_value);

        var access_ty: ?*const Type = null;

        while (queue.pop()) |tracked_value| {
            for (self.func.values.items) |v| {
                if (v.block == null) continue;
                for (v.operands, 0..) |operand, operand_index| {
                    if (self.forwards.resolve(operand) != tracked_value) continue;

                    if (v.op == .load and operand_index == 0) {
                        if (!self.acceptMemory(v, info, total_bytes, v.ty, &access_ty)) return null;
                        try loads.append(self.temp, v);
                        continue;
                    }

                    if (v.op == .store and operand_index == 0) {
                        if (v.operands.len != 2) return null;
                        const value_ty = v.operands[1].ty;
                        if (!self.acceptMemory(v, info, total_bytes, value_ty, &access_ty)) return null;
                        try stores.append(self.temp, v);
                        continue;
                    }

                    if (v.op == .bitcast and operand_index == 0) {
                        if (v.secret or v.frame_state.len != 0) return null;
                        const block = v.block orelse return null;
                        if (!isReachable(self.dom, block)) return null;
                        if (!tracked.contains(v)) {
                            try tracked.put(v, {});
                            try queue.append(self.temp, v);
                            try bitcasts.append(self.temp, v);
                        }
                        continue;
                    }

                    return null;
                }

                for (v.frame_state) |frame_value| {
                    if (self.forwards.resolve(frame_value) == tracked_value) return null;
                }
            }

            for (self.func.blocks.items) |block| {
                const term = block.last orelse continue;
                var term_edges = term.edges();
                while (term_edges.next()) |edge| {
                    if (edgeUses(edge.*, tracked_value, &self.forwards)) return null;
                }
            }
        }

        keep = true;
        return Usage{
            .access_ty = access_ty,
            .loads = loads,
            .stores = stores,
            .bitcasts = bitcasts,
        };
    }

    fn acceptMemory(
        self: *State,
        v: *Value,
        info: ir.AllocaInfo,
        total_bytes: u64,
        access_ty: *const Type,
        current_ty: *?*const Type,
    ) bool {
        const block = v.block orelse return false;
        if (!isReachable(self.dom, block)) return false;
        if (v.secret or v.frame_state.len != 0) return false;
        if (v.flags.volatile_) return false;

        const mem = switch (v.extra) {
            .memory => |m| m,
            else => return false,
        };
        if (mem.volatile_) return false;
        if (mem.alignment == 0) return false;
        if (mem.alignment > info.alignment) return false;
        if (!typeFitsAlloca(info.elem_ty, total_bytes, access_ty)) return false;

        if (current_ty.*) |existing| {
            if (!existing.eql(access_ty)) return false;
        } else {
            current_ty.* = access_ty;
        }
        return true;
    }
};

fn removePromoted(alloca_value: *Value, usage: *const Usage) void {
    for (usage.loads.items) |v| {
        removeValue(v);
    }
    for (usage.stores.items) |v| {
        removeValue(v);
    }
    for (usage.bitcasts.items) |v| {
        removeValue(v);
    }
    removeValue(alloca_value);
}

fn removeValue(v: *Value) void {
    const block = v.block orelse return;
    edit.removeInstruction(block, v);
}

const Usage = struct {
    access_ty: ?*const Type,
    loads: std.ArrayList(*Value),
    stores: std.ArrayList(*Value),
    bitcasts: std.ArrayList(*Value),

    fn deinit(self: *Usage, alloc: std.mem.Allocator) void {
        self.loads.deinit(alloc);
        self.stores.deinit(alloc);
        self.bitcasts.deinit(alloc);
    }
};

const RenameContext = struct {
    func: *ir.Function,
    blocks_by_id: []const ?*Block,
    children: []const std.ArrayList(u32),
    param_of_block: []const ?*Value,
    load_set: *const std.AutoHashMap(*Value, void),
    store_set: *const std.AutoHashMap(*Value, void),
    temp: std.mem.Allocator,
    forwards: *ir.Forwarding,

    fn renameBlock(self: *RenameContext, block: *Block, incoming: *Value) !void {
        var current = incoming;
        if (block.id < self.param_of_block.len) {
            if (self.param_of_block[block.id]) |param| {
                current = param;
            }
        }

        var cur = block.first;
        while (cur) |v| : (cur = v.next) {
            if (self.load_set.contains(v)) {
                try self.forwards.put(self.temp, v, current);
            } else if (self.store_set.contains(v)) {
                current = self.forwards.resolve(v.operands[1]);
            }
        }

        const term = block.last orelse return;
        self.fillEdges(term, current);

        if (block.id >= self.children.len) return;
        for (self.children[block.id].items) |child_id| {
            if (child_id >= self.blocks_by_id.len) continue;
            const child = self.blocks_by_id[child_id] orelse continue;
            try self.renameBlock(child, current);
        }
    }

    fn fillEdges(self: *RenameContext, term: *Value, current: *Value) void {
        var term_edges = term.edges();
        while (term_edges.next()) |edge| {
            self.fillEdge(edge, current);
        }
    }

    fn fillEdge(self: *RenameContext, edge: *ir.Edge, current: *Value) void {
        const target = edge.block;
        if (target.id >= self.param_of_block.len) return;
        const param = self.param_of_block[target.id] orelse return;
        if (param.param_index >= edge.args.len) return;
        edge.args[param.param_index] = current;
    }
};

fn allocaSize(alloca_value: *const Value, info: ir.AllocaInfo) ?u64 {
    const elem_size: u64 = info.elem_ty.sizeBytes();
    if (elem_size == 0) return null;

    var count: u64 = 1;
    if (alloca_value.operands.len == 1) {
        count = constantCount(alloca_value.operands[0]) orelse return null;
    } else if (alloca_value.operands.len != 0) {
        return null;
    }

    if (count == 0 or count > max_alloca_bytes) return null;
    const total = std.math.mul(u64, elem_size, count) catch return null;
    if (total == 0 or total > max_alloca_bytes) return null;
    return total;
}

fn constantCount(v: *const Value) ?u64 {
    if (v.op != .const_int) return null;
    const bytes = switch (v.extra) {
        .int_const => |b| b,
        else => return null,
    };
    if (bytes.len == 0) return null;
    return ir.intConstToU64(bytes);
}

pub fn isRegisterType(ty: *const Type) bool {
    if (ty.isVector()) return !ty.scalable and ty.elem.?.sizeBytes() > 0 and (ty.sizeBytes() == 16 or ty.sizeBytes() == 32) and !(ty.elem.?.isInt() and ty.elem.?.bits == 1);
    return ty.isInt() or ty.isFloat() or ty.isPointer();
}

fn typeFitsAlloca(elem_ty: *const Type, total_bytes: u64, access_ty: *const Type) bool {
    if (!isRegisterType(access_ty)) return false;
    const access_size: u64 = access_ty.sizeBytes();
    if (access_size == 0 or access_size > total_bytes) return false;
    if (elem_ty.eql(access_ty)) return true;
    if (elem_ty.isInt() and elem_ty.bits == 8) return true;
    return false;
}

fn createZeroConst(func: *ir.Function, ty: *const Type) !*Value {
    const alloc = func.module.ctx.alloc;
    if (ty.isInt()) {
        const bytes = ir.intConstFromI128(alloc, ty, 0) catch return error.OutOfMemory;
        return func.newValue(.const_int, ty, &.{}, .{}, .{ .int_const = bytes });
    }
    if (ty.isFloat()) {
        return func.newValue(.const_float, ty, &.{}, .{}, .{ .float_const = 0 });
    }
    if (ty.isPointer()) {
        return func.newValue(.const_null, ty, &.{}, .{}, .none);
    }
    unreachable;
}

fn computeDominanceFrontiers(
    temp: std.mem.Allocator,
    dom: *const Dominators,
    blocks_by_id: []const ?*Block,
    df: []std.ArrayList(u32),
) !void {
    const entry_id = dom.entry_id;

    for (dom.order) |block_id| {
        if (block_id == entry_id) continue;
        const block = blocks_by_id[block_id] orelse continue;

        var pred_count: usize = 0;
        for (block.preds.items) |pred| {
            if (!isReachable(dom, pred.block)) continue;
            pred_count += 1;
        }
        if (pred_count < 2) continue;

        const stop = dom.idom[block_id];
        for (block.preds.items) |pred| {
            if (!isReachable(dom, pred.block)) continue;
            var runner = pred.block.id;
            while (runner != stop) {
                try addFrontier(temp, &df[runner], block_id);
                const next = dom.idom[runner];
                if (next == runner or next == Dominators.none) break;
                runner = next;
            }
        }
    }
}

fn addFrontier(temp: std.mem.Allocator, list: *std.ArrayList(u32), block_id: u32) !void {
    for (list.items) |existing| {
        if (existing == block_id) return;
    }
    try list.append(temp, block_id);
}

fn isReachable(dom: *const Dominators, block: *const Block) bool {
    if (block.id >= dom.idom.len) return false;
    return dom.idom[block.id] != Dominators.none;
}

fn edgeUses(edge: ir.Edge, value: *const Value, forwards: *const ir.Forwarding) bool {
    for (edge.args) |maybe_arg| {
        const arg = maybe_arg orelse continue;
        if (forwards.resolve(arg) == value) return true;
    }
    return false;
}

fn containsBlock(items: []const u32, block_id: u32) bool {
    for (items) |item| {
        if (item == block_id) return true;
    }
    return false;
}

fn successorAt(block: *const Block, edge_index: u32) ?*Block {
    const terminator = block.last orelse return null;
    const edge = terminator.edgeAt(edge_index) orelse return null;
    return edge.block;
}
