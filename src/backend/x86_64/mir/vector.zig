const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const encode = @import("x86_64_gen");
const mir_isel = @import("isel.zig");

fn scratchAddr(ctx: anytype, offset: i32) !encode.AddrMode {
    const disp = try ctx.scratchDisp(offset);
    return .{ .base = ctx.base, .disp = disp };
}

fn storeVectorToScratch(ctx: anytype, vreg: mir.VReg, offset: i32) !void {
    try ctx.loadVector(vreg, 0);
    _ = try mir_isel.requireInst(.MOVDQUmr);
    try encode.encode_MOVDQUmr(ctx.enc, 0, try scratchAddr(ctx, offset));
}

fn loadVectorFromScratch(ctx: anytype, dst: mir.VReg, offset: i32) !void {
    _ = try mir_isel.requireInst(.MOVDQUrm);
    try encode.encode_MOVDQUrm(ctx.enc, 0, try scratchAddr(ctx, offset));
    try ctx.storeVector(dst, 0);
}

fn memLoadScalar(ctx: anytype, bits: u16, addr: encode.AddrMode) !void {
    switch (bits) {
        8 => {
            _ = try mir_isel.requireInst(.MOVZX32m8);
            try encode.encode_MOVZX32m8(ctx.enc, .rax, addr);
        },
        16 => {
            _ = try mir_isel.requireInst(.MOVZX32m16);
            try encode.encode_MOVZX32m16(ctx.enc, .rax, addr);
        },
        32 => {
            _ = try mir_isel.requireInst(.MOV32rm);
            try encode.encode_MOV32rm(ctx.enc, .rax, addr);
        },
        64 => {
            _ = try mir_isel.requireInst(.MOV64rm);
            try encode.encode_MOV64rm(ctx.enc, .rax, addr);
        },
        else => return error.Unsupported,
    }
}

fn memStoreScalar(ctx: anytype, bits: u16, addr: encode.AddrMode) !void {
    switch (bits) {
        8 => {
            _ = try mir_isel.requireInst(.MOV8mr);
            try encode.encode_MOV8mr(ctx.enc, .rax, addr);
        },
        16 => {
            _ = try mir_isel.requireInst(.MOV16mr);
            try encode.encode_MOV16mr(ctx.enc, .rax, addr);
        },
        32 => {
            _ = try mir_isel.requireInst(.MOV32mr);
            try encode.encode_MOV32mr(ctx.enc, .rax, addr);
        },
        64 => {
            _ = try mir_isel.requireInst(.MOV64mr);
            try encode.encode_MOV64mr(ctx.enc, .rax, addr);
        },
        else => return error.Unsupported,
    }
}

pub fn emitMove(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    if (dst == src) return;
    try ctx.loadVector(src, 0);
    try ctx.storeVector(dst, 0);
}

pub fn emitSplat(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const out_xmm = try ctx.xmmLocation(dst) orelse 0;

    try ctx.loadRaw(src, .rax);
    if (inst.ty.bits < 32) {
        // NOTE: multiplying repeats the lane across 32 bits, which then splat like any other.
        const narrow = inst.ty.bits == 8;
        try encode.encode_AND32ri32(ctx.enc, .rax, if (narrow) 0xff else 0xffff);
        try encode.encode_IMUL32rri(ctx.enc, .rax, .rax, if (narrow) 0x01010101 else 0x00010001);
        try encode.encode_MOVDGprXmm32(ctx.enc, out_xmm, .rax);
        try encode.encode_PSHUFD(ctx.enc, out_xmm, out_xmm, 0);
    } else if (inst.ty.bits == 32) {
        _ = try mir_isel.requireInst(.MOVDGprXmm32);
        try encode.encode_MOVDGprXmm32(ctx.enc, out_xmm, .rax);
        const id = try mir_isel.requireVectorSplat(inst.ty, &.{.PSHUFD});
        switch (id) {
            .PSHUFD => try encode.encode_PSHUFD(ctx.enc, out_xmm, out_xmm, 0),
            else => return error.Unsupported,
        }
    } else {
        _ = try mir_isel.requireInst(.MOVQGprXmm64);
        try encode.encode_MOVQGprXmm64(ctx.enc, out_xmm, .rax);
        const id = try mir_isel.requireVectorSplat(inst.ty, &.{.PUNPCKLQDQ});
        switch (id) {
            .PUNPCKLQDQ => try encode.encode_PUNPCKLQDQ(ctx.enc, out_xmm, out_xmm),
            else => return error.Unsupported,
        }
    }

    if (try ctx.xmmLocation(dst) == null) {
        try ctx.storeVector(dst, out_xmm);
    }
}

