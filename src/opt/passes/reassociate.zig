const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");

const max_expansion_nodes: usize = 4096;

const Value = ir.Value;
const Block = ir.Block;
const Type = ir.Type;

const RankContext = struct {
    ranks: []const u32,

    fn lessThan(self: RankContext, a: *Value, b: *Value) bool {
        const rank_a = rankAt(self.ranks, a);
        const rank_b = rankAt(self.ranks, b);
        if (rank_a != rank_b) return rank_a < rank_b;
        return a.id < b.id;
    }
};

pub fn reassociate(temp: std.mem.Allocator, func: *ir.Function) !bool {
    const value_count: usize = @intCast(func.next_value_id);
    if (value_count == 0) return false;

    const uses = try temp.alloc(u32, value_count);
    defer temp.free(uses);
    @memset(uses, 0);
    for (func.values.items) |v| countUses(uses, v);

    const child = try temp.alloc(bool, value_count);
    defer temp.free(child);
    @memset(child, false);
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |v| : (cur = v.next) {
            if (v.id >= value_count) continue;
            if (!isAssocNode(v)) continue;
            if (uses[v.id] == 0) continue;
            for (v.operands) |operand| {
                if (operand.block != block) continue;
                if (operand.id >= value_count) continue;
                if (!isAssocNode(operand)) continue;
                if (operand.op != v.op or operand.ty != v.ty) continue;
                if (uses[operand.id] != 1) continue;
                child[operand.id] = true;
            }
        }
    }

    const ranks = try temp.alloc(u32, value_count);
    defer temp.free(ranks);
    @memset(ranks, std.math.maxInt(u32));

    var changed = false;
    var index = ir.UseIndex.init(temp);
    defer index.deinit();
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |v| {
            const next = v.next;
            if (v.id < value_count and isAssocNode(v) and !child[v.id] and uses[v.id] != 0) {
                if (try reassociateRoot(temp, func, &index, uses, block, v, ranks)) changed = true;
            }
            cur = next;
        }
    }

    return changed;
}

fn isAssocOp(op: ir.Op) bool {
    return switch (op) {
        .add, .mul, .and_, .or_, .xor => true,
        else => false,
    };
}

fn isAssocNode(v: *const Value) bool {
    if (v.block == null) return false;
    if (!isAssocOp(v.op)) return false;
    if (!v.ty.isInt()) return false;
    if (ir.flagsToBits(v.flags) != 0) return false;
    if (v.secret or v.frame_state.len != 0) return false;
    if (v.trap_code != 0) return false;
    if (v.operands.len != 2) return false;
    if (!v.operands[0].ty.eql(v.ty) or !v.operands[1].ty.eql(v.ty)) return false;
    return true;
}

// NOTE: a sum with other users is still computed, so spelling out its terms again only adds work, unless
// one of them is a constant that folds with another.
fn dissolves(v: *const Value, uses: []const u32) bool {
    if (v.id < uses.len and uses[v.id] == 1) return true;
    return v.operands[0].op == .const_int or v.operands[1].op == .const_int;
}

fn countUses(uses: []u32, v: *Value) void {
    for (v.operands) |operand| incrementUse(uses, operand);
    for (v.frame_state) |operand| incrementUse(uses, operand);
    var v_edges = v.edges();
    while (v_edges.next()) |edge| {
        countEdgeUses(uses, edge.*);
    }
}

fn countEdgeUses(uses: []u32, edge: ir.Edge) void {
    for (edge.args) |maybe_arg| {
        const arg = maybe_arg orelse continue;
        incrementUse(uses, arg);
    }
}

fn incrementUse(uses: []u32, v: *const Value) void {
    const id: usize = @intCast(v.id);
    if (id >= uses.len) return;
    uses[id] += 1;
}

