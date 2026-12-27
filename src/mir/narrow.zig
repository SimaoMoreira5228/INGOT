const mir = @import("mod.zig");

// NOTE: backends keep narrow values zero extended in registers, and some operations cannot undo that.
pub fn keepsZeroExtension(inst: mir.Inst) bool {
    if (inst.ty.bits >= 64) return false;
    return switch (inst.op) {
        .and_, .lshr, .udiv, .urem, .udiv_safe, .urem_safe => true,
        .or_, .xor => inst.imm_operand != .rhs or inst.imm >> @intCast(inst.ty.bits) == 0,
        else => false,
    };
}
