const std = @import("std");
const mir = @import("../../mir/mod.zig");

pub fn sameType(a: mir.MirType, b: mir.MirType) bool {
    return a.kind == b.kind and a.bits == b.bits and a.lanes == b.lanes and a.elem_kind == b.elem_kind;
}

pub fn shareable(inst: *const mir.Inst, dst: mir.MirType, operand: mir.MirType) bool {
    return switch (inst.op) {
        .sext, .zext, .trunc => !isFpr(dst) and !isFpr(operand),
        .bitcast => (!isFpr(dst) and !isFpr(operand)) or sameVectorBytes(dst, operand),
        // NOTE: two operand vector lowerings order their moves so the result may be either input.
        .vector_op => sameType(dst, operand) or (inst.operands.len == 2 and sameVectorBytes(dst, operand)),
        else => sameType(dst, operand),
    };
}

// NOTE: such a cast only renames the lanes, so the register already holds the result.
fn sameVectorBytes(a: mir.MirType, b: mir.MirType) bool {
    return a.isVector() and b.isVector() and @as(u32, a.bits) * a.lanes == @as(u32, b.bits) * b.lanes;
}

fn isFpr(ty: mir.MirType) bool {
    return ty.isFloat() or ty.isVector();
}

pub fn isCopyOp(op: mir.Op) bool {
    return op == .mov or op == .freeze;
}

pub fn copiedSource(vregs: []const mir.VRegInfo, inst: *const mir.Inst) ?mir.VReg {
    if (inst.operands.len != 1) return null;
    const dst = inst.dst orelse return null;
    const src = inst.operands[0];
    if (dst >= vregs.len or src >= vregs.len) return null;
    if (isCopyOp(inst.op)) return if (sameType(vregs[dst].ty, vregs[src].ty)) src else null;
    return if (inst.op == .bitcast and sameVectorBytes(vregs[dst].ty, vregs[src].ty)) src else null;
}

fn instUsesVreg(inst: *const mir.Inst, vreg: mir.VReg) bool {
    for (inst.operands) |operand| {
        if (operand == vreg) return true;
    }

    if (inst.addr_index) |index| {
        if (index == vreg) return true;
    }

    return switch (inst.extra) {
        .call => |target| switch (target) {
            .indirect => |callee| callee == vreg,
            .symbol => false,
        },
        else => false,
    };
}

pub fn aliasSafe(inst: *const mir.Inst, vreg: mir.VReg) bool {
    if (!instUsesVreg(inst, vreg)) return true;

    if (inst.ty.isWide()) {
        return switch (inst.op) {
            .mov, .freeze => inst.operands.len == 1 and inst.operands[0] == vreg,
            // NOTE: only lowerings that read every input before the result can overwrite it are listed.
            .bitcast, .add, .sub, .and_, .or_, .xor, .fadd, .fsub, .fmul, .fdiv, .vector_op => inst.ty.isVector(),
            else => false,
        };
    }

    return switch (inst.op) {
        .mov, .freeze, .sext, .zext, .trunc, .bitcast, .fneg, .fabs => inst.operands.len == 1 and inst.operands[0] == vreg,
        .add, .mul, .and_, .or_, .xor, .fadd, .fmul, .add_ovf, .smul_ovf => {
            if (inst.operands.len >= 1 and inst.operands[0] == vreg) return true;
            return inst.operands.len >= 2 and inst.operands[1] == vreg;
        },
        .sub, .sub_ovf, .shl, .lshr, .ashr, .popcount, .ctz, .clz, .byteswap, .rotl, .fsub, .fdiv, .ptradd => {
            return inst.operands.len >= 1 and inst.operands[0] == vreg;
        },
        .umul_ovf, .udiv, .sdiv, .urem, .srem, .udiv_safe, .sdiv_safe, .urem_safe, .srem_safe => true,
        .icmp, .fcmp, .load, .call => true,
        .select => inst.operands.len == 3 and inst.operands[2] == vreg,
        else => false,
    };
}

// NOTE: such an operand may not share a register with the result, even when it dies here.
pub fn clashesWithDst(vregs: []const mir.VRegInfo, inst: *const mir.Inst, operand: mir.VReg) bool {
    const dst = inst.dst orelse return false;
    if (dst >= vregs.len or operand >= vregs.len or operand == dst) return false;
    if (copiedSource(vregs, inst)) |src| {
        if (src == operand) return false;
    }

    const dst_ty = vregs[dst].ty;
    const operand_ty = vregs[operand].ty;
    for (inst.operands) |candidate| {
        if (candidate != operand) continue;
        if (!shareable(inst, dst_ty, operand_ty) or !aliasSafe(inst, operand)) return true;
    }

    const is_index = if (inst.addr_index) |index| index == operand else false;
    const is_callee = switch (inst.extra) {
        .call => |target| switch (target) {
            .indirect => |callee| callee == operand,
            .symbol => false,
        },
        else => false,
    };
    if (!is_index and !is_callee) return false;

    return !sameType(dst_ty, operand_ty) or !aliasSafe(inst, operand);
}

pub fn isRematOp(op: mir.Op) bool {
    return switch (op) {
        .const_int, .const_float, .const_null, .global_addr => true,
        else => false,
    };
}
