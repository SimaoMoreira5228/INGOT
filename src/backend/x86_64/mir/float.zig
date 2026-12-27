const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const encode = @import("x86_64_gen");
const mir_isel = @import("isel.zig");
const mir_x87 = @import("x87.zig");

fn floatBinaryId(op: mir.Op, bits: u16) !encode.InstId {
    const expected: []const encode.InstId = switch (op) {
        .fadd => if (bits == 32) &.{.ADDSSrr} else &.{.ADDSDrr},
        .fsub => if (bits == 32) &.{.SUBSSrr} else &.{.SUBSDrr},
        .fmul => if (bits == 32) &.{.MULSSrr} else &.{.MULSDrr},
        .fdiv => if (bits == 32) &.{.DIVSSrr} else &.{.DIVSDrr},
        else => return error.Unsupported,
    };
    return mir_isel.requirePattern(op, bits, null, expected);
}

fn emitFloatBinId(ctx: anytype, id: encode.InstId, dst: u8, src: u8) !void {
    switch (id) {
        .ADDSSrr => try encode.encode_ADDSSrr(ctx.enc, dst, src),
        .SUBSSrr => try encode.encode_SUBSSrr(ctx.enc, dst, src),
        .MULSSrr => try encode.encode_MULSSrr(ctx.enc, dst, src),
        .DIVSSrr => try encode.encode_DIVSSrr(ctx.enc, dst, src),
        .ADDSDrr => try encode.encode_ADDSDrr(ctx.enc, dst, src),
        .SUBSDrr => try encode.encode_SUBSDrr(ctx.enc, dst, src),
        .MULSDrr => try encode.encode_MULSDrr(ctx.enc, dst, src),
        .DIVSDrr => try encode.encode_DIVSDrr(ctx.enc, dst, src),
        else => return error.Unsupported,
    }
}

pub fn emitFloatBinary(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const lhs = inst.operands[0];
    const rhs = inst.operands[1];
    const is_f32 = inst.ty.bits == 32;
    const id = try floatBinaryId(inst.op, inst.ty.bits);

    if (try ctx.xmmLocation(dst)) |xdst| {
        const rhs_xmm = try ctx.xmmLocation(rhs);
        if (rhs_xmm != null and rhs_xmm.? == xdst) {
            if (inst.op == .fadd or inst.op == .fmul) {
                if (try ctx.xmmLocation(lhs)) |lhs_xmm| {
                    try emitFloatBinId(ctx, id, xdst, lhs_xmm);
                } else {
                    try ctx.loadFloat(lhs, 1);
                    try emitFloatBinId(ctx, id, xdst, 1);
                }
                return;
            }
            try ctx.loadFloat(lhs, 1);
            try emitFloatBinId(ctx, id, 1, xdst);
            if (is_f32) {
                _ = try mir_isel.requireInst(.MOVSSrr);
                try encode.encode_MOVSSrr(ctx.enc, xdst, 1);
            } else {
                _ = try mir_isel.requireInst(.MOVSDrr);
                try encode.encode_MOVSDrr(ctx.enc, xdst, 1);
            }
            return;
        }
        try ctx.loadFloat(lhs, xdst);
        if (rhs_xmm) |xrhs| {
            try emitFloatBinId(ctx, id, xdst, xrhs);
        } else {
            try ctx.loadFloat(rhs, 1);
            try emitFloatBinId(ctx, id, xdst, 1);
        }
        return;
    }

    try ctx.loadFloat(lhs, 0);
    try ctx.loadFloat(rhs, 1);
    try emitFloatBinId(ctx, id, 0, 1);
    try ctx.storeXmm(dst, 0);
}

pub fn emitFloatUnary(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const is_f32 = inst.ty.bits == 32;
    const id = try mir_isel.requireFloatUnary(inst.op, inst.ty.bits);
    try ctx.loadRaw(src, .rax);
    const mask: u64 = if (inst.op == .fneg)
        if (is_f32) 0x80000000 else 0x8000000000000000
    else if (is_f32) 0x7FFFFFFF else 0x7FFFFFFFFFFFFFFF;
    try encode.encode_MOV64ri(ctx.enc, .rcx, mask);
    switch (id) {
        .XOR64rr => try encode.encode_XOR64rr(ctx.enc, .rax, .rcx),
        .AND64rr => try encode.encode_AND64rr(ctx.enc, .rax, .rcx),
        else => return error.Unsupported,
    }
    try ctx.storeRaw(dst, .rax);
}

