const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const val = @import("../../interp/value.zig");
const checked = @import("../../interp/checked.zig");
const edit = @import("../../ir/edit.zig");

const Type = types.Type;
const Value = ir.Value;
const Block = ir.Block;

const Constant = struct {
    ty: *const Type,
    bits: u128,
};

const Lattice = union(enum) {
    undefined,
    constant: Constant,
    varying,

    fn eql(a: Lattice, b: Lattice) bool {
        return switch (a) {
            .undefined => b == .undefined,
            .varying => b == .varying,
            .constant => |ca| switch (b) {
                .constant => |cb| ca.ty == cb.ty and ca.bits == cb.bits,
                else => false,
            },
        };
    }
};

const Incoming = struct {
    source: u32,
    slot: u8,
};

const ConstKey = struct {
    ty: *const Type,
    bits: u128,
};

fn meet(a: Lattice, b: Lattice) Lattice {
    return switch (a) {
        .undefined => b,
        .varying => .varying,
        .constant => |ca| switch (b) {
            .undefined => a,
            .varying => .varying,
            .constant => |cb| if (ca.ty == cb.ty and ca.bits == cb.bits) a else .varying,
        },
    };
}

pub fn propagate(temp: std.mem.Allocator, func: *ir.Function) error{OutOfMemory}!bool {
    const entry = func.entry orelse return false;
    const block_count: usize = @intCast(func.next_block_id);
    const value_count: usize = @intCast(func.next_value_id);
    if (block_count == 0 or value_count == 0) return false;

    const blocks_by_id = try temp.alloc(?*Block, block_count);
    defer temp.free(blocks_by_id);
    @memset(blocks_by_id, null);
    for (func.blocks.items) |block| {
        if (block.id < block_count) {
            blocks_by_id[block.id] = block;
        }
    }

    const values_by_id = try temp.alloc(?*Value, value_count);
    defer temp.free(values_by_id);
    @memset(values_by_id, null);
    for (func.values.items) |value| {
        if (value.id < value_count) {
            values_by_id[value.id] = value;
        }
    }

    const lat = try temp.alloc(Lattice, value_count);
    @memset(lat, .undefined);

    const block_exec = try temp.alloc(bool, block_count);
    defer temp.free(block_exec);
    @memset(block_exec, false);

    const edge0 = try temp.alloc(bool, block_count);
    defer temp.free(edge0);
    @memset(edge0, false);

    const edge1 = try temp.alloc(bool, block_count);
    defer temp.free(edge1);
    @memset(edge1, false);

    const queued = try temp.alloc(bool, value_count);
    defer temp.free(queued);
    @memset(queued, false);

    const used = try temp.alloc(bool, value_count);
    defer temp.free(used);
    @memset(used, false);

    const users = try temp.alloc(std.ArrayList(u32), value_count);
    defer {
        for (users) |*list| list.deinit(temp);
        temp.free(users);
    }
    for (users) |*list| list.* = .empty;

    const incoming = try temp.alloc(std.ArrayList(Incoming), block_count);
    defer {
        for (incoming) |*list| list.deinit(temp);
        temp.free(incoming);
    }
    for (incoming) |*list| list.* = .empty;

    const results = try temp.alloc(?val.Result, value_count);
    defer temp.free(results);
    @memset(results, null);

    for (func.values.items) |value| {
        if (value.id >= value_count) continue;
        for (value.operands) |operand| {
            if (operand.id >= value_count) continue;
            try users[operand.id].append(temp, value.id);
        }
    }

    for (func.blocks.items) |block| {
        if (block.id >= block_count) continue;
        const term = block.last orelse continue;
        switch (term.extra) {
            .br => |edge| try addEdge(temp, value_count, block_count, users, incoming, block.id, 0, edge),
            .brif => |info| {
                try addEdge(temp, value_count, block_count, users, incoming, block.id, 0, info.then_edge);
                try addEdge(temp, value_count, block_count, users, incoming, block.id, 1, info.else_edge);
            },
            else => {},
        }
    }

    for (func.values.items) |value| {
        if (value.id >= value_count) continue;
        lat[value.id] = try initialLattice(value);
    }

    var solver = Solver{
        .temp = temp,
        .func = func,
        .block_count = block_count,
        .value_count = value_count,
        .blocks_by_id = blocks_by_id,
        .values_by_id = values_by_id,
        .lat = lat,
        .block_exec = block_exec,
        .edge0 = edge0,
        .edge1 = edge1,
        .queued = queued,
        .used = used,
        .users = users,
        .incoming = incoming,
        .results = results,
        .queue = .empty,
    };
    defer solver.queue.deinit(temp);

    if (entry.id < block_count) {
        block_exec[entry.id] = true;
        try solver.enqueueBlockContents(entry);
    }

    try solver.run();

    const folded = solver.foldBranches();
    solver.computeUsed();
    const rewritten = try solver.rewriteConstants();

    if (folded) {
        try edit.rebuildPreds(func);
    }

    return folded or rewritten;
}

