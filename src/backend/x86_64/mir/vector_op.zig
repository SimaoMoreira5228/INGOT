const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const ir = @import("../../../ir/mod.zig");
const types = @import("../../../ir/types.zig");
const encode = @import("x86_64_gen");
const vector = @import("vector.zig");

const Type = types.Type;

pub fn nativeAvx2(op: ir.VectorOp, operand: *const Type, result: *const Type) bool {
    for ([_]*const Type{ operand, result }) |ty| {
        if (ty.isVector() and ty.totalBits() != 128 and ty.totalBits() != 256) return false;
    }
    return op != .permute or operand.totalBits() == 256;
}

pub fn nativeSse2(op: ir.VectorOp, operand: *const Type, result: *const Type) bool {
    if (operand.totalBits() != 128) return false;
    if (result.isVector() and result.totalBits() != 128) return false;
    const bits = operand.elem.?.bits;
    return switch (op) {
        .add_sat_s, .add_sat_u, .sub_sat_s, .sub_sat_u, .avg_u, .mul_high_s, .mul_high_u => true,
        .min_s, .max_s => bits == 16,
        .min_u, .max_u => bits == 8,
        .fmin, .fmax, .sqrt, .move_mask => true,
        .pack_s => true,
        .pack_u => bits == 16,
        .mul_add_words, .mul_even_u, .sum_abs_diff, .shl_all, .lshr_all, .ashr_all => true,
        .convert, .convert_trunc => bits == 32 and result.elem.?.bits == 32,
        // NOTE: the legacy `cmpps` takes only the first eight predicates, so comparisons are expanded.
        else => false,
    };
}

fn isYmm(ctx: anytype, vreg: mir.VReg) bool {
    return ctx.func.vregs[vreg].ty.isYmm();
}

fn pair(ctx: anytype, comptime name: []const u8, ymm: bool, dst: u8, src: u8) !void {
    if (ymm) return @call(.auto, @field(encode, "encode_" ++ name ++ "_256"), .{ ctx.enc, dst, src });
    return @call(.auto, @field(encode, "encode_" ++ name), .{ ctx.enc, dst, src });
}

fn triple(ctx: anytype, comptime name: []const u8, ymm: bool, dst: u8, first: u8, second: u8) !void {
    if (ymm) return @call(.auto, @field(encode, "encode_" ++ name ++ "_256"), .{ ctx.enc, dst, first, second });
    return @call(.auto, @field(encode, "encode_" ++ name), .{ ctx.enc, dst, first, second });
}

