const std = @import("std");
const mir = @import("../../mir/mir.zig");
const encode = @import("encode.zig");
const mir_memory = @import("mir_memory.zig");
const mir_call = @import("mir_call.zig");
const mir_float = @import("mir_float.zig");

fn loadImmToReg(ctx: anytype, reg: encode.Reg, value: u64) !void {
    if (value == 0) {
        try ctx.enc.xorRR32(reg, reg);
    } else if (value <= std.math.maxInt(u32)) {
        try ctx.enc.movRI32(reg, @intCast(value));
    } else {
        try ctx.enc.movRI64(reg, value);
    }
}

fn loadImmToRax(ctx: anytype, value: u64) !void {
    try loadImmToReg(ctx, .rax, value);
}

fn emitAluImm(ctx: anytype, op: mir.Op, reg: encode.Reg, value: i32, bits: u16) !void {
    if (bits == 32) {
        switch (op) {
            .add => try ctx.enc.addRegImm32(reg, value),
            .sub => try ctx.enc.subRegImm32(reg, value),
            .and_ => try ctx.enc.andRegImm32(reg, value),
            .or_ => try ctx.enc.orRegImm32(reg, value),
            .xor => try ctx.enc.xorRegImm32(reg, value),
            else => return error.Unsupported,
        }
        return;
    }
    switch (op) {
        .add => try ctx.enc.addRegImm64(reg, value),
        .sub => try ctx.enc.subRegImm64(reg, value),
        .and_ => try ctx.enc.andRegImm64(reg, value),
        .or_ => try ctx.enc.orRegImm64(reg, value),
        .xor => try ctx.enc.xorRegImm64(reg, value),
        else => return error.Unsupported,
    }
}

fn emitShiftImm(ctx: anytype, op: mir.Op, reg: encode.Reg, amount: u8, bits: u16) !void {
    if (bits == 32) {
        switch (op) {
            .shl => try ctx.enc.shlImm32(reg, amount),
            .lshr => try ctx.enc.shrImm32(reg, amount),
            .ashr => try ctx.enc.sarImm32(reg, amount),
            else => return error.Unsupported,
        }
        return;
    }
    switch (op) {
        .shl => try ctx.enc.shlImm64(reg, amount),
        .lshr => try ctx.enc.shrImm64(reg, amount),
        .ashr => try ctx.enc.sarImm64(reg, amount),
        else => return error.Unsupported,
    }
}

fn emitRegBinOp(ctx: anytype, op: mir.Op, dst: encode.Reg, src: encode.Reg, bits: u16) !void {
    if (bits == 32) {
        switch (op) {
            .add => try ctx.enc.addRR32(dst, src),
            .sub => try ctx.enc.subRR32(dst, src),
            .mul => try ctx.enc.imulRR32(dst, src),
            .and_ => try ctx.enc.andRR32(dst, src),
            .or_ => try ctx.enc.orRR32(dst, src),
            .xor => try ctx.enc.xorRR32(dst, src),
            else => return error.Unsupported,
        }
        return;
    }
    switch (op) {
        .add => try ctx.enc.addRR64(dst, src),
        .sub => try ctx.enc.subRR64(dst, src),
        .mul => try ctx.enc.imulRR64(dst, src),
        .and_ => try ctx.enc.andRR64(dst, src),
        .or_ => try ctx.enc.orRR64(dst, src),
        .xor => try ctx.enc.xorRR64(dst, src),
        else => return error.Unsupported,
    }
}

fn shiftAmount(value: u64) u8 {
    return @truncate(value);
}

fn imm32Of(value: u64) i32 {
    return @bitCast(@as(u32, @truncate(value)));
}

