const std = @import("std");
const ir = @import("mod.zig");
const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;
const verifier = @import("verifier.zig");
const DefInfo = verifier.DefInfo;
const Error = verifier.Error;

pub fn verifyDominance(gpa: std.mem.Allocator, func: *Function, entry: *Block) Error!void {
    const blocks = func.blocks.items;
    const n = blocks.len;
    if (n == 0) return error.MissingEntry;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const reachable = try alloc.alloc(bool, n);
    @memset(reachable, false);

    const dom = try alloc.alloc(bool, n * n);
    @memset(dom, false);

    var work = std.ArrayList(*Block).empty;
    try work.append(alloc, entry);
    while (work.pop()) |b| {
        const bi = blockIndex(blocks, b) orelse return error.InvalidEdge;
        if (reachable[bi]) continue;
        reachable[bi] = true;
        var it = successors(b);
        while (it.next()) |succ| {
            if (!reachable[blockIndex(blocks, succ) orelse return error.InvalidEdge]) {
                try work.append(alloc, succ);
            }
        }
    }

    const entry_idx = blockIndex(blocks, entry) orelse return error.MissingEntry;
    for (blocks, 0..) |b, i| {
        _ = b;
        if (!reachable[i]) continue;
        for (0..n) |j| dom[i * n + j] = true;
        dom[i * n + i] = true;
    }
    for (0..n) |j| dom[entry_idx * n + j] = j == entry_idx;

    const new_dom = try alloc.alloc(bool, n);
    var changed = true;
    while (changed) {
        changed = false;
        for (blocks, 0..) |b, i| {
            if (!reachable[i] or i == entry_idx) continue;
            var has_pred = false;
            @memset(new_dom, true);
            for (b.preds.items) |pred| {
                const pi = blockIndex(blocks, pred.block) orelse return error.InvalidEdge;
                if (!reachable[pi]) continue;
                has_pred = true;
                for (0..n) |j| new_dom[j] = new_dom[j] and dom[pi * n + j];
            }
            if (!has_pred) continue;
            new_dom[i] = true;
            for (0..n) |j| {
                if (dom[i * n + j] != new_dom[j]) {
                    dom[i * n + j] = new_dom[j];
                    changed = true;
                }
            }
        }
    }

    var defs = std.AutoHashMap(*Value, DefInfo).init(alloc);
    for (blocks) |b| {
        for (b.params.items) |p| {
            try defs.put(p, .{ .block = b, .order = 0 });
        }
        var order: u32 = 1;
        var cur = b.first;
        while (cur) |v| : (cur = v.next) {
            try defs.put(v, .{ .block = b, .order = order });
            order += 1;
        }
    }

    for (blocks, 0..) |b, bi| {
        if (!reachable[bi]) continue;
        var use_order: u32 = 1;
        var cur = b.first;
        while (cur) |v| : (cur = v.next) {
            for (v.operands) |operand| {
                try checkDominated(operand, b, use_order, blocks, dom, n, &defs, reachable);
            }
            for (v.frame_state) |operand| {
                try checkDominated(operand, b, use_order, blocks, dom, n, &defs, reachable);
            }
            if (v.isTerminator()) {
                switch (v.extra) {
                    .br => |e| try checkEdgeArgs(e, b, blocks, dom, n, &defs, reachable),
                    .brif => |info| {
                        try checkEdgeArgs(info.then_edge, b, blocks, dom, n, &defs, reachable);
                        try checkEdgeArgs(info.else_edge, b, blocks, dom, n, &defs, reachable);
                    },
                    else => {},
                }
            }
            use_order += 1;
        }
    }
}

pub fn checkEdgeArgs(
    edge: ir.Edge,
    use_block: *Block,
    blocks: []*Block,
    dom: []bool,
    n: usize,
    defs: *std.AutoHashMap(*Value, DefInfo),
    reachable: []bool,
) Error!void {
    for (edge.args) |maybe| {
        const arg = maybe orelse return error.MissingEdgeArg;
        const info = defs.get(arg) orelse continue;
        if (info.block == null) continue;
        try checkDefDominated(info, use_block, std.math.maxInt(u32), blocks, dom, n, reachable);
    }
}

pub fn checkDominated(
    operand: *Value,
    use_block: *Block,
    use_order: u32,
    blocks: []*Block,
    dom: []bool,
    n: usize,
    defs: *std.AutoHashMap(*Value, DefInfo),
    reachable: []bool,
) Error!void {
    const info = defs.get(operand) orelse return;
    if (info.block == null) return;
    try checkDefDominated(info, use_block, use_order, blocks, dom, n, reachable);
}

pub fn checkDefDominated(
    info: DefInfo,
    use_block: *Block,
    use_order: u32,
    blocks: []*Block,
    dom: []bool,
    n: usize,
    reachable: []bool,
) Error!void {
    const def_block = info.block.?;
    const di = blockIndex(blocks, def_block) orelse return error.InvalidEdge;
    const ui = blockIndex(blocks, use_block) orelse return error.InvalidEdge;
    if (!reachable[ui]) return;
    if (!dom[ui * n + di]) return error.UseNotDominated;
    if (di == ui and info.order >= use_order) return error.UseNotDominated;
}

pub fn blockIndex(blocks: []*Block, b: *Block) ?usize {
    for (blocks, 0..) |candidate, i| {
        if (candidate == b) return i;
    }
    return null;
}

pub const SuccessorIter = struct {
    block: *Block,
    index: u8 = 0,
    current: ?*Block = null,

    fn next(self: *SuccessorIter) ?*Block {
        while (self.index < 2) {
            const i = self.index;
            self.index += 1;
            const term = self.block.last orelse return null;
            switch (term.extra) {
                .br => |e| if (i == 0) return e.block,
                .brif => |info| return if (i == 0) info.then_edge.block else info.else_edge.block,
                else => return null,
            }
        }
        return null;
    }
};

pub fn successors(block: *Block) SuccessorIter {
    return .{ .block = block };
}
