const std = @import("std");
const mir = @import("mod.zig");

// NOTE: a `switch` reaches the backends as a search tree of compares and branches. The tree stays in the
// MIR, so liveness and register allocation see every path, and only emission replaces it with a table.
pub const Table = struct {
    selector: mir.VReg,
    bits: u16,
    low: u64,
    // NOTE: one index into `leaves` for each selector value from `low` up.
    entries: []const u32,
    // NOTE: the edges leaving the tree. The first is taken for values outside `entries`.
    leaves: []const mir.Edge,
};

pub const Plan = struct {
    // NOTE: indexed by the block that roots a tree.
    tables: []const ?Table,
    // NOTE: blocks only a table's root can reach, which need no code.
    skipped: []const bool,
};

// NOTE: below this many distinct cases a search tree is about as fast.
const min_cases = 8;
const max_entries = 1024;
const max_entries_per_case = 4;

const Node = struct {
    selector: mir.VReg,
    pred: mir.CmpPred,
    constant: u64,
    info: mir.BrIfInfo,

    fn taken(self: Node, value: u64) mir.Edge {
        const holds = switch (self.pred) {
            .eq => value == self.constant,
            .ne => value != self.constant,
            .ult => value < self.constant,
            .ule => value <= self.constant,
            .ugt => value > self.constant,
            .uge => value >= self.constant,
            else => unreachable,
        };
        return if (holds) self.info.then_edge else self.info.else_edge;
    }
};

const Analysis = struct {
    arena: std.mem.Allocator,
    func: *const mir.Function,
    use_counts: []const u32,
    constants: []const ?u64,
    preds: []const u32,

    // NOTE: the compare and branch ending a block, when the pair can be evaluated ahead of time.
    fn node(self: *const Analysis, block_index: u32) ?Node {
        const insts = self.func.blocks[block_index].insts;
        if (insts.len < 2) return null;
        const branch = insts[insts.len - 1];
        const compare = insts[insts.len - 2];
        if (branch.op != .brif or branch.extra != .brif) return null;
        if (compare.op != .icmp or compare.extra != .cmp) return null;
        const condition = compare.dst orelse return null;
        if (branch.operands.len != 1 or branch.operands[0] != condition) return null;
        if (self.use_counts[condition] != 1) return null;
        switch (compare.extra.cmp) {
            .eq, .ne, .ult, .ule, .ugt, .uge => {},
            else => return null,
        }

        const selector = compare.operands[0];
        const ty = self.func.vregs[selector].ty;
        if (ty.kind != .int or ty.isVector() or (ty.bits > 32 and ty.bits != 64)) return null;
        const constant = if (compare.imm_operand == .rhs)
            compare.imm
        else
            self.constants[compare.operands[1]] orelse return null;

        return .{
            .selector = selector,
            .pred = compare.extra.cmp,
            .constant = constant & mask(ty.bits),
            .info = branch.extra.brif,
        };
    }

    // NOTE: a node reached only from its parent, holding nothing that code elsewhere could need.
    fn interior(self: *const Analysis, block_index: u32, selector: mir.VReg) ?Node {
        if (self.preds[block_index] != 1 or block_index == self.func.entry) return null;
        const block = self.func.blocks[block_index];
        if (block.params.len != 0) return null;
        const found = self.node(block_index) orelse return null;
        if (found.selector != selector) return null;

        for (block.insts[0 .. block.insts.len - 2]) |inst| {
            if (inst.op != .const_int or inst.dst == null) return null;
        }
        return found;
    }

    // NOTE: a skipped block's constants are never materialized, so only the tree's compares may use them.
    fn constantsStayInside(self: *const Analysis, root_index: u32, tree: []const u32) !bool {
        var uses: std.AutoHashMapUnmanaged(mir.VReg, u32) = .empty;
        for (tree) |block_index| {
            for (self.func.blocks[block_index].insts) |inst| {
                if (inst.op != .const_int) continue;
                try uses.put(self.arena, inst.dst.?, 0);
            }
        }
        for (0..tree.len + 1) |index| {
            const block_index = if (index == tree.len) root_index else tree[index];
            const insts = self.func.blocks[block_index].insts;
            const compare = insts[insts.len - 2];
            if (compare.imm_operand == .rhs) continue;
            if (uses.getPtr(compare.operands[1])) |count| count.* += 1;
        }
        var counted = uses.iterator();
        while (counted.next()) |entry| {
            if (self.use_counts[entry.key_ptr.*] != entry.value_ptr.*) return false;
        }
        return true;
    }

    fn table(self: *const Analysis, root_index: u32, skipped: []bool) !?Table {
        const root = self.node(root_index) orelse return null;

        var tree: std.AutoArrayHashMapUnmanaged(u32, Node) = .empty;
        var pending: std.ArrayList(Node) = .empty;
        try pending.append(self.arena, root);
        var low: u64 = std.math.maxInt(u64);
        var high: u64 = 0;
        var cases: usize = 0;
        while (pending.pop()) |current| {
            low = @min(low, current.constant);
            high = @max(high, current.constant);
            if (current.pred == .eq or current.pred == .ne) cases += 1;
            for ([2]u32{ current.info.then_edge.target, current.info.else_edge.target }) |target| {
                const child = self.interior(target, root.selector) orelse continue;
                const entry = try tree.getOrPut(self.arena, target);
                if (entry.found_existing) return null;
                entry.value_ptr.* = child;
                try pending.append(self.arena, child);
            }
        }
        if (cases < min_cases) return null;
        if (!try self.constantsStayInside(root_index, tree.keys())) return null;
        if (high - low >= max_entries or high - low >= cases * max_entries_per_case) return null;

        const bits = self.func.vregs[root.selector].ty.bits;
        var leaves: std.ArrayList(mir.Edge) = .empty;
        const below = if (low > 0) walk(root, &tree, low - 1) else null;
        const above = if (high < mask(bits)) walk(root, &tree, high + 1) else null;
        const fallback = below orelse above orelse return null;
        if (below != null and above != null and !sameEdge(below.?, above.?)) return null;
        try leaves.append(self.arena, fallback);

        const entries = try self.arena.alloc(u32, @intCast(high - low + 1));
        for (entries, 0..) |*entry, offset| {
            const edge = walk(root, &tree, low + offset) orelse return null;
            entry.* = for (leaves.items, 0..) |leaf, index| {
                if (sameEdge(leaf, edge)) break @intCast(index);
            } else blk: {
                try leaves.append(self.arena, edge);
                break :blk @intCast(leaves.items.len - 1);
            };
        }

        for (tree.keys()) |block_index| skipped[block_index] = true;
        return .{
            .selector = root.selector,
            .bits = bits,
            .low = low,
            .entries = entries,
            .leaves = leaves.items,
        };
    }
};