pub fn emitInst(ctx: anytype, inst: mir.Inst) !void {
    switch (inst.op) {
        .mov, .freeze => try emitMove(ctx, inst),
        .const_int, .const_null => try emitConstInt(ctx, inst),
        .const_float => try emitConstFloat(ctx, inst),
        .add,
        .sub,
        .mul,
        .udiv,
        .sdiv,
        .urem,
        .srem,
        .and_,
        .or_,
        .xor,
        .shl,
        .lshr,
        .ashr,
        .udiv_safe,
        .sdiv_safe,
        .urem_safe,
        .srem_safe,
        => try emitIntBinary(ctx, inst),
        .fadd, .fsub, .fmul, .fdiv => try mir_float.emitFloatBinary(ctx, inst),
        .fneg, .fabs => try mir_float.emitFloatUnary(ctx, inst),
        .icmp => try emitIcmp(ctx, inst),
        .fcmp => try mir_float.emitFcmp(ctx, inst),
        .sext, .zext, .trunc => try emitIntCast(ctx, inst),
        .bitcast => try emitBitcast(ctx, inst),
        .sitofp, .uitofp => try mir_float.emitIntToFloat(ctx, inst),
        .fptosi, .fptoui => try mir_float.emitFloatToInt(ctx, inst),
        .fpext, .fptrunc => try mir_float.emitFloatCast(ctx, inst),
        .select => try emitSelect(ctx, inst),
        .ptradd => try emitPtrAdd(ctx, inst),
        .alloca => try mir_memory.emitAlloca(ctx, inst),
        .load => try mir_memory.emitLoad(ctx, inst),
        .store => try mir_memory.emitStore(ctx, inst),
        .global_addr => try mir_memory.emitGlobalAddr(ctx, inst),
        .call => try mir_call.emitCall(ctx, inst),
        else => return error.Unsupported,
    }
}

fn emitMove(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    if (dst == src) return;
    if (inst.ty.isFloat()) {
        if (try ctx.xmmLocation(dst)) |xdst| {
            try ctx.loadFloat(src, xdst);
            return;
        }
        try ctx.loadFloat(src, 0);
        try ctx.storeXmm(dst, 0);
        return;
    }
    if (try ctx.gprLocation(dst)) |dreg| {
        try ctx.loadRaw(src, dreg);
        return;
    }
    try ctx.loadRaw(src, .rax);
    try ctx.storeRaw(dst, .rax);
}

fn emitConstInt(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    if (try ctx.gprLocation(dst)) |dreg| {
        try loadImmToReg(ctx, dreg, inst.imm);
        return;
    }
    try loadImmToRax(ctx, inst.imm);
    try ctx.storeRaw(dst, .rax);
}

fn emitConstFloat(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    try loadImmToRax(ctx, inst.imm);
    try ctx.storeRaw(dst, .rax);
}