fn emitBinary(ctx: anytype, op: ir.VectorOp, imm: u8, bits: u16, ymm: bool) !void {
    const byte = bits == 8;
    const word = bits == 16;
    switch (op) {
        .add_sat_s => try if (byte) pair(ctx, "PADDSB", ymm, 0, 1) else pair(ctx, "PADDSW", ymm, 0, 1),
        .add_sat_u => try if (byte) pair(ctx, "PADDUSB", ymm, 0, 1) else pair(ctx, "PADDUSW", ymm, 0, 1),
        .sub_sat_s => try if (byte) pair(ctx, "PSUBSB", ymm, 0, 1) else pair(ctx, "PSUBSW", ymm, 0, 1),
        .sub_sat_u => try if (byte) pair(ctx, "PSUBUSB", ymm, 0, 1) else pair(ctx, "PSUBUSW", ymm, 0, 1),
        .avg_u => try if (byte) pair(ctx, "PAVGB", ymm, 0, 1) else pair(ctx, "PAVGW", ymm, 0, 1),
        .mul_high_s => try pair(ctx, "PMULHW", ymm, 0, 1),
        .mul_high_u => try pair(ctx, "PMULHUW", ymm, 0, 1),
        .mul_round_s => try triple(ctx, "VPMULHRSW", ymm, 0, 0, 1),
        .min_s => if (word)
            try pair(ctx, "PMINSW", ymm, 0, 1)
        else if (byte)
            try triple(ctx, "VPMINSB", ymm, 0, 0, 1)
        else
            try triple(ctx, "VPMINSD", ymm, 0, 0, 1),
        .max_s => if (word)
            try pair(ctx, "PMAXSW", ymm, 0, 1)
        else if (byte)
            try triple(ctx, "VPMAXSB", ymm, 0, 0, 1)
        else
            try triple(ctx, "VPMAXSD", ymm, 0, 0, 1),
        .min_u => if (byte)
            try pair(ctx, "PMINUB", ymm, 0, 1)
        else if (word)
            try triple(ctx, "VPMINUW", ymm, 0, 0, 1)
        else
            try triple(ctx, "VPMINUD", ymm, 0, 0, 1),
        .max_u => if (byte)
            try pair(ctx, "PMAXUB", ymm, 0, 1)
        else if (word)
            try triple(ctx, "VPMAXUW", ymm, 0, 0, 1)
        else
            try triple(ctx, "VPMAXUD", ymm, 0, 0, 1),
        .sign => if (byte)
            try triple(ctx, "VPSIGNB", ymm, 0, 0, 1)
        else if (word)
            try triple(ctx, "VPSIGNW", ymm, 0, 0, 1)
        else
            try triple(ctx, "VPSIGND", ymm, 0, 0, 1),
        .shuffle_bytes => try triple(ctx, "VPSHUFB", ymm, 0, 0, 1),
        .permute => try triple(ctx, "VPERMD", ymm, 0, 1, 0),
        .shl_each => try if (bits == 32) triple(ctx, "VPSLLVD", ymm, 0, 0, 1) else triple(ctx, "VPSLLVQ", ymm, 0, 0, 1),
        .lshr_each => try if (bits == 32) triple(ctx, "VPSRLVD", ymm, 0, 0, 1) else triple(ctx, "VPSRLVQ", ymm, 0, 0, 1),
        .ashr_each => try triple(ctx, "VPSRAVD", ymm, 0, 0, 1),
        .fmin => try if (bits == 32) pair(ctx, "MINPS", ymm, 0, 1) else pair(ctx, "MINPD", ymm, 0, 1),
        .fmax => try if (bits == 32) pair(ctx, "MAXPS", ymm, 0, 1) else pair(ctx, "MAXPD", ymm, 0, 1),
        .fcompare => if (ymm) {
            try if (bits == 32) encode.encode_CMPPS_256(ctx.enc, 0, 1, imm) else encode.encode_CMPPD_256(ctx.enc, 0, 1, imm);
        } else {
            try if (bits == 32) encode.encode_CMPPS(ctx.enc, 0, 1, imm) else encode.encode_CMPPD(ctx.enc, 0, 1, imm);
        },
        .pack_s => try if (word) pair(ctx, "PACKSSWB", ymm, 0, 1) else pair(ctx, "PACKSSDW", ymm, 0, 1),
        .pack_u => try if (word) pair(ctx, "PACKUSWB", ymm, 0, 1) else triple(ctx, "VPACKUSDW", ymm, 0, 0, 1),
        .mul_add_words => try pair(ctx, "PMADDWD", ymm, 0, 1),
        .mul_add_bytes => try triple(ctx, "VPMADDUBSW", ymm, 0, 0, 1),
        .mul_even_s => try triple(ctx, "VPMULDQ", ymm, 0, 0, 1),
        .mul_even_u => try pair(ctx, "PMULUDQ", ymm, 0, 1),
        .sum_abs_diff => try pair(ctx, "PSADBW", ymm, 0, 1),
        .shl_all => try if (word)
            pair(ctx, "PSLLWrr", ymm, 0, 1)
        else if (bits == 32)
            pair(ctx, "PSLLDrr", ymm, 0, 1)
        else
            pair(ctx, "PSLLQrr", ymm, 0, 1),
        .lshr_all => try if (word)
            pair(ctx, "PSRLWrr", ymm, 0, 1)
        else if (bits == 32)
            pair(ctx, "PSRLDrr", ymm, 0, 1)
        else
            pair(ctx, "PSRLQrr", ymm, 0, 1),
        .ashr_all => try if (word) pair(ctx, "PSRAWrr", ymm, 0, 1) else pair(ctx, "PSRADrr", ymm, 0, 1),
        else => return error.Unsupported,
    }
}