pub fn emitExtract(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const elem_bytes: i32 = inst.ty.bits / 8;
    const lane_offset = std.math.mul(i32, @intCast(inst.imm), elem_bytes) catch return error.OutputTooLarge;

    try storeVectorToScratch(ctx, src, 0);
    const addr = try scratchAddr(ctx, lane_offset);

    if (inst.ty.isFloat()) {
        const out_xmm = try ctx.xmmLocation(dst) orelse 0;
        switch (inst.ty.bits) {
            32 => {
                _ = try mir_isel.requireInst(.MOVSSrm);
                try encode.encode_MOVSSrm(ctx.enc, out_xmm, addr);
            },
            64 => {
                _ = try mir_isel.requireInst(.MOVSDrm);
                try encode.encode_MOVSDrm(ctx.enc, out_xmm, addr);
            },
            else => return error.Unsupported,
        }
        if (try ctx.xmmLocation(dst) == null) {
            try ctx.storeXmm(dst, out_xmm);
        }
        return;
    }

    try memLoadScalar(ctx, inst.ty.bits, addr);
    try ctx.storeRaw(dst, .rax);
}

pub fn emitInsert(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const vec = inst.operands[0];
    const scalar = inst.operands[1];
    const elem_bytes: i32 = inst.ty.bits / 8;
    const lane_offset = std.math.mul(i32, @intCast(inst.imm), elem_bytes) catch return error.OutputTooLarge;

    try storeVectorToScratch(ctx, vec, 0);
    try ctx.loadRaw(scalar, .rax);
    try memStoreScalar(ctx, inst.ty.bits, try scratchAddr(ctx, lane_offset));
    try loadVectorFromScratch(ctx, dst, 0);
}

pub fn emitShuffle(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const lhs = inst.operands[0];
    const rhs = inst.operands[1];
    const mask = switch (inst.extra) {
        .shuffle => |indices| indices,
        else => return error.Unsupported,
    };
    const src_lanes = ctx.func.vregs[lhs].ty.lanes;
    const lane_bytes: i32 = inst.ty.bits / 8;

    try storeVectorToScratch(ctx, lhs, 0);
    try storeVectorToScratch(ctx, rhs, 16);

    for (mask, 0..) |lane, i| {
        const dst_offset = 32 + @as(i32, @intCast(i * @as(u32, @intCast(lane_bytes))));
        if (lane < src_lanes) {
            const src_offset = @as(i32, @intCast(lane * @as(u32, @intCast(lane_bytes))));
            try memLoadScalar(ctx, inst.ty.bits, try scratchAddr(ctx, src_offset));
        } else {
            const src_offset = 16 + @as(i32, @intCast((lane - src_lanes) * @as(u32, @intCast(lane_bytes))));
            try memLoadScalar(ctx, inst.ty.bits, try scratchAddr(ctx, src_offset));
        }
        try memStoreScalar(ctx, inst.ty.bits, try scratchAddr(ctx, dst_offset));
    }

    try loadVectorFromScratch(ctx, dst, 32);
}