fn walk(root: Node, tree: *const std.AutoArrayHashMapUnmanaged(u32, Node), value: u64) ?mir.Edge {
    var current = root;
    for (0..tree.count() + 1) |_| {
        const edge = current.taken(value);
        current = tree.get(edge.target) orelse return edge;
    }
    return null;
}

fn sameEdge(a: mir.Edge, b: mir.Edge) bool {
    return a.target == b.target and std.mem.eql(mir.VReg, a.args, b.args);
}

fn mask(bits: u16) u64 {
    return if (bits >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(bits)) - 1;
}

// NOTE: `kept` is a block that must be emitted whatever it compares, such as the one holding the prologue.
pub fn plan(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    use_counts: []const u32,
    kept: ?u32,
) !Plan {
    const tables = try arena.alloc(?Table, func.blocks.len);
    @memset(tables, null);
    const skipped = try arena.alloc(bool, func.blocks.len);
    @memset(skipped, false);

    const constants = try arena.alloc(?u64, func.vregs.len);
    @memset(constants, null);
    const preds = try arena.alloc(u32, func.blocks.len);
    @memset(preds, 0);
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            const dst = inst.dst orelse continue;
            if (inst.op == .const_int) constants[dst] = inst.imm;
        }
        if (block.insts.len == 0) continue;
        switch (block.insts[block.insts.len - 1].extra) {
            .edge => |edge| preds[edge.target] += 1,
            .brif => |info| {
                preds[info.then_edge.target] += 1;
                preds[info.else_edge.target] += 1;
            },
            else => {},
        }
    }

    const analysis = Analysis{
        .arena = arena,
        .func = func,
        .use_counts = use_counts,
        .constants = constants,
        .preds = preds,
    };
    // NOTE: legalization places a tree's root before its children, so roots are met first.
    for (0..func.blocks.len) |index| {
        const block_index: u32 = @intCast(index);
        if (skipped[block_index]) continue;
        const found = try analysis.table(block_index, skipped) orelse continue;
        tables[block_index] = found;
    }
    if (kept) |block| {
        if (skipped[block]) {
            @memset(tables, null);
            @memset(skipped, false);
        }
    }
    return .{ .tables = tables, .skipped = skipped };
}