fn emitShiftImmediate(ctx: anytype, op: ir.VectorOp, bits: u16, ymm: bool, amount: u8) !void {
    const wide = bits == 64;
    switch (op) {
        .shl_all => try if (wide) shift(ctx, "PSLLQimm", ymm, amount) else shift(ctx, "PSLLDimm", ymm, amount),
        .lshr_all => try if (wide) shift(ctx, "PSRLQimm", ymm, amount) else shift(ctx, "PSRLDimm", ymm, amount),
        .ashr_all => try shift(ctx, "PSRADimm", ymm, amount),
        else => unreachable,
    }
}

fn shift(ctx: anytype, comptime name: []const u8, ymm: bool, amount: u8) !void {
    if (ymm) return @call(.auto, @field(encode, "encode_" ++ name ++ "_256"), .{ ctx.enc, 0, amount });
    return @call(.auto, @field(encode, "encode_" ++ name), .{ ctx.enc, 0, amount });
}

fn emitExtend(ctx: anytype, signed: bool, from: u16, to: u16, ymm: bool) !void {
    const Form = enum { bw, bd, bq, wd, wq, dq };
    const form: Form = switch (from) {
        8 => switch (to) {
            16 => .bw,
            32 => .bd,
            else => .bq,
        },
        16 => if (to == 32) .wd else .wq,
        else => .dq,
    };
    switch (form) {
        .bw => try if (signed) pair(ctx, "VPMOVSXBW", ymm, 0, 1) else pair(ctx, "VPMOVZXBW", ymm, 0, 1),
        .bd => try if (signed) pair(ctx, "VPMOVSXBD", ymm, 0, 1) else pair(ctx, "VPMOVZXBD", ymm, 0, 1),
        .bq => try if (signed) pair(ctx, "VPMOVSXBQ", ymm, 0, 1) else pair(ctx, "VPMOVZXBQ", ymm, 0, 1),
        .wd => try if (signed) pair(ctx, "VPMOVSXWD", ymm, 0, 1) else pair(ctx, "VPMOVZXWD", ymm, 0, 1),
        .wq => try if (signed) pair(ctx, "VPMOVSXWQ", ymm, 0, 1) else pair(ctx, "VPMOVZXWQ", ymm, 0, 1),
        .dq => try if (signed) pair(ctx, "VPMOVSXDQ", ymm, 0, 1) else pair(ctx, "VPMOVZXDQ", ymm, 0, 1),
    }
}

fn unary(ctx: anytype, comptime name: []const u8, ymm: bool, dst: u8, src: u8) !void {
    return pair(ctx, name, ymm, dst, src);
}

fn emitConvert(ctx: anytype, truncating: bool, from: *const mir.MirType, to: *const mir.MirType) !void {
    const ymm = from.isYmm() or to.isYmm();
    const from_float = from.elem_kind == .float;
    if (!from_float) {
        return if (to.bits == 32) pair(ctx, "CVTDQ2PS", ymm, 0, 1) else pair(ctx, "CVTDQ2PD", ymm, 0, 1);
    }
    if (to.elem_kind == .float) {
        return if (to.bits == 64) pair(ctx, "CVTPS2PD", ymm, 0, 1) else pair(ctx, "CVTPD2PS", ymm, 0, 1);
    }
    if (from.bits == 32) {
        return if (truncating) pair(ctx, "CVTTPS2DQ", ymm, 0, 1) else pair(ctx, "CVTPS2DQ", ymm, 0, 1);
    }
    return if (truncating) pair(ctx, "CVTTPD2DQ", ymm, 0, 1) else pair(ctx, "CVTPD2DQ", ymm, 0, 1);
}