fn emitIntBinary(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const bits = inst.ty.bits;
    const is32 = bits == 32;

    if (inst.imm_operand == .rhs) {
        const lhs_imm = inst.operands[0];
        const imm = imm32Of(inst.imm);
        if (try ctx.gprLocation(dst)) |dreg| {
            if (inst.op == .add) {
                if (try ctx.gprLocation(lhs_imm)) |lreg| {
                    if (is32) {
                        try ctx.enc.leaRM32(dreg, lreg, imm);
                    } else {
                        try ctx.enc.leaRM64(dreg, lreg, imm);
                    }
                    if (!is32) try ctx.canonicalizeReg(dreg, bits);
                    return;
                }
            }
            if (inst.op == .sub and imm != std.math.minInt(i32)) {
                if (try ctx.gprLocation(lhs_imm)) |lreg| {
                    const delta = -imm;
                    if (is32) {
                        try ctx.enc.leaRM32(dreg, lreg, delta);
                    } else {
                        try ctx.enc.leaRM64(dreg, lreg, delta);
                    }
                    if (!is32) try ctx.canonicalizeReg(dreg, bits);
                    return;
                }
            }
            if (inst.op == .mul) {
                if (try ctx.gprLocation(lhs_imm)) |lreg| {
                    if (is32) {
                        try ctx.enc.imulRR32Imm32(dreg, lreg, imm);
                    } else {
                        try ctx.enc.imulRRImm32(dreg, lreg, imm);
                    }
                    if (!is32) try ctx.canonicalizeReg(dreg, bits);
                    return;
                }
            }
            try ctx.loadRaw(lhs_imm, dreg);
            switch (inst.op) {
                .add, .sub, .and_, .or_, .xor => try emitAluImm(ctx, inst.op, dreg, imm, bits),
                .mul => {
                    if (is32) {
                        try ctx.enc.imulRR32Imm32(dreg, dreg, imm);
                    } else {
                        try ctx.enc.imulRRImm32(dreg, dreg, imm);
                    }
                },
                .shl, .lshr, .ashr => {
                    if (inst.op == .ashr and !is32) try ctx.signExtend64(dreg, bits);
                    try emitShiftImm(ctx, inst.op, dreg, shiftAmount(inst.imm), bits);
                },
                else => return error.Unsupported,
            }
            if (!is32) try ctx.canonicalizeReg(dreg, bits);
            return;
        }

        try ctx.loadRaw(lhs_imm, .rax);
        switch (inst.op) {
            .add, .sub, .and_, .or_, .xor => try emitAluImm(ctx, inst.op, .rax, imm, bits),
            .mul => {
                if (is32) {
                    try ctx.enc.imulRR32Imm32(.rax, .rax, imm);
                } else {
                    try ctx.enc.imulRRImm32(.rax, .rax, imm);
                }
            },
            .shl, .lshr, .ashr => {
                if (inst.op == .ashr and !is32) try ctx.signExtend64(.rax, bits);
                try emitShiftImm(ctx, inst.op, .rax, shiftAmount(inst.imm), bits);
            },
            else => return error.Unsupported,
        }
        if (!is32) try ctx.canonicalizeRax(bits);
        try ctx.storeRaw(dst, .rax);
        return;
    }

    const lhs = inst.operands[0];
    const rhs = inst.operands[1];

    if (try ctx.gprLocation(dst)) |dreg| {
        switch (inst.op) {
            .add, .sub, .mul, .and_, .or_, .xor => {
                const lhs_reg = try ctx.gprLocation(lhs);
                const rhs_reg = try ctx.gprLocation(rhs);
                if (inst.op == .add and lhs_reg != null and rhs_reg != null) {
                    if (is32) {
                        try ctx.enc.leaRM32Sib(dreg, lhs_reg.?, rhs_reg.?, 1, 0);
                    } else {
                        try ctx.enc.leaRM64Sib(dreg, lhs_reg.?, rhs_reg.?, 1, 0);
                    }
                    if (!is32) try ctx.canonicalizeReg(dreg, bits);
                    return;
                }
                if (rhs_reg != null and rhs_reg.? == dreg) {
                    if (inst.op == .sub) {
                        try ctx.loadRaw(lhs, .rax);
                        if (is32) {
                            try ctx.enc.subRR32(.rax, dreg);
                            try ctx.enc.movRR32(dreg, .rax);
                        } else {
                            try ctx.enc.subRR64(.rax, dreg);
                            try ctx.enc.movRR64(dreg, .rax);
                            try ctx.canonicalizeReg(dreg, bits);
                        }
                        return;
                    }
                    if (lhs_reg) |lreg| {
                        if (inst.op == .add) {
                            if (is32) {
                                try ctx.enc.leaRM32Sib(dreg, lreg, dreg, 1, 0);
                            } else {
                                try ctx.enc.leaRM64Sib(dreg, lreg, dreg, 1, 0);
                            }
                        } else {
                            try emitRegBinOp(ctx, inst.op, dreg, lreg, bits);
                        }
                    } else {
                        try ctx.loadRaw(lhs, .rcx);
                        try emitRegBinOp(ctx, inst.op, dreg, .rcx, bits);
                    }
                    if (!is32) try ctx.canonicalizeReg(dreg, bits);
                    return;
                }
                try ctx.loadRaw(lhs, dreg);
                if (rhs_reg) |rreg| {
                    try emitRegBinOp(ctx, inst.op, dreg, rreg, bits);
                } else {
                    try ctx.loadRaw(rhs, .rcx);
                    try emitRegBinOp(ctx, inst.op, dreg, .rcx, bits);
                }
                if (!is32) try ctx.canonicalizeReg(dreg, bits);
                return;
            },
            .shl, .lshr, .ashr => {
                try ctx.loadRaw(rhs, .rcx);
                try ctx.loadRaw(lhs, dreg);
                if (inst.op == .ashr and !is32) try ctx.signExtend64(dreg, bits);
                if (is32) {
                    switch (inst.op) {
                        .shl => try ctx.enc.shlRegCl32(dreg),
                        .lshr => try ctx.enc.shrRegCl32(dreg),
                        .ashr => try ctx.enc.sarRegCl32(dreg),
                        else => return error.Unsupported,
                    }
                } else {
                    switch (inst.op) {
                        .shl => try ctx.enc.shlRegCl(dreg),
                        .lshr => try ctx.enc.shrRegCl(dreg),
                        .ashr => try ctx.enc.sarRegCl(dreg),
                        else => return error.Unsupported,
                    }
                    try ctx.canonicalizeReg(dreg, bits);
                }
                return;
            },
            else => {},
        }
    }

    try ctx.loadRaw(lhs, .rax);

    switch (inst.op) {
        .add, .sub, .mul, .and_, .or_, .xor => {
            if (try ctx.gprLocation(rhs)) |rreg| {
                try emitRegBinOp(ctx, inst.op, .rax, rreg, bits);
            } else {
                try ctx.loadRaw(rhs, .rcx);
                try emitRegBinOp(ctx, inst.op, .rax, .rcx, bits);
            }
            if (!is32) try ctx.canonicalizeRax(bits);
        },
        .shl, .lshr, .ashr => {
            if (inst.op == .ashr and !is32) try ctx.signExtend64(.rax, bits);
            try ctx.loadRaw(rhs, .rcx);
            if (is32) {
                switch (inst.op) {
                    .shl => try ctx.enc.shlRegCl32(.rax),
                    .lshr => try ctx.enc.shrRegCl32(.rax),
                    .ashr => try ctx.enc.sarRegCl32(.rax),
                    else => return error.Unsupported,
                }
            } else {
                switch (inst.op) {
                    .shl => try ctx.enc.shlRaxCl(),
                    .lshr => try ctx.enc.shrRaxCl(),
                    .ashr => try ctx.enc.sarRaxCl(),
                    else => return error.Unsupported,
                }
                try ctx.canonicalizeRax(bits);
            }
        },
        .udiv, .urem => {
            try ctx.loadRaw(rhs, .rcx);
            try ctx.enc.xorRR32(.rdx, .rdx);
            try ctx.enc.divRR64(.rcx);
            if (inst.op == .urem) try ctx.enc.movRR64(.rax, .rdx);
            try ctx.canonicalizeRax(bits);
        },
        .sdiv, .srem => {
            try ctx.signExtend64(.rax, bits);
            try ctx.loadRaw(rhs, .rcx);
            try ctx.signExtend64(.rcx, bits);
            try ctx.enc.cqo();
            try ctx.enc.idivRR64(.rcx);
            if (inst.op == .srem) try ctx.enc.movRR64(.rax, .rdx);
            try ctx.canonicalizeRax(bits);
        },
        .udiv_safe, .urem_safe => {
            try ctx.loadRaw(rhs, .rcx);
            const do_div = try ctx.newLabel();
            const done = try ctx.newLabel();
            try ctx.enc.testRR64(.rcx, .rcx);
            try ctx.emitJcc(.ne, do_div);
            try ctx.enc.xorRR32(.rax, .rax);
            try ctx.emitJmp(done);
            try ctx.bindLabel(do_div);
            try ctx.enc.xorRR32(.rdx, .rdx);
            try ctx.enc.divRR64(.rcx);
            if (inst.op == .urem_safe) try ctx.enc.movRR64(.rax, .rdx);
            try ctx.canonicalizeRax(bits);
            try ctx.bindLabel(done);
        },
        .sdiv_safe, .srem_safe => {
            try ctx.loadRaw(rhs, .rcx);
            const do_div = try ctx.newLabel();
            const real_div = try ctx.newLabel();
            const done = try ctx.newLabel();
            try ctx.enc.testRR64(.rcx, .rcx);
            try ctx.emitJcc(.ne, do_div);
            try ctx.enc.xorRR32(.rax, .rax);
            try ctx.emitJmp(done);
            try ctx.bindLabel(do_div);
            try ctx.signExtend64(.rax, bits);
            try ctx.signExtend64(.rcx, bits);
            const min_value: u64 = if (bits >= 64)
                0x8000000000000000
            else
                @as(u64, 1) << @intCast(bits - 1);
            try ctx.enc.movRI64(.rdx, min_value);
            try ctx.enc.cmpRR64(.rax, .rdx);
            try ctx.emitJcc(.ne, real_div);
            try ctx.enc.movRI64(.rdx, std.math.maxInt(u64));
            try ctx.enc.cmpRR64(.rcx, .rdx);
            try ctx.emitJcc(.ne, real_div);
            try ctx.enc.xorRR32(.rax, .rax);
            try ctx.emitJmp(done);
            try ctx.bindLabel(real_div);
            try ctx.enc.cqo();
            try ctx.enc.idivRR64(.rcx);
            if (inst.op == .srem_safe) try ctx.enc.movRR64(.rax, .rdx);
            try ctx.canonicalizeRax(bits);
            try ctx.bindLabel(done);
        },
        else => return error.Unsupported,
    }

    try ctx.storeRaw(dst, .rax);
}

