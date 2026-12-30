const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const encode = @import("x86_64_gen");
const mir_config = @import("config.zig");
const mir_memory = @import("memory.zig");
const memory_operand = @import("memory_operand.zig");

const Role = memory_operand.Role;

fn comparesWithZero(inst: mir.Inst) bool {
    if (inst.op != .icmp or inst.imm_operand != .rhs or inst.imm != 0) return false;
    return inst.extra.cmp == .eq or inst.extra.cmp == .ne;
}

// NOTE: the position of the instruction that defines `vreg`, with only cheap ones in between.
fn definitionBefore(insts: []const mir.Inst, index: usize, vreg: mir.VReg) ?usize {
    var position = index;
    while (position > 0) {
        position -= 1;
        if (insts[position].dst == vreg) return position;
        if (!insts[position].isCheapToRebuild()) return null;
    }
    return null;
}

fn writesRegisterOf(ctx: anytype, between: []const mir.Inst, inst: mir.Inst) !bool {
    for (between) |other| {
        const written = try ctx.locationOf(other.dst orelse continue);
        for (inst.operands) |operand| {
            if (std.meta.eql(written, try ctx.locationOf(operand))) return true;
        }
    }
    return false;
}

// NOTE: an `and` that only a compare with zero reads becomes `test`, which keeps no result.
pub fn plan(ctx: anytype, insts: []const mir.Inst, limit: usize, roles: []Role) !void {
    for (insts[0..limit], 0..) |compare, index| {
        if (!comparesWithZero(compare) or roles[index] != .normal) continue;
        const tested = compare.operands[0];
        if (ctx.use_counts[tested] != 1) continue;
        const position = definitionBefore(insts, index, tested) orelse continue;
        const mask = insts[position];
        if (mask.op != .and_ or roles[position] != .normal or mask.ty.isWide()) continue;
        if (try writesRegisterOf(ctx, insts[position + 1 .. index], mask)) continue;
        if (try ctx.locationOf(mask.operands[0]) == .slot) continue;
        if (mask.imm_operand != .rhs and try ctx.locationOf(mask.operands[1]) != .gpr) continue;
        if (mask.imm_operand == .rhs and mask.imm > std.math.maxInt(u32)) continue;

        roles[position] = .absorbed;
        roles[index] = .{ .tests = @intCast(position) };
    }
}

pub fn emit(ctx: anytype, compare: mir.Inst, mask: mir.Inst) !encode.Condition {
    const lhs = (try ctx.gprLocation(mask.operands[0])) orelse return error.MissingSlot;
    if (mask.imm_operand == .rhs) {
        try encode.encode_TEST32ri(ctx.enc, lhs, @bitCast(@as(u32, @truncate(mask.imm))));
    } else {
        const rhs = (try ctx.gprLocation(mask.operands[1])) orelse return error.MissingSlot;
        if (mask.ty.bits == 64) {
            try encode.encode_TEST64rr(ctx.enc, lhs, rhs);
        } else {
            try encode.encode_TEST32rr(ctx.enc, lhs, rhs);
        }
    }
    return if (compare.extra.cmp == .eq) .e else .ne;
}
