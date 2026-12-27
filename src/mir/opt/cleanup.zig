const std = @import("std");
const mir = @import("../mod.zig");
const mir_analysis = @import("../analysis.zig");

fn isRemovablePure(op: mir.Op) bool {
    return switch (op) {
        .const_int,
        .const_null,
        .const_float,
        .mov,
        .freeze,
        .add,
        .sub,
        .mul,
        .and_,
        .or_,
        .xor,
        .shl,
        .lshr,
        .ashr,
        .popcount,
        .ctz,
        .clz,
        .byteswap,
        .rotl,
        .sext,
        .zext,
        .trunc,
        .bitcast,
        .icmp,
        .ptradd,
        .ref_derive,
        .splat,
        .extract,
        .insert,
        .shuffle,
        => true,
        else => false,
    };
}

fn countUses(
    arena: std.mem.Allocator,
    vcount: usize,
    lists: []const std.ArrayList(mir.Inst),
) ![]u32 {
    const counts = try arena.alloc(u32, vcount);
    @memset(counts, 0);
    for (lists) |list| {
        for (list.items) |inst| {
            mir_analysis.addInstUses(counts, inst);
        }
    }
    return counts;
}

fn sameMirType(a: mir.MirType, b: mir.MirType) bool {
    return a.kind == b.kind and a.bits == b.bits and a.lanes == b.lanes and a.elem_kind == b.elem_kind;
}

fn isAliasCopy(op: mir.Op) bool {
    return switch (op) {
        .mov, .freeze, .bitcast, .zext, .sext, .trunc => true,
        else => false,
    };
}

fn resolveAlias(alias: []const mir.VReg, vreg: mir.VReg) mir.VReg {
    var current = vreg;
    var steps: usize = 0;
    while (current < alias.len and alias[current] != current and steps < alias.len) : (steps += 1) {
        current = alias[current];
    }
    if (current >= alias.len) return vreg;
    return current;
}

fn rewriteEdgeAlias(edge: mir.Edge, alias: []const mir.VReg) void {
    const args = @constCast(edge.args);
    for (args) |*arg| {
        arg.* = resolveAlias(alias, arg.*);
    }
}

pub fn propagateAliases(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    lists: []std.ArrayList(mir.Inst),
) !void {
    const vcount = func.vregs.len;
    const alias = try arena.alloc(mir.VReg, vcount);
    for (alias, 0..) |*entry, i| {
        entry.* = @intCast(i);
    }

    for (lists) |list| {
        for (list.items) |inst| {
            if (!isAliasCopy(inst.op) or inst.operands.len != 1) continue;
            const dst = inst.dst orelse continue;
            const src = inst.operands[0];
            if (dst >= vcount or src >= vcount) continue;
            if (dst == src) continue;
            if (!sameMirType(func.vregs[dst].ty, func.vregs[src].ty)) continue;
            alias[dst] = src;
        }
    }
    for (0..vcount) |i| {
        alias[i] = resolveAlias(alias, @intCast(i));
    }

    for (lists) |*list| {
        for (list.items) |*inst| {
            const operands = @constCast(inst.operands);
            for (operands) |*operand| {
                operand.* = resolveAlias(alias, operand.*);
            }
            if (inst.addr_index) |index| {
                inst.addr_index = resolveAlias(alias, index);
            }
            switch (inst.extra) {
                .call => |target| switch (target) {
                    .indirect => |callee| {
                        inst.extra = .{ .call = .{ .indirect = resolveAlias(alias, callee) } };
                    },
                    .symbol => {},
                },
                .edge => |edge| rewriteEdgeAlias(edge, alias),
                .brif => |info| {
                    rewriteEdgeAlias(info.then_edge, alias);
                    rewriteEdgeAlias(info.else_edge, alias);
                },
                else => {},
            }
        }
    }
}

pub fn eliminateDead(
    arena: std.mem.Allocator,
    vcount: usize,
    lists: []std.ArrayList(mir.Inst),
) !void {
    while (true) {
        const counts = try countUses(arena, vcount, lists);
        var removed_any = false;
        for (lists) |*list| {
            var write: usize = 0;
            for (list.items) |inst| {
                var keep = true;
                if (inst.dst) |dst| {
                    if (dst < vcount and counts[dst] == 0 and isRemovablePure(inst.op)) {
                        keep = false;
                    }
                }
                if (!keep) {
                    removed_any = true;
                    continue;
                }
                list.items[write] = inst;
                write += 1;
            }
            list.items = list.items[0..write];
        }
        if (!removed_any) return;
    }
}