// NOTE: sets the flags as `ucomiss` and `ucomisd` do.
fn emitFlags(ctx: anytype, lhs: mir.VReg, rhs: mir.VReg, pred: mir.CmpPred) !void {
    const ty = ctx.func.vregs[lhs].ty;
    if (ty.isX87()) return mir_x87.emitCompare(ctx, lhs, rhs);

    const expected: []const encode.InstId = if (ty.bits == 32) &.{.UCOMISSrr} else &.{.UCOMISDrr};
    const cmp_id = try mir_isel.requireFcmp(ty.bits, pred, expected);
    try ctx.loadFloat(lhs, 0);
    try ctx.loadFloat(rhs, 1);
    switch (cmp_id) {
        .UCOMISSrr => try encode.encode_UCOMISSrr(ctx.enc, 0, 1),
        .UCOMISDrr => try encode.encode_UCOMISDrr(ctx.enc, 0, 1),
        else => return error.Unsupported,
    }
}

pub fn emitFcmp(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const pred = switch (inst.extra) {
        .cmp => |p| p,
        else => return error.Unsupported,
    };
    _ = try mir_isel.requireInst(.SETccReg);
    _ = try mir_isel.requireCast(.zext, 8, 32, &.{.MOVZX32r8});
    _ = try mir_isel.requirePattern(.and_, 64, null, &.{.AND64rr});
    _ = try mir_isel.requirePattern(.or_, 64, null, &.{.OR64rr});
    try emitFlags(ctx, inst.operands[0], inst.operands[1], pred);

    const dst_gpr = try ctx.gprLocation(dst);
    const out_reg: encode.Reg = dst_gpr orelse .rax;

    switch (pred) {
        .eq, .oeq => {
            try encode.encode_SETccReg(ctx.enc, .e, out_reg);
            try encode.encode_MOVZX32r8(ctx.enc, out_reg, out_reg);
            try encode.encode_SETccReg(ctx.enc, .np, .rcx);
            try encode.encode_MOVZX32r8(ctx.enc, .rcx, .rcx);
            try encode.encode_AND64rr(ctx.enc, out_reg, .rcx);
        },
        .one => {
            try encode.encode_SETccReg(ctx.enc, .ne, out_reg);
            try encode.encode_MOVZX32r8(ctx.enc, out_reg, out_reg);
        },
        .ne => {
            try encode.encode_SETccReg(ctx.enc, .ne, out_reg);
            try encode.encode_MOVZX32r8(ctx.enc, out_reg, out_reg);
            try encode.encode_SETccReg(ctx.enc, .p, .rcx);
            try encode.encode_MOVZX32r8(ctx.enc, .rcx, .rcx);
            try encode.encode_OR64rr(ctx.enc, out_reg, .rcx);
        },
        .olt => {
            try encode.encode_SETccReg(ctx.enc, .b, out_reg);
            try encode.encode_MOVZX32r8(ctx.enc, out_reg, out_reg);
            try encode.encode_SETccReg(ctx.enc, .np, .rcx);
            try encode.encode_MOVZX32r8(ctx.enc, .rcx, .rcx);
            try encode.encode_AND64rr(ctx.enc, out_reg, .rcx);
        },
        .ole => {
            try encode.encode_SETccReg(ctx.enc, .be, out_reg);
            try encode.encode_MOVZX32r8(ctx.enc, out_reg, out_reg);
            try encode.encode_SETccReg(ctx.enc, .np, .rcx);
            try encode.encode_MOVZX32r8(ctx.enc, .rcx, .rcx);
            try encode.encode_AND64rr(ctx.enc, out_reg, .rcx);
        },
        .ogt => {
            try encode.encode_SETccReg(ctx.enc, .a, out_reg);
            try encode.encode_MOVZX32r8(ctx.enc, out_reg, out_reg);
        },
        .oge => {
            try encode.encode_SETccReg(ctx.enc, .ae, out_reg);
            try encode.encode_MOVZX32r8(ctx.enc, out_reg, out_reg);
        },
        .ord => {
            try encode.encode_SETccReg(ctx.enc, .np, out_reg);
            try encode.encode_MOVZX32r8(ctx.enc, out_reg, out_reg);
        },
        .uno => {
            try encode.encode_SETccReg(ctx.enc, .p, out_reg);
            try encode.encode_MOVZX32r8(ctx.enc, out_reg, out_reg);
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
    const expected: []const encode.InstId = if (dest_f32) &.{.CVTSI2SS64} else &.{.CVTSI2SD64};
    const cvt_id = try mir_isel.requirePattern(inst.op, inst.ty.bits, null, expected);
    try ctx.loadRaw(src, .rax);

    const dst_xmm = try ctx.xmmLocation(dst);
    const out_xmm: u8 = dst_xmm orelse 0;

    switch (inst.op) {
        .sitofp => {
            try ctx.signExtend64(.rax, src_ty.bits);
            switch (cvt_id) {
                .CVTSI2SS64 => try encode.encode_CVTSI2SS64(ctx.enc, out_xmm, .rax),
                .CVTSI2SD64 => try encode.encode_CVTSI2SD64(ctx.enc, out_xmm, .rax),
                else => return error.Unsupported,
            }
        },
        .uitofp => {
            if (src_ty.bits == 64) {
                const big = try ctx.newLabel();
                const done = try ctx.newLabel();
                _ = try mir_isel.requireInst(.TEST64rr);
                try encode.encode_TEST64rr(ctx.enc, .rax, .rax);
                try ctx.emitJcc(.s, big);
                switch (cvt_id) {
                    .CVTSI2SS64 => try encode.encode_CVTSI2SS64(ctx.enc, out_xmm, .rax),
                    .CVTSI2SD64 => try encode.encode_CVTSI2SD64(ctx.enc, out_xmm, .rax),
                    else => return error.Unsupported,
                }
                try ctx.emitJmp(done);
                try ctx.bindLabel(big);
                _ = try mir_isel.requireInst(.MOV64rr);
                try encode.encode_MOV64rr(ctx.enc, .rcx, .rax);
                _ = try mir_isel.requirePattern(.lshr, 64, null, &.{.SHR64ri8});
                try encode.encode_SHR64ri8(ctx.enc, .rax, 1);
                _ = try mir_isel.requirePattern(.and_, 32, null, &.{.AND32ri8});
                try encode.encode_AND32ri8(ctx.enc, .rcx, 1);
                _ = try mir_isel.requirePattern(.or_, 64, null, &.{.OR64rr});
                try encode.encode_OR64rr(ctx.enc, .rax, .rcx);
                if (dest_f32) {
                    try encode.encode_CVTSI2SS64(ctx.enc, out_xmm, .rax);
                    _ = try mir_isel.requirePattern(.fadd, 32, null, &.{.ADDSSrr});
                    try encode.encode_ADDSSrr(ctx.enc, out_xmm, out_xmm);
                } else {
                    try encode.encode_CVTSI2SD64(ctx.enc, out_xmm, .rax);
                    _ = try mir_isel.requirePattern(.fadd, 64, null, &.{.ADDSDrr});
                    try encode.encode_ADDSDrr(ctx.enc, out_xmm, out_xmm);
                }
                try ctx.bindLabel(done);
            } else {
                switch (cvt_id) {
                    .CVTSI2SS64 => try encode.encode_CVTSI2SS64(ctx.enc, out_xmm, .rax),
                    .CVTSI2SD64 => try encode.encode_CVTSI2SD64(ctx.enc, out_xmm, .rax),
                    else => return error.Unsupported,
                }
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
    const expected: []const encode.InstId = if (src_f32) &.{.CVTTSS2SI64} else &.{.CVTTSD2SI64};
    const cvt_id = try mir_isel.requirePattern(inst.op, src_ty.bits, null, expected);
    try ctx.loadFloat(src, 0);

    const dst_gpr = try ctx.gprLocation(dst);

    switch (inst.op) {
        .fptosi => {
            if (dst_gpr) |dreg| {
                switch (cvt_id) {
                    .CVTTSS2SI64 => try encode.encode_CVTTSS2SI64(ctx.enc, dreg, 0),
                    .CVTTSD2SI64 => try encode.encode_CVTTSD2SI64(ctx.enc, dreg, 0),
                    else => return error.Unsupported,
                }
                try ctx.canonicalizeReg(dreg, dst_bits);
                return;
            }
            switch (cvt_id) {
                .CVTTSS2SI64 => try encode.encode_CVTTSS2SI64(ctx.enc, .rax, 0),
                .CVTTSD2SI64 => try encode.encode_CVTTSD2SI64(ctx.enc, .rax, 0),
                else => return error.Unsupported,
            }
            try ctx.canonicalizeRax(dst_bits);
        },
        .fptoui => {
            if (dst_bits == 64) {
                const below = try ctx.newLabel();
                const done = try ctx.newLabel();
                _ = try mir_isel.requireInst(.MOV64ri);
                const bc_expected: []const encode.InstId = if (src_f32) &.{.MOVDGprXmm32} else &.{.MOVQGprXmm64};
                _ = try mir_isel.requireBitcast(true, src_ty.bits, bc_expected);
                const cmp_expected: []const encode.InstId = if (src_f32) &.{.UCOMISSrr} else &.{.UCOMISDrr};
                _ = try mir_isel.requireFcmp(src_ty.bits, null, cmp_expected);
                const sub_expected: []const encode.InstId = if (src_f32) &.{.SUBSSrr} else &.{.SUBSDrr};
                _ = try mir_isel.requirePattern(.fsub, src_ty.bits, null, sub_expected);
                _ = try mir_isel.requireInst(.ADD64rr);
                if (src_f32) {
                    try encode.encode_MOV64ri(ctx.enc, .rax, 0x5F000000);
                    try encode.encode_MOVDGprXmm32(ctx.enc, 1, .rax);
                } else {
                    try encode.encode_MOV64ri(ctx.enc, .rax, 0x43E0000000000000);
                    try encode.encode_MOVQGprXmm64(ctx.enc, 1, .rax);
                }
                if (src_f32) {
                    try encode.encode_UCOMISSrr(ctx.enc, 0, 1);
                } else {
                    try encode.encode_UCOMISDrr(ctx.enc, 0, 1);
                }
                try ctx.emitJcc(.b, below);
                if (src_f32) {
                    try encode.encode_SUBSSrr(ctx.enc, 0, 1);
                    try encode.encode_CVTTSS2SI64(ctx.enc, .rax, 0);
                } else {
                    try encode.encode_SUBSDrr(ctx.enc, 0, 1);
                    try encode.encode_CVTTSD2SI64(ctx.enc, .rax, 0);
                }
                try encode.encode_MOV64ri(ctx.enc, .rcx, 0x8000000000000000);
                try encode.encode_ADD64rr(ctx.enc, .rax, .rcx);
                try ctx.emitJmp(done);
                try ctx.bindLabel(below);
                if (src_f32) {
                    try encode.encode_CVTTSS2SI64(ctx.enc, .rax, 0);
                } else {
                    try encode.encode_CVTTSD2SI64(ctx.enc, .rax, 0);
                }
                try ctx.bindLabel(done);
            } else if (dst_gpr) |dreg| {
                if (src_f32) {
                    try encode.encode_CVTTSS2SI64(ctx.enc, dreg, 0);
                } else {
                    try encode.encode_CVTTSD2SI64(ctx.enc, dreg, 0);
                }
                try ctx.canonicalizeReg(dreg, dst_bits);
                return;
            } else {
                if (src_f32) {
                    try encode.encode_CVTTSS2SI64(ctx.enc, .rax, 0);
                } else {
                    try encode.encode_CVTTSD2SI64(ctx.enc, .rax, 0);
                }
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
    const expected: []const encode.InstId = switch (inst.op) {
        .fpext => &.{.CVTSS2SDrr},
        .fptrunc => &.{.CVTSD2SSrr},
        else => return error.Unsupported,
    };
    const id = try mir_isel.requirePattern(inst.op, src_ty.bits, null, expected);

    if (try ctx.xmmLocation(dst)) |xdst| {
        try ctx.loadFloat(src, xdst);
        switch (id) {
            .CVTSS2SDrr => try encode.encode_CVTSS2SDrr(ctx.enc, xdst, xdst),
            .CVTSD2SSrr => try encode.encode_CVTSD2SSrr(ctx.enc, xdst, xdst),
            else => return error.Unsupported,
        }
        return;
    }

    try ctx.loadFloat(src, 0);
    switch (id) {
        .CVTSS2SDrr => try encode.encode_CVTSS2SDrr(ctx.enc, 0, 0),
        .CVTSD2SSrr => try encode.encode_CVTSD2SSrr(ctx.enc, 0, 0),
        else => return error.Unsupported,
    }
    try ctx.storeXmm(dst, 0);
}
