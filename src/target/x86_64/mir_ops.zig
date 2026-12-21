const std = @import("std");
const mir = @import("../../mir/mir.zig");
const encode = @import("encode.zig");
const mir_memory = @import("mir_memory.zig");
const mir_call = @import("mir_call.zig");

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

fn emitAluImm(ctx: anytype, op: mir.Op, reg: encode.Reg, value: i32) !void {
    switch (op) {
        .add => try ctx.enc.addRegImm64(reg, value),
        .sub => try ctx.enc.subRegImm64(reg, value),
        .and_ => try ctx.enc.andRegImm64(reg, value),
        .or_ => try ctx.enc.orRegImm64(reg, value),
        .xor => try ctx.enc.xorRegImm64(reg, value),
        else => return error.Unsupported,
    }
}

fn emitShiftImm(ctx: anytype, op: mir.Op, reg: encode.Reg, amount: u8) !void {
    switch (op) {
        .shl => try ctx.enc.shlImm64(reg, amount),
        .lshr => try ctx.enc.shrImm64(reg, amount),
        .ashr => try ctx.enc.sarImm64(reg, amount),
        else => return error.Unsupported,
    }
}

fn emitRegBinOp(ctx: anytype, op: mir.Op, dst: encode.Reg, src: encode.Reg) !void {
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
        .fadd, .fsub, .fmul, .fdiv => try emitFloatBinary(ctx, inst),
        .fneg, .fabs => try emitFloatUnary(ctx, inst),
        .icmp => try emitIcmp(ctx, inst),
        .fcmp => try emitFcmp(ctx, inst),
        .sext, .zext, .trunc => try emitIntCast(ctx, inst),
        .bitcast => try emitBitcast(ctx, inst),
        .sitofp, .uitofp => try emitIntToFloat(ctx, inst),
        .fptosi, .fptoui => try emitFloatToInt(ctx, inst),
        .fpext, .fptrunc => try emitFloatCast(ctx, inst),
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

    if (inst.imm_operand == .rhs) {
        const lhs_imm = inst.operands[0];
        const imm = imm32Of(inst.imm);
        if (try ctx.gprLocation(dst)) |dreg| {
            if (inst.op == .add) {
                if (try ctx.gprLocation(lhs_imm)) |lreg| {
                    try ctx.enc.leaRM64(dreg, lreg, imm);
                    try ctx.canonicalizeReg(dreg, bits);
                    return;
                }
            }
            if (inst.op == .mul) {
                if (try ctx.gprLocation(lhs_imm)) |lreg| {
                    try ctx.enc.imulRRImm32(dreg, lreg, imm);
                    try ctx.canonicalizeReg(dreg, bits);
                    return;
                }
            }
            try ctx.loadRaw(lhs_imm, dreg);
            switch (inst.op) {
                .add, .sub, .and_, .or_, .xor => try emitAluImm(ctx, inst.op, dreg, imm),
                .mul => try ctx.enc.imulRRImm32(dreg, dreg, imm),
                .shl, .lshr, .ashr => {
                    if (inst.op == .ashr) try ctx.signExtend64(dreg, bits);
                    try emitShiftImm(ctx, inst.op, dreg, shiftAmount(inst.imm));
                },
                else => return error.Unsupported,
            }
            try ctx.canonicalizeReg(dreg, bits);
            return;
        }

        try ctx.loadRaw(lhs_imm, .rax);
        switch (inst.op) {
            .add, .sub, .and_, .or_, .xor => try emitAluImm(ctx, inst.op, .rax, imm),
            .mul => try ctx.enc.imulRRImm32(.rax, .rax, imm),
            .shl, .lshr, .ashr => {
                if (inst.op == .ashr) try ctx.signExtend64(.rax, bits);
                try emitShiftImm(ctx, inst.op, .rax, shiftAmount(inst.imm));
            },
            else => return error.Unsupported,
        }
        try ctx.canonicalizeRax(bits);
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
                    try ctx.enc.leaRM64Sib(dreg, lhs_reg.?, rhs_reg.?, 1, 0);
                    try ctx.canonicalizeReg(dreg, bits);
                    return;
                }
                try ctx.loadRaw(lhs, dreg);
                if (rhs_reg) |rreg| {
                    try emitRegBinOp(ctx, inst.op, dreg, rreg);
                } else {
                    try ctx.loadRaw(rhs, .rcx);
                    try emitRegBinOp(ctx, inst.op, dreg, .rcx);
                }
                try ctx.canonicalizeReg(dreg, bits);
                return;
            },
            .shl, .lshr, .ashr => {
                try ctx.loadRaw(lhs, dreg);
                if (inst.op == .ashr) try ctx.signExtend64(dreg, bits);
                try ctx.loadRaw(rhs, .rcx);
                switch (inst.op) {
                    .shl => try ctx.enc.shlRegCl(dreg),
                    .lshr => try ctx.enc.shrRegCl(dreg),
                    .ashr => try ctx.enc.sarRegCl(dreg),
                    else => return error.Unsupported,
                }
                try ctx.canonicalizeReg(dreg, bits);
                return;
            },
            else => {},
        }
    }

    try ctx.loadRaw(lhs, .rax);

    switch (inst.op) {
        .add, .sub, .mul, .and_, .or_, .xor => {
            if (try ctx.gprLocation(rhs)) |rreg| {
                try emitRegBinOp(ctx, inst.op, .rax, rreg);
            } else {
                try ctx.loadRaw(rhs, .rcx);
                try emitRegBinOp(ctx, inst.op, .rax, .rcx);
            }
            try ctx.canonicalizeRax(bits);
        },
        .shl, .lshr, .ashr => {
            if (inst.op == .ashr) try ctx.signExtend64(.rax, bits);
            try ctx.loadRaw(rhs, .rcx);
            switch (inst.op) {
                .shl => try ctx.enc.shlRaxCl(),
                .lshr => try ctx.enc.shrRaxCl(),
                .ashr => try ctx.enc.sarRaxCl(),
                else => return error.Unsupported,
            }
            try ctx.canonicalizeRax(bits);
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

fn emitFloatBinary(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const lhs = inst.operands[0];
    const rhs = inst.operands[1];
    const is_f32 = inst.ty.bits == 32;
    const op: encode.SseBinaryOp = switch (inst.op) {
        .fadd => .add,
        .fsub => .sub,
        .fmul => .mul,
        .fdiv => .div,
        else => return error.Unsupported,
    };

    if (try ctx.xmmLocation(dst)) |xdst| {
        try ctx.loadFloat(lhs, xdst);
        if (try ctx.xmmLocation(rhs)) |xrhs| {
            try ctx.enc.sseArith(is_f32, op, xdst, xrhs);
        } else {
            try ctx.loadFloat(rhs, 1);
            try ctx.enc.sseArith(is_f32, op, xdst, 1);
        }
        return;
    }

    try ctx.loadFloat(lhs, 0);
    try ctx.loadFloat(rhs, 1);
    try ctx.enc.sseArith(is_f32, op, 0, 1);
    try ctx.storeXmm(dst, 0);
}

fn emitFloatUnary(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const is_f32 = inst.ty.bits == 32;
    try ctx.loadRaw(src, .rax);
    const mask: u64 = if (inst.op == .fneg)
        if (is_f32) 0x80000000 else 0x8000000000000000
    else if (is_f32) 0x7FFFFFFF else 0x7FFFFFFFFFFFFFFF;
    try ctx.enc.movRI64(.rcx, mask);
    if (inst.op == .fneg) {
        try ctx.enc.xorRR64(.rax, .rcx);
    } else {
        try ctx.enc.andRR64(.rax, .rcx);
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

fn emitFcmp(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const pred = switch (inst.extra) {
        .cmp => |p| p,
        else => return error.Unsupported,
    };
    const lhs = inst.operands[0];
    const rhs = inst.operands[1];
    const is_f32 = ctx.func.vregs[lhs].ty.bits == 32;
    try ctx.loadFloat(lhs, 0);
    try ctx.loadFloat(rhs, 1);
    try ctx.enc.ucomis(is_f32, 0, 1);

    const dst_gpr = try ctx.gprLocation(dst);
    const out_reg: encode.Reg = dst_gpr orelse .rax;

    switch (pred) {
        .eq, .oeq => {
            try ctx.enc.setccReg(.e, out_reg);
            try ctx.enc.movzxRR8(out_reg, out_reg);
            try ctx.enc.setccReg(.np, .rcx);
            try ctx.enc.movzxRR8(.rcx, .rcx);
            try ctx.enc.andRR64(out_reg, .rcx);
        },
        .one => {
            try ctx.enc.setccReg(.ne, out_reg);
            try ctx.enc.movzxRR8(out_reg, out_reg);
        },
        .ne => {
            try ctx.enc.setccReg(.ne, out_reg);
            try ctx.enc.movzxRR8(out_reg, out_reg);
            try ctx.enc.setccReg(.p, .rcx);
            try ctx.enc.movzxRR8(.rcx, .rcx);
            try ctx.enc.orRR64(out_reg, .rcx);
        },
        .olt => {
            try ctx.enc.setccReg(.b, out_reg);
            try ctx.enc.movzxRR8(out_reg, out_reg);
            try ctx.enc.setccReg(.np, .rcx);
            try ctx.enc.movzxRR8(.rcx, .rcx);
            try ctx.enc.andRR64(out_reg, .rcx);
        },
        .ole => {
            try ctx.enc.setccReg(.be, out_reg);
            try ctx.enc.movzxRR8(out_reg, out_reg);
            try ctx.enc.setccReg(.np, .rcx);
            try ctx.enc.movzxRR8(.rcx, .rcx);
            try ctx.enc.andRR64(out_reg, .rcx);
        },
        .ogt => {
            try ctx.enc.setccReg(.a, out_reg);
            try ctx.enc.movzxRR8(out_reg, out_reg);
        },
        .oge => {
            try ctx.enc.setccReg(.ae, out_reg);
            try ctx.enc.movzxRR8(out_reg, out_reg);
        },
        .ord => {
            try ctx.enc.setccReg(.np, out_reg);
            try ctx.enc.movzxRR8(out_reg, out_reg);
        },
        .uno => {
            try ctx.enc.setccReg(.p, out_reg);
            try ctx.enc.movzxRR8(out_reg, out_reg);
        },
        else => return error.Unsupported,
    }

    if (dst_gpr == null) {
        try ctx.storeRaw(dst, .rax);
    }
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
        try ctx.canonicalizeReg(dreg, inst.ty.bits);
        return;
    }

    try ctx.loadRaw(src, .rax);
    switch (inst.op) {
        .sext => try ctx.signExtend64(.rax, src_ty.bits),
        .zext, .trunc => {},
        else => return error.Unsupported,
    }
    try ctx.canonicalizeRax(inst.ty.bits);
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

fn emitIntToFloat(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const src_ty = ctx.func.vregs[src].ty;
    const dest_f32 = inst.ty.bits == 32;
    try ctx.loadRaw(src, .rax);

    const dst_xmm = try ctx.xmmLocation(dst);
    const out_xmm: u8 = dst_xmm orelse 0;

    switch (inst.op) {
        .sitofp => {
            try ctx.signExtend64(.rax, src_ty.bits);
            try ctx.enc.cvtsi2f(dest_f32, out_xmm, .rax);
        },
        .uitofp => {
            if (src_ty.bits == 64) {
                const big = try ctx.newLabel();
                const done = try ctx.newLabel();
                try ctx.enc.testRR64(.rax, .rax);
                try ctx.emitJcc(.s, big);
                try ctx.enc.cvtsi2f(dest_f32, out_xmm, .rax);
                try ctx.emitJmp(done);
                try ctx.bindLabel(big);
                try ctx.enc.movRR64(.rcx, .rax);
                try ctx.enc.shrImm64(.rax, 1);
                try ctx.enc.andRegImm32(.rcx, 1);
                try ctx.enc.orRR64(.rax, .rcx);
                try ctx.enc.cvtsi2f(dest_f32, out_xmm, .rax);
                try ctx.enc.sseArith(dest_f32, .add, out_xmm, out_xmm);
                try ctx.bindLabel(done);
            } else {
                try ctx.enc.cvtsi2f(dest_f32, out_xmm, .rax);
            }
        },
        else => return error.Unsupported,
    }

    if (dst_xmm == null) {
        try ctx.storeXmm(dst, 0);
    }
}

fn emitFloatToInt(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const src_ty = ctx.func.vregs[src].ty;
    const src_f32 = src_ty.bits == 32;
    const dst_bits = inst.ty.bits;
    try ctx.loadFloat(src, 0);

    const dst_gpr = try ctx.gprLocation(dst);

    switch (inst.op) {
        .fptosi => {
            if (dst_gpr) |dreg| {
                try ctx.enc.cvttf2si(src_f32, dreg, 0);
                try ctx.canonicalizeReg(dreg, dst_bits);
                return;
            }
            try ctx.enc.cvttf2si(src_f32, .rax, 0);
            try ctx.canonicalizeRax(dst_bits);
        },
        .fptoui => {
            if (dst_bits == 64) {
                const below = try ctx.newLabel();
                const done = try ctx.newLabel();
                if (src_f32) {
                    try ctx.enc.movRI64(.rax, 0x5F000000);
                    try ctx.enc.movdGprToXmm32(1, .rax);
                } else {
                    try ctx.enc.movRI64(.rax, 0x43E0000000000000);
                    try ctx.enc.movqGprToXmm64(1, .rax);
                }
                try ctx.enc.ucomis(src_f32, 0, 1);
                try ctx.emitJcc(.b, below);
                try ctx.enc.sseArith(src_f32, .sub, 0, 1);
                try ctx.enc.cvttf2si(src_f32, .rax, 0);
                try ctx.enc.movRI64(.rcx, 0x8000000000000000);
                try ctx.enc.addRR64(.rax, .rcx);
                try ctx.emitJmp(done);
                try ctx.bindLabel(below);
                try ctx.enc.cvttf2si(src_f32, .rax, 0);
                try ctx.bindLabel(done);
            } else if (dst_gpr) |dreg| {
                try ctx.enc.cvttf2si(src_f32, dreg, 0);
                try ctx.canonicalizeReg(dreg, dst_bits);
                return;
            } else {
                try ctx.enc.cvttf2si(src_f32, .rax, 0);
                try ctx.canonicalizeRax(dst_bits);
            }
        },
        else => return error.Unsupported,
    }

    try ctx.storeRaw(dst, .rax);
}

fn emitFloatCast(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const src_ty = ctx.func.vregs[src].ty;
    const src_f32 = src_ty.bits == 32;
    const dst_f32 = inst.ty.bits == 32;
    if (src_f32 == dst_f32) return error.Unsupported;

    if (try ctx.xmmLocation(dst)) |xdst| {
        try ctx.loadFloat(src, xdst);
        try ctx.enc.cvtFloatWidth(!dst_f32, xdst, xdst);
        return;
    }

    try ctx.loadFloat(src, 0);
    try ctx.enc.cvtFloatWidth(!dst_f32, 0, 0);
    try ctx.storeXmm(dst, 0);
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
