const std = @import("std");
const mir = @import("../../mir/mod.zig");
const mir_analysis = @import("../../mir/analysis.zig");

pub const DefKind = enum {
    none,
    function_param,
    block_param,
    inst,
    dead,
};

pub const DefRef = struct {
    kind: DefKind = .none,
    block: u32 = 0,
    index: u32 = 0,
};

pub const SsaInfo = struct {
    ignored: []bool,
    defs: []DefRef,
    use_count: []u32,
};

fn collectIgnored(arena: std.mem.Allocator, func: *const mir.Function) ![]bool {
    const vcount = func.vregs.len;
    const skip = try arena.alloc(bool, vcount);
    @memset(skip, false);
    const counts = try arena.alloc(u32, vcount);
    @memset(counts, 0);
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            mir_analysis.addInstUses(counts, inst);
        }
    }
    for (func.blocks) |block| {
        for (block.insts, 0..) |inst, index| {
            if (inst.op != .icmp) continue;
            const dst = inst.dst orelse continue;
            if (dst >= vcount) continue;
            if (func.vregs[dst].param != .none) continue;
            if (counts[dst] != 1) continue;
            if (index + 1 >= block.insts.len) continue;
            const next = block.insts[index + 1];
            if (next.op != .brif) continue;
            if (next.operands.len == 0 or next.operands[0] != dst) continue;
            skip[dst] = true;
        }
    }
    return skip;
}

fn validateEdges(edge: mir.Edge, block_count: usize, func: *const mir.Function) bool {
    if (edge.target >= block_count) return false;
    const target = &func.blocks[edge.target];
    if (edge.args.len != target.params.len) return false;
    for (edge.args) |arg| {
        if (arg >= func.vregs.len) return false;
    }
    return true;
}

fn validateInstructionEdges(inst: mir.Inst, block_count: usize, func: *const mir.Function) bool {
    return switch (inst.extra) {
        .edge => |edge| validateEdges(edge, block_count, func),
        .brif => |info| validateEdges(info.then_edge, block_count, func) and
            validateEdges(info.else_edge, block_count, func),
        else => true,
    };
}

fn countParamUses(uses: []const mir.VReg, vcount: usize, use_count: []u32) bool {
    for (uses) |vreg| {
        if (vreg >= vcount) return false;
        use_count[vreg] += 1;
    }
    return true;
}

fn countEdgeUses(edge: mir.Edge, vcount: usize, use_count: []u32) bool {
    return countParamUses(edge.args, vcount, use_count);
}

fn countInstUses(inst: mir.Inst, vcount: usize, use_count: []u32) bool {
    if (!countParamUses(inst.operands, vcount, use_count)) return false;
    if (inst.addr_index) |index| {
        if (index >= vcount) return false;
        use_count[index] += 1;
    }
    return switch (inst.extra) {
        .call => |target| switch (target) {
            .indirect => |callee| blk: {
                if (callee >= vcount) break :blk false;
                use_count[callee] += 1;
                break :blk true;
            },
            .symbol => true,
        },
        .edge => |edge| countEdgeUses(edge, vcount, use_count),
        .brif => |info| countEdgeUses(info.then_edge, vcount, use_count) and
            countEdgeUses(info.else_edge, vcount, use_count),
        else => true,
    };
}

pub fn verifySsa(arena: std.mem.Allocator, func: *const mir.Function) !?SsaInfo {
    const vcount = func.vregs.len;
    const block_count = func.blocks.len;
    if (block_count == 0 or func.entry >= block_count) return null;

    const ignored = try collectIgnored(arena, func);
    const defs = try arena.alloc(DefRef, vcount);
    for (defs) |*def| def.* = .{};
    const use_count = try arena.alloc(u32, vcount);
    @memset(use_count, 0);

    for (func.params) |param| {
        if (param >= vcount) return null;
        if (defs[param].kind != .none) return null;
        defs[param] = .{ .kind = .function_param };
    }
    for (func.blocks, 0..) |block, block_index| {
        if (block.insts.len == 0) return null;
        if (!block.insts[block.insts.len - 1].op.isTerminator()) return null;
        for (block.params) |param| {
            if (param >= vcount) return null;
            if (defs[param].kind != .none) return null;
            defs[param] = .{ .kind = .block_param, .block = @intCast(block_index) };
        }
    }

    for (func.blocks, 0..) |block, block_index| {
        for (block.insts, 0..) |inst, inst_index| {
            if (!validateInstructionEdges(inst, block_count, func)) return null;
            if (inst.dst) |dst| {
                if (dst >= vcount) return null;
                if (func.vregs[dst].ty.isVoid()) return null;
                if (defs[dst].kind != .none) return null;
                defs[dst] = .{
                    .kind = .inst,
                    .block = @intCast(block_index),
                    .index = @intCast(inst_index),
                };
            }
            if (!countInstUses(inst, vcount, use_count)) return null;
        }
    }

    for (func.vregs, 0..) |info, index| {
        if (info.ty.isVoid()) {
            if (defs[index].kind != .none) return null;
            defs[index].kind = .dead;
            continue;
        }
        if (defs[index].kind == .none) {
            if (use_count[index] > 0) return null;
            defs[index].kind = .dead;
        }
    }

    return .{
        .ignored = ignored,
        .defs = defs,
        .use_count = use_count,
    };
}