fn emitIntMul64(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const lhs = inst.operands[0];
    const rhs = inst.operands[1];
    const lanes: usize = inst.ty.lanes;

    try storeVectorToScratch(ctx, lhs, 0);
    try storeVectorToScratch(ctx, rhs, 16);

    for (0..lanes) |i| {
        const offset: i32 = @intCast(i * 8);
        _ = try mir_isel.requireInst(.MOV64rm);
        try encode.encode_MOV64rm(ctx.enc, .rax, try scratchAddr(ctx, offset));
        _ = try mir_isel.requireInst(.MOV64rm);
        try encode.encode_MOV64rm(ctx.enc, .rcx, try scratchAddr(ctx, 16 + offset));
        _ = try mir_isel.requireInst(.IMUL64rr);
        try encode.encode_IMUL64rr(ctx.enc, .rax, .rcx);
        _ = try mir_isel.requireInst(.MOV64mr);
        try encode.encode_MOV64mr(ctx.enc, .rax, try scratchAddr(ctx, 32 + offset));
    }

    try loadVectorFromScratch(ctx, dst, 32);
}

// NOTE: lowered code may write a register more than once, as a select does, so only a lone write counts.
fn soleDefinition(ctx: anytype, vreg: mir.VReg) ?mir.Inst {
    var found: ?mir.Inst = null;
    for (ctx.func.blocks) |block| {
        for (block.insts) |def| {
            if (def.dst != vreg) continue;
            if (found != null) return null;
            found = def;
        }
    }
    return found;
}

fn constSplatAmount(ctx: anytype, vreg: mir.VReg) ?u8 {
    const splat = soleDefinition(ctx, vreg) orelse return null;
    if (splat.op != .splat or splat.operands.len != 1) return null;
    const scalar = soleDefinition(ctx, splat.operands[0]) orelse return null;
    if (scalar.op != .const_int or scalar.imm > std.math.maxInt(u8)) return null;
    return @intCast(scalar.imm);
}

fn emitShiftImm(ctx: anytype, inst: mir.Inst, amount: u8) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const lhs = inst.operands[0];
    const out_xmm = try ctx.xmmLocation(dst) orelse 0;
    const expected: []const encode.InstId = switch (inst.op) {
        .shl => if (inst.ty.bits == 32) &.{.PSLLDimm} else &.{.PSLLQimm},
        .lshr => if (inst.ty.bits == 32) &.{.PSRLDimm} else &.{.PSRLQimm},
        .ashr => if (inst.ty.bits == 32) &.{.PSRADimm} else return error.Unsupported,
        else => return error.Unsupported,
    };
    const id = try mir_isel.requireVectorShift(inst.op, inst.ty, expected);

    try ctx.loadVector(lhs, out_xmm);
    switch (id) {
        .PSLLDimm => try encode.encode_PSLLDimm(ctx.enc, out_xmm, amount),
        .PSRLDimm => try encode.encode_PSRLDimm(ctx.enc, out_xmm, amount),
        .PSRADimm => try encode.encode_PSRADimm(ctx.enc, out_xmm, amount),
        .PSLLQimm => try encode.encode_PSLLQimm(ctx.enc, out_xmm, amount),
        .PSRLQimm => try encode.encode_PSRLQimm(ctx.enc, out_xmm, amount),
        else => return error.Unsupported,
    }
    if (try ctx.xmmLocation(dst) == null) {
        try ctx.storeVector(dst, out_xmm);
    }
}