fn addEdge(
    temp: std.mem.Allocator,
    value_count: usize,
    block_count: usize,
    users: []std.ArrayList(u32),
    incoming: []std.ArrayList(Incoming),
    source_id: u32,
    slot: u8,
    edge: ir.Edge,
) !void {
    if (edge.block.id >= block_count) return;
    try incoming[edge.block.id].append(temp, .{ .source = source_id, .slot = slot });

    for (edge.args, 0..) |maybe_arg, index| {
        const arg = maybe_arg orelse continue;
        if (index >= edge.block.params.items.len) continue;
        if (arg.id >= value_count) continue;
        const param = edge.block.params.items[index];
        try users[arg.id].append(temp, param.id);
    }
}

fn initialLattice(value: *Value) error{OutOfMemory}!Lattice {
    if (isConstOp(value.op)) {
        if (value.secret) return .varying;
        const res = val.evalConst(value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .varying,
        };
        if (res.poison or res.wide != null or res.elements.len != 0) return .varying;
        if (!supportsConstType(res.ty)) return .varying;
        if (isPointerType(res.ty) and res.bits != 0) return .varying;
        return .{ .constant = .{ .ty = res.ty, .bits = res.bits } };
    }
    if (value.op == .param and value.block == null) return .varying;
    return .undefined;
}

fn isConstOp(op: ir.Op) bool {
    return switch (op) {
        .const_int, .const_float, .const_null => true,
        else => false,
    };
}

fn isPointerType(ty: *const Type) bool {
    return ty.kind == .ptr or ty.kind == .ref;
}

fn supportsConstType(ty: *const Type) bool {
    if (ty.isInt()) return ty.bits > 0 and ty.bits <= 128;
    if (ty.isBf16()) return ty.bits == 16;
    if (ty.kind == .float) return ty.bits == 16 or ty.bits == 32 or ty.bits == 64;
    if (isPointerType(ty)) return true;
    return false;
}

fn isEvaluableOp(op: ir.Op) bool {
    return switch (op) {
        .add,
        .sub,
        .mul,
        .udiv,
        .sdiv,
        .urem,
        .srem,
        .and_,
        .or_,
        .xor,
        .shl,
        .lshr,
        .ashr,
        .popcount,
        .byteswap,
        .fadd,
        .fsub,
        .fmul,
        .fdiv,
        .fneg,
        .fabs,
        .icmp,
        .fcmp,
        .sext,
        .zext,
        .trunc,
        .bitcast,
        .sitofp,
        .uitofp,
        .fptosi,
        .fptoui,
        .fpext,
        .fptrunc,
        .udiv_safe,
        .sdiv_safe,
        .urem_safe,
        .srem_safe,
        => true,
        else => false,
    };
}

fn evaluateOp(
    temp: std.mem.Allocator,
    value: *Value,
    results: []?val.Result,
) val.Error!val.Result {
    return switch (value.op) {
        .add, .sub, .mul, .and_, .or_, .xor => val.evalIntBinary(results, value),
        .udiv, .sdiv, .urem, .srem => val.evalIntDiv(results, value),
        .shl, .lshr, .ashr => val.evalIntShift(results, value),
        .popcount, .byteswap => val.evalIntUnary(results, value),
        .udiv_safe, .sdiv_safe, .urem_safe, .srem_safe => checked.evalSafeDiv(temp, results, value),
        .fadd, .fsub, .fmul, .fdiv => val.evalFloatBinary(results, value),
        .fneg, .fabs => val.evalFloatUnary(results, value),
        .icmp => val.evalIcmp(results, value),
        .fcmp => val.evalFcmp(results, value),
        .sext, .zext, .trunc => val.evalIntConv(results, value),
        .bitcast => val.evalBitcast(results, value),
        .sitofp, .uitofp => val.evalIntToFloat(temp, results, value),
        .fptosi, .fptoui => val.evalFloatToInt(temp, results, value),
        .fpext, .fptrunc => val.evalFloatConv(results, value),
        else => error.InvalidOperand,
    };
}