pub fn emitIcmpFlags(ctx: anytype, inst: mir.Inst) !encode.Condition {
    const pred = switch (inst.extra) {
        .cmp => |p| p,
        else => return error.Unsupported,
    };
    const lhs = inst.operands[0];
    const signed = pred == .slt or pred == .sle or pred == .sgt or pred == .sge;
    const lhs_ty = ctx.func.vregs[lhs].ty;
    const narrow_signed = signed and lhs_ty.kind == .int and lhs_ty.bits < 64;

    if (inst.imm_operand == .rhs) {
        if (narrow_signed) {
            try ctx.loadRaw(lhs, .rax);
            try ctx.signExtend64(.rax, lhs_ty.bits);
            try ctx.enc.cmpRegImm64(.rax, imm32Of(inst.imm));
        } else if (try ctx.gprLocation(lhs)) |lreg| {
            try ctx.enc.cmpRegImm64(lreg, imm32Of(inst.imm));
        } else {
            try ctx.loadRaw(lhs, .rax);
            try ctx.enc.cmpRegImm64(.rax, imm32Of(inst.imm));
        }
    } else {
        const rhs = inst.operands[1];
        if (narrow_signed) {
            try ctx.loadRaw(lhs, .rax);
            try ctx.loadRaw(rhs, .rcx);
            try ctx.signExtend64(.rax, lhs_ty.bits);
            try ctx.signExtend64(.rcx, lhs_ty.bits);
            try ctx.enc.cmpRR64(.rax, .rcx);
        } else if (try ctx.gprLocation(lhs)) |lreg| {
            if (try ctx.gprLocation(rhs)) |rreg| {
                try ctx.enc.cmpRR64(lreg, rreg);
            } else {
                try ctx.loadRaw(rhs, .rcx);
                try ctx.enc.cmpRR64(lreg, .rcx);
            }
        } else if (try ctx.gprLocation(rhs)) |rreg| {
            try ctx.loadRaw(lhs, .rax);
            try ctx.enc.cmpRR64(.rax, rreg);
        } else {
            try ctx.loadRaw(lhs, .rax);
            try ctx.loadRaw(rhs, .rcx);
            try ctx.enc.cmpRR64(.rax, .rcx);
        }
    }

    return switch (pred) {
        .eq => .e,
        .ne => .ne,
        .ult => .b,
        .ule => .be,
        .ugt => .a,
        .uge => .ae,
        .slt => .l,
        .sle => .le,
        .sgt => .g,
        .sge => .ge,
        else => error.Unsupported,
    };
}