fn emitShiftLanes(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const lhs = inst.operands[0];
    const rhs = inst.operands[1];
    const lanes: usize = inst.ty.lanes;
    const byte_width: i32 = inst.ty.bits / 8;

    try storeVectorToScratch(ctx, lhs, 0);
    try storeVectorToScratch(ctx, rhs, 16);

    for (0..lanes) |i| {
        const offset: i32 = @intCast(i * @as(usize, @intCast(byte_width)));
        if (inst.ty.bits == 32) {
            _ = try mir_isel.requireInst(.MOV32rm);
            try encode.encode_MOV32rm(ctx.enc, .rax, try scratchAddr(ctx, offset));
            try encode.encode_MOV32rm(ctx.enc, .rcx, try scratchAddr(ctx, 16 + offset));
        } else {
            _ = try mir_isel.requireInst(.MOV64rm);
            try encode.encode_MOV64rm(ctx.enc, .rax, try scratchAddr(ctx, offset));
            try encode.encode_MOV64rm(ctx.enc, .rcx, try scratchAddr(ctx, 16 + offset));
        }

        const shift_id = try mir_isel.shiftRegId(inst.op, inst.ty.bits);
        switch (shift_id) {
            .SHL32rCL => try encode.encode_SHL32rCL(ctx.enc, .rax, .rcx),
            .SHR32rCL => try encode.encode_SHR32rCL(ctx.enc, .rax, .rcx),
            .SAR32rCL => try encode.encode_SAR32rCL(ctx.enc, .rax, .rcx),
            .SHL64rCL => try encode.encode_SHL64rCL(ctx.enc, .rax, .rcx),
            .SHR64rCL => try encode.encode_SHR64rCL(ctx.enc, .rax, .rcx),
            .SAR64rCL => try encode.encode_SAR64rCL(ctx.enc, .rax, .rcx),
            else => return error.Unsupported,
        }

        try memStoreScalar(ctx, inst.ty.bits, try scratchAddr(ctx, 32 + offset));
    }

    try loadVectorFromScratch(ctx, dst, 32);
}

// NOTE: loads one operand into `out` and returns the register holding the other, which must not be `out`.
fn prepareOperands(ctx: anytype, lhs: mir.VReg, rhs: mir.VReg, out: u8, commutative: bool) !u8 {
    if (try ctx.xmmLocation(rhs)) |right| {
        if (right != out) {
            try ctx.loadVector(lhs, out);
            return right;
        }
        if (commutative) {
            if (try ctx.xmmLocation(lhs)) |left| {
                if (left != out) return left;
            }
        }
    }

    try ctx.loadVector(rhs, 1);
    try ctx.loadVector(lhs, out);
    return 1;
}

fn emitIntBinaryDirect(ctx: anytype, inst: mir.Inst, expected: []const encode.InstId) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const lhs = inst.operands[0];
    const rhs = inst.operands[1];
    const out_xmm = try ctx.xmmLocation(dst) orelse 0;
    const id = try mir_isel.requireVectorBinary(inst.op, inst.ty, expected);

    const other = try prepareOperands(ctx, lhs, rhs, out_xmm, inst.op != .sub);
    switch (id) {
        .PADDB => try encode.encode_PADDB(ctx.enc, out_xmm, other),
        .PADDW => try encode.encode_PADDW(ctx.enc, out_xmm, other),
        .PSUBB => try encode.encode_PSUBB(ctx.enc, out_xmm, other),
        .PSUBW => try encode.encode_PSUBW(ctx.enc, out_xmm, other),
        .PMULLW => try encode.encode_PMULLW(ctx.enc, out_xmm, other),
        .PADDD => try encode.encode_PADDD(ctx.enc, out_xmm, other),
        .PADDQ => try encode.encode_PADDQ(ctx.enc, out_xmm, other),
        .PSUBD => try encode.encode_PSUBD(ctx.enc, out_xmm, other),
        .PSUBQ => try encode.encode_PSUBQ(ctx.enc, out_xmm, other),
        .PAND => try encode.encode_PAND(ctx.enc, out_xmm, other),
        .POR => try encode.encode_POR(ctx.enc, out_xmm, other),
        .PXOR => try encode.encode_PXOR(ctx.enc, out_xmm, other),
        .PMULLD => try encode.encode_PMULLD(ctx.enc, out_xmm, other),
        else => return error.Unsupported,
    }
    if (try ctx.xmmLocation(dst) == null) {
        try ctx.storeVector(dst, out_xmm);
    }
}

