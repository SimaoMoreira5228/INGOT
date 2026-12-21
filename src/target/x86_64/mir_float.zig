const std = @import("std");
const mir = @import("../../mir/mir.zig");
const encode = @import("x86_64_gen");

pub fn emitFloatBinary(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const lhs = inst.operands[0];
    const rhs = inst.operands[1];
    const is_f32 = inst.ty.bits == 32;

    if (try ctx.xmmLocation(dst)) |xdst| {
        const rhs_xmm = try ctx.xmmLocation(rhs);
        if (rhs_xmm != null and rhs_xmm.? == xdst) {
            if (inst.op == .fadd or inst.op == .fmul) {
                if (try ctx.xmmLocation(lhs)) |lhs_xmm| {
                    if (is_f32) {
                        switch (inst.op) {
                            .fadd => try encode.encode_ADDSSrr(ctx.enc, xdst, lhs_xmm),
                            .fmul => try encode.encode_MULSSrr(ctx.enc, xdst, lhs_xmm),
                            else => return error.Unsupported,
                        }
                    } else {
                        switch (inst.op) {
                            .fadd => try encode.encode_ADDSDrr(ctx.enc, xdst, lhs_xmm),
                            .fmul => try encode.encode_MULSDrr(ctx.enc, xdst, lhs_xmm),
                            else => return error.Unsupported,
                        }
                    }
                } else {
                    try ctx.loadFloat(lhs, 1);
                    if (is_f32) {
                        switch (inst.op) {
                            .fadd => try encode.encode_ADDSSrr(ctx.enc, xdst, 1),
                            .fmul => try encode.encode_MULSSrr(ctx.enc, xdst, 1),
                            else => return error.Unsupported,
                        }
                    } else {
                        switch (inst.op) {
                            .fadd => try encode.encode_ADDSDrr(ctx.enc, xdst, 1),
                            .fmul => try encode.encode_MULSDrr(ctx.enc, xdst, 1),
                            else => return error.Unsupported,
                        }
                    }
                }
                return;
            }
            try ctx.loadFloat(lhs, 1);
            if (is_f32) {
                switch (inst.op) {
                    .fsub => try encode.encode_SUBSSrr(ctx.enc, 1, xdst),
                    .fdiv => try encode.encode_DIVSSrr(ctx.enc, 1, xdst),
                    else => return error.Unsupported,
                }
                try encode.encode_MOVSSrr(ctx.enc, xdst, 1);
            } else {
                switch (inst.op) {
                    .fsub => try encode.encode_SUBSDrr(ctx.enc, 1, xdst),
                    .fdiv => try encode.encode_DIVSDrr(ctx.enc, 1, xdst),
                    else => return error.Unsupported,
                }
                try encode.encode_MOVSDrr(ctx.enc, xdst, 1);
            }
            return;
        }
        try ctx.loadFloat(lhs, xdst);
        if (rhs_xmm) |xrhs| {
            if (is_f32) {
                switch (inst.op) {
                    .fadd => try encode.encode_ADDSSrr(ctx.enc, xdst, xrhs),
                    .fsub => try encode.encode_SUBSSrr(ctx.enc, xdst, xrhs),
                    .fmul => try encode.encode_MULSSrr(ctx.enc, xdst, xrhs),
                    .fdiv => try encode.encode_DIVSSrr(ctx.enc, xdst, xrhs),
                    else => return error.Unsupported,
                }
            } else {
                switch (inst.op) {
                    .fadd => try encode.encode_ADDSDrr(ctx.enc, xdst, xrhs),
                    .fsub => try encode.encode_SUBSDrr(ctx.enc, xdst, xrhs),
                    .fmul => try encode.encode_MULSDrr(ctx.enc, xdst, xrhs),
                    .fdiv => try encode.encode_DIVSDrr(ctx.enc, xdst, xrhs),
                    else => return error.Unsupported,
                }
            }
        } else {
            try ctx.loadFloat(rhs, 1);
            if (is_f32) {
                switch (inst.op) {
                    .fadd => try encode.encode_ADDSSrr(ctx.enc, xdst, 1),
                    .fsub => try encode.encode_SUBSSrr(ctx.enc, xdst, 1),
                    .fmul => try encode.encode_MULSSrr(ctx.enc, xdst, 1),
                    .fdiv => try encode.encode_DIVSSrr(ctx.enc, xdst, 1),
                    else => return error.Unsupported,
                }
            } else {
                switch (inst.op) {
                    .fadd => try encode.encode_ADDSDrr(ctx.enc, xdst, 1),
                    .fsub => try encode.encode_SUBSDrr(ctx.enc, xdst, 1),
                    .fmul => try encode.encode_MULSDrr(ctx.enc, xdst, 1),
                    .fdiv => try encode.encode_DIVSDrr(ctx.enc, xdst, 1),
                    else => return error.Unsupported,
                }
            }
        }
        return;
    }

    try ctx.loadFloat(lhs, 0);
    try ctx.loadFloat(rhs, 1);
    if (is_f32) {
        switch (inst.op) {
            .fadd => try encode.encode_ADDSSrr(ctx.enc, 0, 1),
            .fsub => try encode.encode_SUBSSrr(ctx.enc, 0, 1),
            .fmul => try encode.encode_MULSSrr(ctx.enc, 0, 1),
            .fdiv => try encode.encode_DIVSSrr(ctx.enc, 0, 1),
            else => return error.Unsupported,
        }
    } else {
        switch (inst.op) {
            .fadd => try encode.encode_ADDSDrr(ctx.enc, 0, 1),
            .fsub => try encode.encode_SUBSDrr(ctx.enc, 0, 1),
            .fmul => try encode.encode_MULSDrr(ctx.enc, 0, 1),
            .fdiv => try encode.encode_DIVSDrr(ctx.enc, 0, 1),
            else => return error.Unsupported,
        }
    }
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
    try encode.encode_MOV64ri(ctx.enc, .rcx, mask);
    if (inst.op == .fneg) {
        try encode.encode_XOR64rr(ctx.enc, .rax, .rcx);
    } else {
        try encode.encode_AND64rr(ctx.enc, .rax, .rcx);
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
    if (is_f32) {
        try encode.encode_UCOMISSrr(ctx.enc, 0, 1);
    } else {
        try encode.encode_UCOMISDrr(ctx.enc, 0, 1);
    }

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
    try ctx.loadRaw(src, .rax);

    const dst_xmm = try ctx.xmmLocation(dst);
    const out_xmm: u8 = dst_xmm orelse 0;

    switch (inst.op) {
        .sitofp => {
            try ctx.signExtend64(.rax, src_ty.bits);
            if (dest_f32) {
                try encode.encode_CVTSI2SS64(ctx.enc, out_xmm, .rax);
            } else {
                try encode.encode_CVTSI2SD64(ctx.enc, out_xmm, .rax);
            }
        },
        .uitofp => {
            if (src_ty.bits == 64) {
                const big = try ctx.newLabel();
                const done = try ctx.newLabel();
                try encode.encode_TEST64rr(ctx.enc, .rax, .rax);
                try ctx.emitJcc(.s, big);
                if (dest_f32) {
                    try encode.encode_CVTSI2SS64(ctx.enc, out_xmm, .rax);
                } else {
                    try encode.encode_CVTSI2SD64(ctx.enc, out_xmm, .rax);
                }
                try ctx.emitJmp(done);
                try ctx.bindLabel(big);
                try encode.encode_MOV64rr(ctx.enc, .rcx, .rax);
                try encode.encode_SHR64ri8(ctx.enc, .rax, 1);
                try encode.encode_AND32ri8(ctx.enc, .rcx, 1);
                try encode.encode_OR64rr(ctx.enc, .rax, .rcx);
                if (dest_f32) {
                    try encode.encode_CVTSI2SS64(ctx.enc, out_xmm, .rax);
                    try encode.encode_ADDSSrr(ctx.enc, out_xmm, out_xmm);
                } else {
                    try encode.encode_CVTSI2SD64(ctx.enc, out_xmm, .rax);
                    try encode.encode_ADDSDrr(ctx.enc, out_xmm, out_xmm);
                }
                try ctx.bindLabel(done);
            } else {
                if (dest_f32) {
                    try encode.encode_CVTSI2SS64(ctx.enc, out_xmm, .rax);
                } else {
                    try encode.encode_CVTSI2SD64(ctx.enc, out_xmm, .rax);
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
    try ctx.loadFloat(src, 0);

    const dst_gpr = try ctx.gprLocation(dst);

    switch (inst.op) {
        .fptosi => {
            if (dst_gpr) |dreg| {
                if (src_f32) {
                    try encode.encode_CVTTSS2SI64(ctx.enc, dreg, 0);
                } else {
                    try encode.encode_CVTTSD2SI64(ctx.enc, dreg, 0);
                }
                try ctx.canonicalizeReg(dreg, dst_bits);
                return;
            }
            if (src_f32) {
                try encode.encode_CVTTSS2SI64(ctx.enc, .rax, 0);
            } else {
                try encode.encode_CVTTSD2SI64(ctx.enc, .rax, 0);
            }
            try ctx.canonicalizeRax(dst_bits);
        },
        .fptoui => {
            if (dst_bits == 64) {
                const below = try ctx.newLabel();
                const done = try ctx.newLabel();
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

    if (try ctx.xmmLocation(dst)) |xdst| {
        try ctx.loadFloat(src, xdst);
        if (!dst_f32) {
            try encode.encode_CVTSS2SDrr(ctx.enc, xdst, xdst);
        } else {
            try encode.encode_CVTSD2SSrr(ctx.enc, xdst, xdst);
        }
        return;
    }

    try ctx.loadFloat(src, 0);
    if (!dst_f32) {
        try encode.encode_CVTSS2SDrr(ctx.enc, 0, 0);
    } else {
        try encode.encode_CVTSD2SSrr(ctx.enc, 0, 0);
    }
    try ctx.storeXmm(dst, 0);
}