const Solver = struct {
    temp: std.mem.Allocator,
    func: *ir.Function,
    block_count: usize,
    value_count: usize,
    blocks_by_id: []?*Block,
    values_by_id: []?*Value,
    lat: []Lattice,
    block_exec: []bool,
    edge0: []bool,
    edge1: []bool,
    queued: []bool,
    used: []bool,
    users: []std.ArrayList(u32),
    incoming: []std.ArrayList(Incoming),
    results: []?val.Result,
    queue: std.ArrayList(u32),

    fn enqueue(self: *Solver, id: u32) !void {
        if (id >= self.value_count) return;
        if (self.queued[id]) return;
        self.queued[id] = true;
        try self.queue.append(self.temp, id);
    }

    fn setLat(self: *Solver, id: u32, next: Lattice) !bool {
        if (id >= self.value_count) return false;
        if (self.lat[id].eql(next)) return false;
        self.lat[id] = next;
        for (self.users[id].items) |user_id| {
            try self.enqueue(user_id);
        }
        return true;
    }

    fn latticeOf(self: *const Solver, value: *const Value) Lattice {
        if (value.id >= self.value_count) return .varying;
        return self.lat[value.id];
    }

    fn enqueueBlockContents(self: *Solver, block: *Block) !void {
        for (block.params.items) |param| {
            try self.enqueue(param.id);
        }
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            try self.enqueue(value.id);
        }
    }

    fn markEdge(self: *Solver, source_id: u32, slot: u8, target_id: u32) !void {
        if (source_id >= self.block_count or target_id >= self.block_count) return;
        const flag = if (slot == 0) &self.edge0[source_id] else &self.edge1[source_id];
        if (flag.*) return;
        flag.* = true;

        const target = self.blocks_by_id[target_id] orelse return;
        if (!self.block_exec[target_id]) {
            self.block_exec[target_id] = true;
            try self.enqueueBlockContents(target);
        } else {
            for (target.params.items) |param| {
                try self.enqueue(param.id);
            }
        }
    }

    fn edgeExecutable(self: *const Solver, source_id: u32, slot: u8) bool {
        if (source_id >= self.block_count) return false;
        return if (slot == 0) self.edge0[source_id] else self.edge1[source_id];
    }

    fn run(self: *Solver) !void {
        while (self.queue.pop()) |id| {
            self.queued[id] = false;
            try self.processValue(id);
        }
    }

    fn processValue(self: *Solver, id: u32) !void {
        const value = self.values_by_id[id] orelse return;

        if (value.op == .param) {
            const block = value.block orelse return;
            if (block.id >= self.block_count or !self.block_exec[block.id]) return;
            try self.refreshParam(value);
            return;
        }

        const block = value.block orelse return;
        if (block.id >= self.block_count or !self.block_exec[block.id]) return;

        switch (value.op) {
            .br => {
                const edge = switch (value.extra) {
                    .br => |e| e,
                    else => return,
                };
                try self.markEdge(block.id, 0, edge.block.id);
                return;
            },
            .brif => {
                try self.processBranch(value, block);
                return;
            },
            .const_int, .const_float, .const_null => return,
            else => {},
        }

        const next = try self.computeValue(value);
        _ = try self.setLat(value.id, next);
    }

    fn processBranch(self: *Solver, term: *Value, block: *Block) !void {
        const info = switch (term.extra) {
            .brif => |b| b,
            else => return,
        };
        if (term.operands.len != 1) {
            try self.markEdge(block.id, 0, info.then_edge.block.id);
            try self.markEdge(block.id, 1, info.else_edge.block.id);
            return;
        }

        const cond = term.operands[0];
        switch (self.latticeOf(cond)) {
            .undefined => return,
            .varying => {
                try self.markEdge(block.id, 0, info.then_edge.block.id);
                try self.markEdge(block.id, 1, info.else_edge.block.id);
            },
            .constant => |constant| {
                if (!constant.ty.isInt() or constant.ty.bits != 1) {
                    try self.markEdge(block.id, 0, info.then_edge.block.id);
                    try self.markEdge(block.id, 1, info.else_edge.block.id);
                    return;
                }
                if ((constant.bits & 1) != 0) {
                    try self.markEdge(block.id, 0, info.then_edge.block.id);
                } else {
                    try self.markEdge(block.id, 1, info.else_edge.block.id);
                }
            },
        }
    }

    fn refreshParam(self: *Solver, param: *Value) !void {
        if (param.secret) {
            _ = try self.setLat(param.id, .varying);
            return;
        }
        const block = param.block orelse return;
        if (param.param_index >= block.params.items.len) return;
        const index: usize = @intCast(param.param_index);

        var result: Lattice = .undefined;
        const edges = self.incoming[block.id].items;
        for (edges) |info| {
            if (!self.edgeExecutable(info.source, info.slot)) continue;
            const source_block = self.blocks_by_id[info.source] orelse continue;
            const term = source_block.last orelse continue;
            const edge = edgeAt(term, info.slot) orelse continue;
            if (index >= edge.args.len) {
                result = .varying;
                break;
            }
            const arg = edge.args[index] orelse {
                result = .varying;
                break;
            };
            result = meet(result, self.latticeOf(arg));
        }
        _ = try self.setLat(param.id, result);
    }

    fn computeValue(self: *Solver, value: *Value) !Lattice {
        if (value.secret or value.frame_state.len != 0) return .varying;

        switch (value.op) {
            .select => return self.computeSelect(value),
            .freeze => return self.computeFreeze(value),
            else => {},
        }

        if (!isEvaluableOp(value.op)) return .varying;
        if (!supportsConstType(value.ty)) return .varying;

        var saw_undefined = false;
        for (value.operands) |operand| {
            switch (self.latticeOf(operand)) {
                .undefined => saw_undefined = true,
                .varying => return .varying,
                .constant => {},
            }
        }
        if (saw_undefined) return .undefined;

        for (value.operands) |operand| {
            const constant = switch (self.latticeOf(operand)) {
                .constant => |c| c,
                else => unreachable,
            };
            if (operand.id >= self.value_count) continue;
            self.results[operand.id] = .{
                .ty = constant.ty,
                .bits = constant.bits,
                .poison = false,
            };
        }

        const evaluated = evaluateOp(self.temp, value, self.results);
        for (value.operands) |operand| {
            if (operand.id >= self.value_count) continue;
            self.results[operand.id] = null;
        }

        const res = evaluated catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .varying,
        };
        if (res.poison or res.wide != null or res.elements.len != 0) return .varying;
        if (!res.ty.eql(value.ty)) return .varying;
        if (!supportsConstType(res.ty)) return .varying;
        if (isPointerType(res.ty) and res.bits != 0) return .varying;
        return .{ .constant = .{ .ty = res.ty, .bits = res.bits } };
    }

    fn computeSelect(self: *Solver, value: *Value) Lattice {
        if (value.operands.len != 3) return .varying;
        const cond_lat = self.latticeOf(value.operands[0]);
        const then_lat = self.latticeOf(value.operands[1]);
        const else_lat = self.latticeOf(value.operands[2]);

        switch (cond_lat) {
            .undefined => return .undefined,
            .varying => return meet(then_lat, else_lat),
            .constant => |constant| {
                if (!constant.ty.isInt() or constant.ty.bits != 1) return .varying;
                const chosen = if ((constant.bits & 1) != 0) then_lat else else_lat;
                return chosen;
            },
        }
    }

    fn computeFreeze(self: *Solver, value: *Value) Lattice {
        if (value.operands.len != 1) return .varying;
        const operand_lat = self.latticeOf(value.operands[0]);
        return switch (operand_lat) {
            .undefined => .undefined,
            .varying => .varying,
            .constant => |constant| if (constant.ty.eql(value.ty))
                .{ .constant = .{ .ty = value.ty, .bits = constant.bits } }
            else
                .varying,
        };
    }

    fn foldBranches(self: *Solver) bool {
        var changed = false;
        for (self.func.blocks.items) |block| {
            if (block.id >= self.block_count) continue;
            if (!self.block_exec[block.id]) continue;
            const term = block.last orelse continue;
            if (term.op != .brif) continue;
            if (term.operands.len != 1) continue;

            const cond_lat = self.latticeOf(term.operands[0]);
            const constant = switch (cond_lat) {
                .constant => |c| c,
                else => continue,
            };
            if (!constant.ty.isInt() or constant.ty.bits != 1) continue;

            const info = switch (term.extra) {
                .brif => |b| b,
                else => continue,
            };
            const selected = if ((constant.bits & 1) != 0) info.then_edge else info.else_edge;

            term.op = .br;
            term.operands = &.{};
            term.flags = .{};
            term.trap_code = 0;
            term.extra = .{ .br = selected };
            changed = true;
        }
        return changed;
    }

    fn computeUsed(self: *Solver) void {
        @memset(self.used, false);
        for (self.func.values.items) |value| {
            for (value.operands) |operand| self.markUsed(operand);
            for (value.frame_state) |operand| self.markUsed(operand);
        }
        for (self.func.blocks.items) |block| {
            const term = block.last orelse continue;
            switch (term.extra) {
                .br => |edge| self.markEdgeUsed(edge),
                .brif => |info| {
                    self.markEdgeUsed(info.then_edge);
                    self.markEdgeUsed(info.else_edge);
                },
                else => {},
            }
        }
    }

    fn markUsed(self: *Solver, value: *const Value) void {
        if (value.id < self.value_count) {
            self.used[value.id] = true;
        }
    }

    fn markEdgeUsed(self: *Solver, edge: ir.Edge) void {
        for (edge.args) |maybe_arg| {
            const arg = maybe_arg orelse continue;
            self.markUsed(arg);
        }
    }

    fn rewriteConstants(self: *Solver) !bool {
        const entry = self.func.entry orelse return false;
        const first = entry.first orelse return false;

        var originals: std.ArrayList(*Value) = .empty;
        defer originals.deinit(self.temp);
        for (self.func.values.items) |value| {
            if (value.id < self.value_count) {
                try originals.append(self.temp, value);
            }
        }

        var constants = std.AutoHashMap(ConstKey, *Value).init(self.temp);
        defer constants.deinit();

        var changed = false;
        for (originals.items) |value| {
            if (isConstOp(value.op)) continue;
            if (value.op == .param and value.block == null) continue;
            if (!self.used[value.id]) continue;

            const block = value.block orelse continue;
            if (block.id >= self.block_count) continue;
            if (!self.block_exec[block.id]) continue;

            const constant = switch (self.lat[value.id]) {
                .constant => |c| c,
                else => continue,
            };
            const key = ConstKey{ .ty = constant.ty, .bits = constant.bits };
            const replacement = if (constants.get(key)) |existing|
                existing
            else blk: {
                const created = try self.createConstant(entry, first, key);
                try constants.put(key, created);
                break :blk created;
            };

            self.func.replaceAllUses(value, replacement);
            changed = true;
        }
        return changed;
    }

    fn createConstant(self: *Solver, entry: *Block, before: *Value, key: ConstKey) error{OutOfMemory}!*Value {
        const module_alloc = self.func.module.ctx.alloc;
        const ty = key.ty;
        var created: *Value = undefined;

        if (ty.isInt()) {
            const signed: i128 = @bitCast(key.bits);
            const bytes = ir.intConstFromI128(module_alloc, ty, signed) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => unreachable,
            };
            created = try self.func.newValue(.const_int, ty, &.{}, .{}, .{ .int_const = bytes });
        } else if (ty.isFloat()) {
            created = try self.func.newValue(.const_float, ty, &.{}, .{}, .{ .float_const = @truncate(key.bits) });
        } else if (isPointerType(ty)) {
            created = try self.func.newValue(.const_null, ty, &.{}, .{}, .none);
        } else {
            unreachable;
        }

        edit.insertBefore(entry, before, created);
        created.source_loc = before.source_loc;
        return created;
    }
};

fn edgeAt(term: *const Value, slot: u8) ?ir.Edge {
    return switch (term.extra) {
        .br => |edge| if (slot == 0) edge else null,
        .brif => |info| switch (slot) {
            0 => info.then_edge,
            1 => info.else_edge,
            else => null,
        },
        else => null,
    };
}