fn emitIcmp(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const cond = try emitIcmpFlags(ctx, inst);

    if (try ctx.gprLocation(dst)) |dreg| {
        try ctx.enc.setccReg(cond, dreg);
        try ctx.enc.movzxRR8(dreg, dreg);
        return;
    }

    try ctx.enc.setccAl(cond);
    try ctx.enc.movzxRR8(.rax, .rax);
    try ctx.storeRaw(dst, .rax);
}

fn emitIntCast(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const src_ty = ctx.func.vregs[src].ty;

    if (try ctx.gprLocation(dst)) |dreg| {
        try ctx.loadRaw(src, dreg);
        switch (inst.op) {
            .sext => try ctx.signExtend64(dreg, src_ty.bits),
            .zext, .trunc => {},
            else => return error.Unsupported,
        }
        if (inst.op != .zext) {
            try ctx.canonicalizeReg(dreg, inst.ty.bits);
        }
        return;
    }

    try ctx.loadRaw(src, .rax);
    switch (inst.op) {
        .sext => try ctx.signExtend64(.rax, src_ty.bits),
        .zext, .trunc => {},
        else => return error.Unsupported,
    }
    if (inst.op != .zext) {
        try ctx.canonicalizeRax(inst.ty.bits);
    }
    try ctx.storeRaw(dst, .rax);
}

