const std = @import("std");
const mir = @import("mir.zig");

pub fn computeUseCounts(arena: std.mem.Allocator, func: *const mir.Function) ![]u32 {
    const counts = try arena.alloc(u32, func.vregs.len);
    @memset(counts, 0);
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            addInstUses(counts, inst);
        }
    }
    return counts;
}

pub fn addEdgeUses(counts: []u32, edge: mir.Edge) void {
    for (edge.args) |arg| {
        if (arg < counts.len) counts[arg] += 1;
    }
}

pub fn addInstUses(counts: []u32, inst: mir.Inst) void {
    for (inst.operands) |operand| {
        if (operand < counts.len) counts[operand] += 1;
    }
    if (inst.addr_index) |index| {
        if (index < counts.len) counts[index] += 1;
    }
    switch (inst.extra) {
        .call => |target| switch (target) {
            .indirect => |callee| if (callee < counts.len) {
                counts[callee] += 1;
            },
            .symbol => {},
        },
        .edge => |edge| addEdgeUses(counts, edge),
        .brif => |info| {
            addEdgeUses(counts, info.then_edge);
            addEdgeUses(counts, info.else_edge);
        },
        else => {},
    }
}