fn reassociateRoot(
    temp: std.mem.Allocator,
    func: *ir.Function,
    index: *ir.UseIndex,
    uses: []const u32,
    block: *Block,
    root: *Value,
    ranks: []u32,
) !bool {
    const op = root.op;
    const ty = root.ty;

    var leaves: std.ArrayList(*Value) = .empty;
    defer leaves.deinit(temp);
    var consts: std.ArrayList(*Value) = .empty;
    defer consts.deinit(temp);
    var stack: std.ArrayList(*Value) = .empty;
    defer stack.deinit(temp);

    try stack.append(temp, root.operands[1]);
    try stack.append(temp, root.operands[0]);

    var expanded_count: usize = 0;
    while (stack.pop()) |v| {
        expanded_count += 1;
        if (expanded_count > max_expansion_nodes) return false;
        if (v.secret or v.frame_state.len != 0 or v.trap_code != 0) return false;
        if (v.op == .const_int) {
            const bytes = constBytes(v) orelse return false;
            if (bytes.len != ty.sizeBytes()) return false;
            try consts.append(temp, v);
            continue;
        }
        if (v.block == block and isAssocNode(v) and v.op == op and v.ty == ty and dissolves(v, uses)) {
            try stack.append(temp, v.operands[1]);
            try stack.append(temp, v.operands[0]);
            continue;
        }
        try leaves.append(temp, v);
    }

    if (leaves.items.len == 0) {
        const combined = try combineConstants(temp, ty, op, consts.items);
        const bytes = try func.module.ctx.alloc.alloc(u8, combined.len);
        @memcpy(bytes, combined);
        root.op = .const_int;
        root.operands = &.{};
        root.flags = .{};
        root.extra = .{ .int_const = bytes };
        return true;
    }

    var const_value: ?*Value = null;
    if (consts.items.len == 1) {
        const candidate = consts.items[0];
        const bytes = constBytes(candidate) orelse return false;
        if (!(leaves.items.len > 0 and isIdentity(ty, op, bytes))) {
            const_value = candidate;
        }
    } else if (consts.items.len > 1) {
        const combined = try combineConstants(temp, ty, op, consts.items);
        if (!(leaves.items.len > 0 and isIdentity(ty, op, combined))) {
            const bytes = try func.module.ctx.alloc.alloc(u8, combined.len);
            @memcpy(bytes, combined);
            const constant = try func.newValue(.const_int, ty, &.{}, .{}, .{ .int_const = bytes });
            edit.insertBefore(block, root, constant);
            const_value = constant;
        }
    }

    if (leaves.items.len == 1 and const_value == null) return false;

    if (leaves.items.len > 1) {
        for (leaves.items) |leaf| _ = valueRank(leaf, ranks);
        std.mem.sort(*Value, leaves.items, RankContext{ .ranks = ranks }, RankContext.lessThan);
    }

    if (const_value) |constant| {
        if (matchesWithConst(root, leaves.items, constant, op, ty)) return false;
    } else if (leaves.items.len >= 2 and matchesLeafTree(root, leaves.items, 0, leaves.items.len, op, ty)) {
        return false;
    }

    const built = func.values.items.len;
    const replacement = try buildTree(func, block, root, op, ty, leaves.items, const_value);
    for (func.values.items[built..]) |node| try index.add(node);
    try index.replace(func, root, replacement);
    return true;
}

fn constBytes(v: *const Value) ?[]const u8 {
    return switch (v.extra) {
        .int_const => |bytes| bytes,
        else => null,
    };
}

fn combineConstants(
    temp: std.mem.Allocator,
    ty: *const Type,
    op: ir.Op,
    consts: []const *Value,
) ![]u8 {
    const size: usize = ty.sizeBytes();
    const acc = try temp.alloc(u8, size);
    const first = constBytes(consts[0]).?;
    @memcpy(acc, first);

    if (op == .mul) {
        const scratch = try temp.alloc(u8, size);
        for (consts[1..]) |constant| {
            const bytes = constBytes(constant).?;
            @memset(scratch, 0);
            mulModBytes(scratch, acc, bytes);
            @memcpy(acc, scratch);
        }
    } else {
        for (consts[1..]) |constant| {
            const bytes = constBytes(constant).?;
            switch (op) {
                .add => addModBytes(acc, bytes),
                .and_ => {
                    for (acc, bytes) |*dst, src| dst.* &= src;
                },
                .or_ => {
                    for (acc, bytes) |*dst, src| dst.* |= src;
                },
                .xor => {
                    for (acc, bytes) |*dst, src| dst.* ^= src;
                },
                else => unreachable,
            }
        }
    }

    ir.maskIntConstBytes(ty, acc);
    return acc;
}

fn addModBytes(dst: []u8, src: []const u8) void {
    var carry: u16 = 0;
    for (dst, src) |*byte, other| {
        const sum: u16 = @as(u16, byte.*) + @as(u16, other) + carry;
        byte.* = @truncate(sum);
        carry = sum >> 8;
    }
}

fn mulModBytes(dst: []u8, a: []const u8, b: []const u8) void {
    for (a, 0..) |lhs, i| {
        var carry: u32 = 0;
        var j: usize = 0;
        while (j < b.len and i + j < dst.len) : (j += 1) {
            const cur: u32 = @as(u32, dst[i + j]) + @as(u32, lhs) * @as(u32, b[j]) + carry;
            dst[i + j] = @truncate(cur);
            carry = cur >> 8;
        }
        var k = i + j;
        while (carry != 0 and k < dst.len) : (k += 1) {
            const cur: u32 = @as(u32, dst[k]) + carry;
            dst[k] = @truncate(cur);
            carry = cur >> 8;
        }
    }
}