fn emitFlag(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const source = inst.operands[0];
    const ymm = isYmm(ctx, source);
    const out = (try ctx.gprLocation(dst)) orelse .rax;
    try ctx.loadVector(source, 0);

    if (inst.extra.vector.op == .move_mask) {
        switch (ctx.func.vregs[source].ty.bits) {
            8 => try if (ymm) encode.encode_PMOVMSKB_256(ctx.enc, out, 0) else encode.encode_PMOVMSKB(ctx.enc, out, 0),
            32 => try if (ymm) encode.encode_MOVMSKPS_256(ctx.enc, out, 0) else encode.encode_MOVMSKPS(ctx.enc, out, 0),
            64 => try if (ymm) encode.encode_MOVMSKPD_256(ctx.enc, out, 0) else encode.encode_MOVMSKPD(ctx.enc, out, 0),
            else => return error.Unsupported,
        }
    } else {
        try ctx.loadVector(inst.operands[1], 1);
        try pair(ctx, "VPTEST", ymm, 0, 1);
        const condition: encode.Condition = if (inst.extra.vector.op == .test_zero) .e else .b;
        try encode.encode_SETccReg(ctx.enc, condition, out);
        try encode.encode_MOVZX32r8(ctx.enc, out, out);
    }

    if (try ctx.gprLocation(dst) == null) try ctx.storeRaw(dst, out);
}

pub fn emit(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const info = inst.extra.vector;
    const source = inst.operands[0];
    const from = &ctx.func.vregs[source].ty;
    const ymm = from.isYmm();

    switch (info.op) {
        .move_mask, .test_zero, .test_carry => return emitFlag(ctx, inst),
        .abs, .sqrt, .round, .extend_s, .extend_u, .convert, .convert_trunc => {
            try ctx.loadVector(source, 1);
            switch (info.op) {
                .abs => try switch (from.bits) {
                    8 => pair(ctx, "VPABSB", ymm, 0, 1),
                    16 => pair(ctx, "VPABSW", ymm, 0, 1),
                    else => pair(ctx, "VPABSD", ymm, 0, 1),
                },
                .sqrt => try if (from.bits == 32) pair(ctx, "SQRTPS", ymm, 0, 1) else pair(ctx, "SQRTPD", ymm, 0, 1),
                .round => if (ymm) {
                    try if (from.bits == 32)
                        encode.encode_VROUNDPS_256(ctx.enc, 0, 1, info.imm)
                    else
                        encode.encode_VROUNDPD_256(ctx.enc, 0, 1, info.imm);
                } else {
                    try if (from.bits == 32)
                        encode.encode_VROUNDPS(ctx.enc, 0, 1, info.imm)
                    else
                        encode.encode_VROUNDPD(ctx.enc, 0, 1, info.imm);
                },
                .extend_s, .extend_u => {
                    const wide = isYmm(ctx, dst);
                    try emitExtend(ctx, info.op == .extend_s, from.bits, inst.ty.bits, wide);
                },
                else => try emitConvert(ctx, info.op == .convert_trunc, from, &inst.ty),
            }
        },
        .shl_all, .lshr_all, .ashr_all => {
            if (from.bits >= 32 and !(info.op == .ashr_all and from.bits == 64)) {
                if (vector.constantOf(ctx, inst.operands[1])) |amount| {
                    // NOTE: a count past the lane gives the same result from 64 up to any 64-bit number.
                    try ctx.loadVector(source, 0);
                    try emitShiftImmediate(ctx, info.op, from.bits, ymm, @intCast(@min(amount, 255)));
                    return ctx.storeVector(dst, 0);
                }
            }
            try ctx.loadRaw(inst.operands[1], .rax);
            try encode.encode_MOVQGprXmm64(ctx.enc, 1, .rax);
            try ctx.loadVector(source, 0);
            try emitBinary(ctx, info.op, info.imm, from.bits, ymm);
        },
        else => {
            try ctx.loadVector(source, 0);
            try ctx.loadVector(inst.operands[1], 1);
            try emitBinary(ctx, info.op, info.imm, from.bits, ymm);
        },
    }
    try ctx.storeVector(dst, 0);
}
