const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const mir_analysis = @import("../../../mir/analysis.zig");

// NOTE: names the symbol in each load and store of a directly addressed global, which then take it
// relative to `rip`, and drops the addresses nothing else reads.
pub fn fold(arena: std.mem.Allocator, func: *mir.Function) !void {
    const symbols = try arena.alloc(?[]const u8, func.vregs.len);
    @memset(symbols, null);

    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .global_addr or inst.extra != .symbol) continue;
            symbols[inst.dst orelse continue] = inst.extra.symbol;
        }
    }

    for (func.blocks) |block| {
        for (block.insts) |*inst| {
            if (inst.op != .load and inst.op != .store) continue;
            if (inst.addr_index != null) continue;

            const base = inst.baseOperand() orelse continue;
            const symbol = symbols[base] orelse continue;
            const value = if (inst.op == .load) inst.dst orelse continue else inst.storedValue();
            if (func.vregs[value].ty.isX87()) continue;

            inst.extra = .{ .symbol = symbol };
            inst.operands = inst.operands[1..];
        }
    }

    const uses = try mir_analysis.computeUseCounts(arena, func);
    for (func.blocks) |*block| {
        var kept: usize = 0;
        for (block.insts) |inst| {
            if (inst.op == .global_addr and inst.extra == .symbol and uses[inst.dst.?] == 0) continue;
            block.insts[kept] = inst;
            kept += 1;
        }
        block.insts = block.insts[0..kept];
    }
}