fn isIdentity(ty: *const Type, op: ir.Op, bytes: []const u8) bool {
    return switch (op) {
        .add, .or_, .xor => allZero(bytes),
        .mul => isOne(bytes),
        .and_ => allOnes(ty, bytes),
        else => false,
    };
}

fn allZero(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (byte != 0) return false;
    }
    return true;
}

fn isOne(bytes: []const u8) bool {
    if (bytes.len == 0) return false;
    if (bytes[0] != 1) return false;
    for (bytes[1..]) |byte| {
        if (byte != 0) return false;
    }
    return true;
}

fn allOnes(ty: *const Type, bytes: []const u8) bool {
    if (bytes.len == 0) return false;
    for (bytes[0 .. bytes.len - 1]) |byte| {
        if (byte != 0xff) return false;
    }
    const used = ty.bits % 8;
    const expected: u8 = if (used == 0) 0xff else (@as(u8, 1) << @intCast(used)) - 1;
    return bytes[bytes.len - 1] == expected;
}

fn valueRank(v: *Value, ranks: []u32) u32 {
    if (v.id < ranks.len) {
        if (ranks[v.id] != std.math.maxInt(u32)) return ranks[v.id];
        ranks[v.id] = 0;
    }

    var rank: u32 = 0;
    switch (v.op) {
        .param, .const_int, .const_float, .const_null => {},
        else => {
            for (v.operands) |operand| {
                const child_rank = valueRank(operand, ranks);
                if (child_rank + 1 > rank) rank = child_rank + 1;
            }
        },
    }

    if (v.id < ranks.len) ranks[v.id] = rank;
    return rank;
}

fn rankAt(ranks: []const u32, v: *const Value) u32 {
    const id: usize = @intCast(v.id);
    if (id >= ranks.len) return 0;
    if (ranks[id] == std.math.maxInt(u32)) return 0;
    return ranks[id];
}

fn matchesLeafTree(
    node: *Value,
    leaves: []const *Value,
    lo: usize,
    hi: usize,
    op: ir.Op,
    ty: *const Type,
) bool {
    if (hi - lo == 1) return node == leaves[lo];
    if (!sameNode(node, op, ty)) return false;
    const mid = lo + (hi - lo) / 2;
    if (!matchesLeafTree(node.operands[0], leaves, lo, mid, op, ty)) return false;
    return matchesLeafTree(node.operands[1], leaves, mid, hi, op, ty);
}

fn matchesWithConst(
    root: *Value,
    leaves: []const *Value,
    constant: *Value,
    op: ir.Op,
    ty: *const Type,
) bool {
    if (leaves.len == 0) return false;
    if (!sameNode(root, op, ty)) return false;
    if (root.operands[1] != constant) return false;
    if (leaves.len == 1) return root.operands[0] == leaves[0];
    return matchesLeafTree(root.operands[0], leaves, 0, leaves.len, op, ty);
}

fn sameNode(v: *const Value, op: ir.Op, ty: *const Type) bool {
    if (!isAssocNode(v)) return false;
    if (v.op != op) return false;
    if (v.ty != ty) return false;
    return true;
}

fn buildTree(
    func: *ir.Function,
    block: *Block,
    before: *Value,
    op: ir.Op,
    ty: *const Type,
    leaves: []const *Value,
    constant: ?*Value,
) !*Value {
    if (constant) |const_value| {
        if (leaves.len == 0) return const_value;
        const left = try buildLeafTree(func, block, before, op, ty, leaves, 0, leaves.len);
        return try emitNode(func, block, before, op, ty, left, const_value);
    }
    return try buildLeafTree(func, block, before, op, ty, leaves, 0, leaves.len);
}

fn buildLeafTree(
    func: *ir.Function,
    block: *Block,
    before: *Value,
    op: ir.Op,
    ty: *const Type,
    leaves: []const *Value,
    lo: usize,
    hi: usize,
) !*Value {
    if (hi - lo == 1) return leaves[lo];
    const mid = lo + (hi - lo) / 2;
    const lhs = try buildLeafTree(func, block, before, op, ty, leaves, lo, mid);
    const rhs = try buildLeafTree(func, block, before, op, ty, leaves, mid, hi);
    return try emitNode(func, block, before, op, ty, lhs, rhs);
}

fn emitNode(
    func: *ir.Function,
    block: *Block,
    before: *Value,
    op: ir.Op,
    ty: *const Type,
    lhs: *Value,
    rhs: *Value,
) !*Value {
    const value = try func.newValue(op, ty, &.{ lhs, rhs }, .{}, .none);
    value.source_loc = before.source_loc;
    edit.insertBefore(block, before, value);
    return value;
}
