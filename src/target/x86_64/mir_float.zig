const std = @import("std");
const mir = @import("../../mir/mir.zig");
const encode = @import("encode.zig");

pub fn emitFloatBinary(ctx: anytype, inst: mir.Inst) !void {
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
        const rhs_xmm = try ctx.xmmLocation(rhs);
        if (rhs_xmm != null and rhs_xmm.? == xdst) {
            if (inst.op == .fadd or inst.op == .fmul) {
                if (try ctx.xmmLocation(lhs)) |lhs_xmm| {
                    try ctx.enc.sseArith(is_f32, op, xdst, lhs_xmm);
                } else {
                    try ctx.loadFloat(lhs, 1);
                    try ctx.enc.sseArith(is_f32, op, xdst, 1);
                }
                return;
            }
            try ctx.loadFloat(lhs, 1);
            try ctx.enc.sseArith(is_f32, op, 1, xdst);
            try ctx.enc.sseMov(is_f32, xdst, 1);
            return;
        }
        try ctx.loadFloat(lhs, xdst);
        if (rhs_xmm) |xrhs| {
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

pub fn emitFloatUnary(ctx: anytype, inst: mir.Inst) !void {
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

pub fn emitFcmp(ctx: anytype, inst: mir.Inst) !void {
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

pub fn emitIntToFloat(ctx: anytype, inst: mir.Inst) !void {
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

pub fn emitFloatToInt(ctx: anytype, inst: mir.Inst) !void {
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

pub fn emitFloatCast(ctx: anytype, inst: mir.Inst) !void {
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