fn emitBitcast(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    if (try ctx.gprLocation(dst)) |dreg| {
        try ctx.loadRaw(src, dreg);
        return;
    }
    try ctx.loadRaw(src, .rax);
    try ctx.storeRaw(dst, .rax);
}

fn emitSelect(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const cond = inst.operands[0];
    const if_true = inst.operands[1];
    const if_false = inst.operands[2];

    if (try ctx.gprLocation(dst)) |dreg| {
        try ctx.loadRaw(if_false, dreg);
        try ctx.loadRaw(if_true, .rcx);
        try ctx.loadRaw(cond, .rdx);
        try ctx.enc.testRR64(.rdx, .rdx);
        try ctx.enc.cmovCondition64(.ne, dreg, .rcx);
        return;
    }

    try ctx.loadRaw(if_false, .rax);
    try ctx.loadRaw(if_true, .rcx);
    try ctx.loadRaw(cond, .rdx);
    try ctx.enc.testRR64(.rdx, .rdx);
    try ctx.enc.cmovCondition64(.ne, .rax, .rcx);
    try ctx.storeRaw(dst, .rax);
}

fn emitPtrAdd(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const base = inst.operands[0];

    if (inst.imm_operand == .rhs) {
        const signed: i64 = @bitCast(inst.imm);
        const fits = signed >= std.math.minInt(i32) and signed <= std.math.maxInt(i32);
        if (try ctx.gprLocation(dst)) |dreg| {
            if (fits) {
                if (try ctx.gprLocation(base)) |breg| {
                    try ctx.enc.leaRM64(dreg, breg, @intCast(signed));
                    return;
                }
                try ctx.loadRaw(base, dreg);
                try ctx.enc.addRegImm64(dreg, @intCast(signed));
                return;
            }
            try ctx.loadRaw(base, dreg);
            try loadImmToReg(ctx, .rcx, inst.imm);
            try ctx.enc.addRR64(dreg, .rcx);
            return;
        }
        try ctx.loadRaw(base, .rax);
        if (fits) {
            try ctx.enc.addRegImm64(.rax, @intCast(signed));
        } else {
            try loadImmToReg(ctx, .rcx, inst.imm);
            try ctx.enc.addRR64(.rax, .rcx);
        }
        try ctx.storeRaw(dst, .rax);
        return;
    }

    const offset = inst.operands[1];
    const offset_ty = ctx.func.vregs[offset].ty;

    if (try ctx.gprLocation(dst)) |dreg| {
        try ctx.loadRaw(base, dreg);
        try ctx.loadRaw(offset, .rcx);
        try ctx.signExtend64(.rcx, offset_ty.bits);
        try ctx.enc.addRR64(dreg, .rcx);
        return;
    }

    try ctx.loadRaw(base, .rax);
    try ctx.loadRaw(offset, .rcx);
    try ctx.signExtend64(.rcx, offset_ty.bits);
    try ctx.enc.addRR64(.rax, .rcx);
    try ctx.storeRaw(dst, .rax);
}