pub fn emitCompare(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const pred = switch (inst.extra) {
        .cmp => |p| p,
        else => return error.Unsupported,
    };
    const out_xmm = try ctx.xmmLocation(dst) orelse 0;
    const other = try prepareOperands(ctx, inst.operands[0], inst.operands[1], out_xmm, pred == .eq);
    switch (pred) {
        .eq => switch (inst.ty.bits) {
            8 => try encode.encode_PCMPEQB(ctx.enc, out_xmm, other),
            16 => try encode.encode_PCMPEQW(ctx.enc, out_xmm, other),
            32 => try encode.encode_PCMPEQD(ctx.enc, out_xmm, other),
            else => return error.Unsupported,
        },
        .sgt => switch (inst.ty.bits) {
            8 => try encode.encode_PCMPGTB(ctx.enc, out_xmm, other),
            16 => try encode.encode_PCMPGTW(ctx.enc, out_xmm, other),
            32 => try encode.encode_PCMPGTD(ctx.enc, out_xmm, other),
            else => return error.Unsupported,
        },
        else => return error.Unsupported,
    }
    if (try ctx.xmmLocation(dst) == null) {
        try ctx.storeVector(dst, out_xmm);
    }
}

// NOTE: the top bit of each lane, the first lane lowest.
pub fn emitGather(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const out = (try ctx.gprLocation(dst)) orelse .rax;
    try ctx.loadVector(src, 0);
    switch (ctx.func.vregs[src].ty.bits) {
        8 => try encode.encode_PMOVMSKB(ctx.enc, out, 0),
        16 => {
            // NOTE: packing with signed saturation keeps each sign, in the low eight bytes.
            try encode.encode_PACKSSWB(ctx.enc, 0, 0);
            try encode.encode_PMOVMSKB(ctx.enc, out, 0);
            try encode.encode_AND32ri32(ctx.enc, out, 0xff);
        },
        32 => try encode.encode_MOVMSKPS(ctx.enc, out, 0),
        else => return error.Unsupported,
    }
    if (try ctx.gprLocation(dst) == null) try ctx.storeRaw(dst, out);
}

pub fn emitIntBinary(ctx: anytype, inst: mir.Inst) !void {
    switch (inst.op) {
        .add => {
            const expected: []const encode.InstId = switch (inst.ty.bits) {
                8 => &.{.PADDB},
                16 => &.{.PADDW},
                32 => &.{.PADDD},
                else => &.{.PADDQ},
            };
            try emitIntBinaryDirect(ctx, inst, expected);
        },
        .sub => {
            const expected: []const encode.InstId = switch (inst.ty.bits) {
                8 => &.{.PSUBB},
                16 => &.{.PSUBW},
                32 => &.{.PSUBD},
                else => &.{.PSUBQ},
            };
            try emitIntBinaryDirect(ctx, inst, expected);
        },
        .and_ => try emitIntBinaryDirect(ctx, inst, &.{.PAND}),
        .or_ => try emitIntBinaryDirect(ctx, inst, &.{.POR}),
        .xor => try emitIntBinaryDirect(ctx, inst, &.{.PXOR}),
        .mul => {
            if (inst.ty.bits == 16) {
                try emitIntBinaryDirect(ctx, inst, &.{.PMULLW});
            } else if (inst.ty.bits == 32) {
                try emitIntBinaryDirect(ctx, inst, &.{.PMULLD});
            } else {
                try emitIntMul64(ctx, inst);
            }
        },
        .shl, .lshr, .ashr => {
            const rhs = inst.operands[1];
            if (constSplatAmount(ctx, rhs)) |amount| {
                if (amount < inst.ty.bits and (inst.op != .ashr or inst.ty.bits == 32)) {
                    try emitShiftImm(ctx, inst, amount);
                    return;
                }
            }
            try emitShiftLanes(ctx, inst);
        },
        else => return error.Unsupported,
    }
}

