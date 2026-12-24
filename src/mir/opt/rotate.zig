const std = @import("std");
const mir = @import("../mod.zig");

const DefRef = struct {
    block: usize,
    index: usize,
};

fn collectDefs(
    arena: std.mem.Allocator,
    vcount: usize,
    lists: []const std.ArrayList(mir.Inst),
) ![]?DefRef {
    const defs = try arena.alloc(?DefRef, vcount);
    @memset(defs, null);
    for (lists, 0..) |list, block_index| {
        for (list.items, 0..) |inst, inst_index| {
            const dst = inst.dst orelse continue;
            if (dst >= vcount) continue;
            defs[dst] = .{
                .block = block_index,
                .index = inst_index,
            };
        }
    }
    return defs;
}

fn shiftDef(
    lists: []const std.ArrayList(mir.Inst),
    func: *const mir.Function,
    defs: []const ?DefRef,
    vreg: mir.VReg,
    bits: u16,
) ?mir.Inst {
    if (vreg >= defs.len) return null;
    const ref = defs[vreg] orelse return null;
    if (ref.block >= lists.len) return null;
    const insts = lists[ref.block].items;
    if (ref.index >= insts.len) return null;
    const inst = insts[ref.index];
    if (inst.op != .shl and inst.op != .lshr) return null;
    if (inst.operands.len != 1 or inst.imm_operand != .rhs) return null;
    if (inst.ty.kind != .int or inst.ty.bits != bits) return null;
    if (inst.imm == 0 or inst.imm >= bits) return null;
    const source = inst.operands[0];
    if (source >= func.vregs.len) return null;
    const source_ty = func.vregs[source].ty;
    if (source_ty.kind != .int or source_ty.bits != bits) return null;
    return inst;
}

fn rotateAmount(first: mir.Inst, second: mir.Inst, bits: u64) ?struct {
    source: mir.VReg,
    amount: u64,
} {
    if (first.operands[0] != second.operands[0]) return null;
    if (first.imm + second.imm != bits) return null;
    if (first.op == .shl and second.op == .lshr) {
        return .{ .source = first.operands[0], .amount = first.imm };
    }
    if (first.op == .lshr and second.op == .shl) {
        return .{ .source = first.operands[0], .amount = second.imm };
    }
    return null;
}

pub fn simplifyRotates(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    lists: []std.ArrayList(mir.Inst),
) !bool {
    const defs = try collectDefs(arena, func.vregs.len, lists);
    var changed = false;

    for (lists) |*list| {
        for (list.items) |*inst| {
            if (inst.op != .or_ or inst.operands.len != 2) continue;
            if (inst.ty.kind != .int) continue;
            const bits = inst.ty.bits;
            if (bits != 32 and bits != 64) continue;

            const first = shiftDef(lists, func, defs, inst.operands[0], bits) orelse continue;
            const second = shiftDef(lists, func, defs, inst.operands[1], bits) orelse continue;
            const rotation = rotateAmount(first, second, bits) orelse continue;

            const operands = try arena.alloc(mir.VReg, 1);
            operands[0] = rotation.source;
            inst.op = .rotl;
            inst.operands = operands;
            inst.imm = rotation.amount;
            inst.imm_operand = .rhs;
            inst.extra = .none;
            changed = true;
        }
    }
    return changed;
}
