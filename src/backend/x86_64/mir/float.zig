const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const encode = @import("x86_64_gen");
const mir_isel = @import("isel.zig");
const constant_pool = @import("constant_pool.zig");
const immediates = @import("immediates.zig");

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

    if (immediates.memorySide(ctx, inst)) |side| {
        const constant = inst.operands[side];
        if (ctx.unread.isSet(constant)) {
            const out = (try ctx.xmmLocation(dst)) orelse 0;
            try ctx.loadFloat(inst.operands[side ^ 1], out);
            try emitFloatBinMemory(ctx, id, out, ctx.constants[constant].?);
            try ctx.storeXmm(dst, out);
            return;
        }
    }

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

// NOTE: the legacy forms of these read all 128 bits of a mask, which must then be aligned.
pub fn emitFloatUnary(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const sign: u64 = if (inst.ty.bits == 32) 0x8000000080000000 else 0x8000000000000000;
    const negates = switch (inst.op) {
        .fneg => true,
        .fabs => false,
        else => return error.Unsupported,
    };
    const lane = if (negates) sign else ~sign;

    const out = (try ctx.xmmLocation(dst)) orelse 0;
    try ctx.loadFloat(src, out);

    if (ctx.optimize_size) {
        _ = try mir_isel.requireInst(.MOVSDrm);
        try encode.encode_MOVSDrm(ctx.enc, 1, constant_pool.address);
        try constant_pool.reference(ctx, .{ lane, 0 }, 8);
        if (negates) {
            try encode.encode_XORPSrr(ctx.enc, out, 1);
        } else {
            try encode.encode_ANDPDrr(ctx.enc, out, 1);
        }
    } else {
        if (negates) {
            try encode.encode_XORPSrm(ctx.enc, out, constant_pool.address);
        } else {
            try encode.encode_ANDPSrm(ctx.enc, out, constant_pool.address);
        }
        try constant_pool.reference(ctx, .{ lane, lane }, 16);
    }
    try ctx.storeXmm(dst, out);
}

pub fn emitConstFloat(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const is_f32 = inst.ty.bits == 32;
    const bits = if (is_f32) inst.imm & std.math.maxInt(u32) else inst.imm;

    if (try ctx.xmmLocation(dst)) |xdst| {
        if (bits == 0) {
            _ = try mir_isel.requireInst(.XORPSrr);
            try encode.encode_XORPSrr(ctx.enc, xdst, xdst);
        } else if (is_f32) {
            _ = try mir_isel.requireInst(.MOVSSrm);
            try encode.encode_MOVSSrm(ctx.enc, xdst, constant_pool.address);
            try constant_pool.reference(ctx, .{ bits, 0 }, 4);
        } else {
            _ = try mir_isel.requireInst(.MOVSDrm);
            try encode.encode_MOVSDrm(ctx.enc, xdst, constant_pool.address);
            try constant_pool.reference(ctx, .{ bits, 0 }, 8);
        }
        return;
    }

    _ = try mir_isel.requireInst(.MOV64ri);
    try encode.encode_MOV64ri(ctx.enc, .rax, bits);
    try ctx.storeRaw(dst, .rax);
}

fn emitFloatBinMemory(ctx: anytype, id: encode.InstId, dst: u8, constant: u64) !void {
    const address = constant_pool.address;
    switch (id) {
        .ADDSSrr => try encode.encode_ADDSSrm(ctx.enc, dst, address),
        .SUBSSrr => try encode.encode_SUBSSrm(ctx.enc, dst, address),
        .MULSSrr => try encode.encode_MULSSrm(ctx.enc, dst, address),
        .DIVSSrr => try encode.encode_DIVSSrm(ctx.enc, dst, address),
        .ADDSDrr => try encode.encode_ADDSDrm(ctx.enc, dst, address),
        .SUBSDrr => try encode.encode_SUBSDrm(ctx.enc, dst, address),
        .MULSDrr => try encode.encode_MULSDrm(ctx.enc, dst, address),
        .DIVSDrr => try encode.encode_DIVSDrm(ctx.enc, dst, address),
        else => return error.Unsupported,
    }
    const size: u8 = switch (id) {
        .ADDSSrr, .SUBSSrr, .MULSSrr, .DIVSSrr => 4,
        else => 8,
    };
    try constant_pool.reference(ctx, .{ constant, 0 }, size);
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