pub fn emitFloatBinary(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const lhs = inst.operands[0];
    const rhs = inst.operands[1];
    const out_xmm = try ctx.xmmLocation(dst) orelse 0;
    const expected: []const encode.InstId = switch (inst.op) {
        .fadd => if (inst.ty.bits == 32) &.{.ADDPSrr} else &.{.ADDPDrr},
        .fsub => if (inst.ty.bits == 32) &.{.SUBPSrr} else &.{.SUBPDrr},
        .fmul => if (inst.ty.bits == 32) &.{.MULPSrr} else &.{.MULPDrr},
        .fdiv => if (inst.ty.bits == 32) &.{.DIVPSrr} else &.{.DIVPDrr},
        else => return error.Unsupported,
    };
    const id = try mir_isel.requireVectorBinary(inst.op, inst.ty, expected);

    // NOTE: float operands are never swapped, since that would change which NaN payload survives.
    const other = try prepareOperands(ctx, lhs, rhs, out_xmm, false);
    switch (id) {
        .ADDPSrr => try encode.encode_ADDPSrr(ctx.enc, out_xmm, other),
        .ADDPDrr => try encode.encode_ADDPDrr(ctx.enc, out_xmm, other),
        .SUBPSrr => try encode.encode_SUBPSrr(ctx.enc, out_xmm, other),
        .SUBPDrr => try encode.encode_SUBPDrr(ctx.enc, out_xmm, other),
        .MULPSrr => try encode.encode_MULPSrr(ctx.enc, out_xmm, other),
        .MULPDrr => try encode.encode_MULPDrr(ctx.enc, out_xmm, other),
        .DIVPSrr => try encode.encode_DIVPSrr(ctx.enc, out_xmm, other),
        .DIVPDrr => try encode.encode_DIVPDrr(ctx.enc, out_xmm, other),
        else => return error.Unsupported,
    }
    if (try ctx.xmmLocation(dst) == null) {
        try ctx.storeVector(dst, out_xmm);
    }
}

pub fn emitFloatUnary(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const out_xmm = try ctx.xmmLocation(dst) orelse 0;
    const mask: u64 = if (inst.op == .fneg)
        if (inst.ty.bits == 32) 0x8000000080000000 else 0x8000000000000000
    else if (inst.ty.bits == 32) 0x7FFFFFFF7FFFFFFF else 0x7FFFFFFFFFFFFFFF;
    const expected: []const encode.InstId = switch (inst.op) {
        .fneg => &.{.XORPSrr},
        .fabs => &.{.ANDPDrr},
        else => return error.Unsupported,
    };
    const id = try mir_isel.requireVectorUnary(inst.op, inst.ty, expected);

    _ = try mir_isel.requireInst(.MOV64ri);
    try encode.encode_MOV64ri(ctx.enc, .rax, mask);
    _ = try mir_isel.requireInst(.MOV64mr);
    try encode.encode_MOV64mr(ctx.enc, .rax, try scratchAddr(ctx, 0));
    try encode.encode_MOV64mr(ctx.enc, .rax, try scratchAddr(ctx, 8));
    _ = try mir_isel.requireInst(.MOVDQUrm);
    try encode.encode_MOVDQUrm(ctx.enc, 1, try scratchAddr(ctx, 0));

    try ctx.loadVector(src, out_xmm);
    switch (id) {
        .XORPSrr => try encode.encode_XORPSrr(ctx.enc, out_xmm, 1),
        .ANDPDrr => try encode.encode_ANDPDrr(ctx.enc, out_xmm, 1),
        else => return error.Unsupported,
    }
    if (try ctx.xmmLocation(dst) == null) {
        try ctx.storeVector(dst, out_xmm);
    }
}

pub fn emitInst(ctx: anytype, inst: mir.Inst) !void {
    switch (inst.op) {
        .splat => try emitSplat(ctx, inst),
        .extract => try emitExtract(ctx, inst),
        .insert => try emitInsert(ctx, inst),
        .shuffle => try emitShuffle(ctx, inst),
        else => return error.Unsupported,
    }
}
