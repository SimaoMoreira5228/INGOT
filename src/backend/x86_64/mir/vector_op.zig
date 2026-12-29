const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const ir = @import("../../../ir/mod.zig");
const types = @import("../../../ir/types.zig");
const encode = @import("x86_64_gen");
const vector = @import("vector.zig");

const Type = types.Type;

pub fn nativeAvx2(_: ir.TargetFeatures, op: ir.VectorOp, operand: *const Type, result: *const Type) bool {
    for ([_]*const Type{ operand, result }) |ty| {
        if (ty.isVector() and ty.totalBits() != 128 and ty.totalBits() != 256) return false;
    }
    if (op == .clmul) return operand.totalBits() == 128;
    return op != .permute or operand.totalBits() == 256;
}

pub fn nativeSse(features: ir.TargetFeatures, op: ir.VectorOp, operand: *const Type, result: *const Type) bool {
    if (operand.totalBits() != 128) return false;
    if (result.isVector() and result.totalBits() != 128) return false;
    const bits = operand.elem.?.bits;
    const has = features.closed();
    return switch (op) {
        .add_sat_s, .add_sat_u, .sub_sat_s, .sub_sat_u, .avg_u, .mul_high_s, .mul_high_u => true,
        .min_s, .max_s => bits == 16 or has.sse41,
        .min_u, .max_u => bits == 8 or has.sse41,
        .shuffle_bytes, .abs, .sign, .mul_round_s, .mul_add_bytes => has.ssse3,
        .mul_even_s, .round => has.sse41,
        .fmin, .fmax, .sqrt, .move_mask => true,
        .pack_s, .clmul => true,
        .pack_u => bits == 16 or has.sse41,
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

// NOTE: the three-operand form under VEX, else the legacy one, which overwrites its first operand.
fn either(ctx: anytype, comptime name: []const u8, ymm: bool, out: u8, first: u8, second: u8) !void {
    if (ctx.enc.vex) return triple(ctx, "V" ++ name, ymm, out, first, second);
    return @call(.auto, @field(encode, "encode_" ++ name), .{ ctx.enc, out, second });
}

fn unary(ctx: anytype, comptime name: []const u8, ymm: bool, out: u8, held: u8) !void {
    if (ctx.enc.vex) return pair(ctx, "V" ++ name, ymm, out, held);
    return @call(.auto, @field(encode, "encode_" ++ name), .{ ctx.enc, out, held });
}

fn both(ctx: anytype, comptime name: []const u8, ymm: bool, out: u8, first: u8, second: anytype) !void {
    const rest = if (@TypeOf(second) == u8) .{second} else second;
    if (!ctx.enc.vex) {
        if (ymm) unreachable;
        return @call(.auto, @field(encode, "encode_" ++ name), .{ ctx.enc, out } ++ rest);
    }
    switch (ymm) {
        inline else => |wide| {
            const form = "encode_" ++ name ++ "_from" ++ if (wide) "_256" else "";
            return @call(.auto, @field(encode, form), .{ ctx.enc, out, first } ++ rest);
        },
    }
}

fn emitBinary(
    ctx: anytype,
    op: ir.VectorOp,
    imm: u8,
    bits: u16,
    ymm: bool,
    out: u8,
    first: u8,
    other: u8,
) !void {
    const byte = bits == 8;
    const word = bits == 16;
    switch (op) {
        .add_sat_s => try if (byte) both(ctx, "PADDSB", ymm, out, first, other) else both(ctx, "PADDSW", ymm, out, first, other),
        .add_sat_u => try if (byte) both(ctx, "PADDUSB", ymm, out, first, other) else both(ctx, "PADDUSW", ymm, out, first, other),
        .sub_sat_s => try if (byte) both(ctx, "PSUBSB", ymm, out, first, other) else both(ctx, "PSUBSW", ymm, out, first, other),
        .sub_sat_u => try if (byte) both(ctx, "PSUBUSB", ymm, out, first, other) else both(ctx, "PSUBUSW", ymm, out, first, other),
        .avg_u => try if (byte) both(ctx, "PAVGB", ymm, out, first, other) else both(ctx, "PAVGW", ymm, out, first, other),
        .mul_high_s => try both(ctx, "PMULHW", ymm, out, first, other),
        .mul_high_u => try both(ctx, "PMULHUW", ymm, out, first, other),
        .mul_round_s => try either(ctx, "PMULHRSW", ymm, out, first, other),
        .min_s => if (word)
            try both(ctx, "PMINSW", ymm, out, first, other)
        else if (byte)
            try either(ctx, "PMINSB", ymm, out, first, other)
        else
            try either(ctx, "PMINSD", ymm, out, first, other),
        .max_s => if (word)
            try both(ctx, "PMAXSW", ymm, out, first, other)
        else if (byte)
            try either(ctx, "PMAXSB", ymm, out, first, other)
        else
            try either(ctx, "PMAXSD", ymm, out, first, other),
        .min_u => if (byte)
            try both(ctx, "PMINUB", ymm, out, first, other)
        else if (word)
            try either(ctx, "PMINUW", ymm, out, first, other)
        else
            try either(ctx, "PMINUD", ymm, out, first, other),
        .max_u => if (byte)
            try both(ctx, "PMAXUB", ymm, out, first, other)
        else if (word)
            try either(ctx, "PMAXUW", ymm, out, first, other)
        else
            try either(ctx, "PMAXUD", ymm, out, first, other),
        .sign => if (byte)
            try either(ctx, "PSIGNB", ymm, out, first, other)
        else if (word)
            try either(ctx, "PSIGNW", ymm, out, first, other)
        else
            try either(ctx, "PSIGND", ymm, out, first, other),
        .shuffle_bytes => try either(ctx, "PSHUFB", ymm, out, first, other),
        // NOTE: an immediate of zero takes the low lane of each operand.
        .clmul => try both(ctx, "PCLMULQDQ", ymm, out, first, .{ other, @as(u8, 0) }),
        .permute => try triple(ctx, "VPERMD", ymm, out, other, first),
        .shl_each => try if (bits == 32) triple(ctx, "VPSLLVD", ymm, out, first, other) else triple(ctx, "VPSLLVQ", ymm, out, first, other),
        .lshr_each => try if (bits == 32) triple(ctx, "VPSRLVD", ymm, out, first, other) else triple(ctx, "VPSRLVQ", ymm, out, first, other),
        .ashr_each => try triple(ctx, "VPSRAVD", ymm, out, first, other),
        .fmin => try if (bits == 32) both(ctx, "MINPS", ymm, out, first, other) else both(ctx, "MINPD", ymm, out, first, other),
        .fmax => try if (bits == 32) both(ctx, "MAXPS", ymm, out, first, other) else both(ctx, "MAXPD", ymm, out, first, other),
        .fcompare => if (ymm) {
            try if (bits == 32) both(ctx, "CMPPS", true, out, first, .{ other, imm }) else both(ctx, "CMPPD", true, out, first, .{ other, imm });
        } else {
            try if (bits == 32) both(ctx, "CMPPS", false, out, first, .{ other, imm }) else both(ctx, "CMPPD", false, out, first, .{ other, imm });
        },
        .pack_s => try if (word) both(ctx, "PACKSSWB", ymm, out, first, other) else both(ctx, "PACKSSDW", ymm, out, first, other),
        .pack_u => try if (word) both(ctx, "PACKUSWB", ymm, out, first, other) else either(ctx, "PACKUSDW", ymm, out, first, other),
        .mul_add_words => try both(ctx, "PMADDWD", ymm, out, first, other),
        .mul_add_bytes => try either(ctx, "PMADDUBSW", ymm, out, first, other),
        .mul_even_s => try either(ctx, "PMULDQ", ymm, out, first, other),
        .mul_even_u => try both(ctx, "PMULUDQ", ymm, out, first, other),
        .sum_abs_diff => try both(ctx, "PSADBW", ymm, out, first, other),
        .shl_all => try if (word)
            both(ctx, "PSLLWrr", ymm, out, first, other)
        else if (bits == 32)
            both(ctx, "PSLLDrr", ymm, out, first, other)
        else
            both(ctx, "PSLLQrr", ymm, out, first, other),
        .lshr_all => try if (word)
            both(ctx, "PSRLWrr", ymm, out, first, other)
        else if (bits == 32)
            both(ctx, "PSRLDrr", ymm, out, first, other)
        else
            both(ctx, "PSRLQrr", ymm, out, first, other),
        .ashr_all => try if (word) both(ctx, "PSRAWrr", ymm, out, first, other) else both(ctx, "PSRADrr", ymm, out, first, other),
        else => return error.Unsupported,
    }
}

fn emitShiftImmediate(
    ctx: anytype,
    op: ir.VectorOp,
    bits: u16,
    ymm: bool,
    out: u8,
    first: u8,
    amount: u8,
) !void {
    const wide = bits == 64;
    switch (op) {
        .shl_all => try if (wide) both(ctx, "PSLLQimm", ymm, out, first, amount) else both(ctx, "PSLLDimm", ymm, out, first, amount),
        .lshr_all => try if (wide) both(ctx, "PSRLQimm", ymm, out, first, amount) else both(ctx, "PSRLDimm", ymm, out, first, amount),
        .ashr_all => try both(ctx, "PSRADimm", ymm, out, first, amount),
        else => unreachable,
    }
}

fn emitExtend(
    ctx: anytype,
    signed: bool,
    from: u16,
    to: u16,
    ymm: bool,
    out: u8,
    held: u8,
) !void {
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
        .bw => try if (signed) pair(ctx, "VPMOVSXBW", ymm, out, held) else pair(ctx, "VPMOVZXBW", ymm, out, held),
        .bd => try if (signed) pair(ctx, "VPMOVSXBD", ymm, out, held) else pair(ctx, "VPMOVZXBD", ymm, out, held),
        .bq => try if (signed) pair(ctx, "VPMOVSXBQ", ymm, out, held) else pair(ctx, "VPMOVZXBQ", ymm, out, held),
        .wd => try if (signed) pair(ctx, "VPMOVSXWD", ymm, out, held) else pair(ctx, "VPMOVZXWD", ymm, out, held),
        .wq => try if (signed) pair(ctx, "VPMOVSXWQ", ymm, out, held) else pair(ctx, "VPMOVZXWQ", ymm, out, held),
        .dq => try if (signed) pair(ctx, "VPMOVSXDQ", ymm, out, held) else pair(ctx, "VPMOVZXDQ", ymm, out, held),
    }
}

fn emitConvert(
    ctx: anytype,
    truncating: bool,
    from: *const mir.MirType,
    to: *const mir.MirType,
    out: u8,
    held: u8,
) !void {
    const ymm = from.isYmm() or to.isYmm();
    const from_float = from.elem_kind == .float;
    if (!from_float) {
        return if (to.bits == 32) pair(ctx, "CVTDQ2PS", ymm, out, held) else pair(ctx, "CVTDQ2PD", ymm, out, held);
    }
    if (to.elem_kind == .float) {
        return if (to.bits == 64) pair(ctx, "CVTPS2PD", ymm, out, held) else pair(ctx, "CVTPD2PS", ymm, out, held);
    }
    if (from.bits == 32) {
        return if (truncating) pair(ctx, "CVTTPS2DQ", ymm, out, held) else pair(ctx, "CVTPS2DQ", ymm, out, held);
    }
    return if (truncating) pair(ctx, "CVTTPD2DQ", ymm, out, held) else pair(ctx, "CVTPD2DQ", ymm, out, held);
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

fn countIsImmediate(op: ir.VectorOp, bits: u16) bool {
    return bits >= 32 and !(op == .ashr_all and bits == 64);
}

// NOTE: constants that only shifts with an immediate form read, which need no register.
pub fn unreadConstants(ctx: anytype, use_counts: []const u32) !std.DynamicBitSetUnmanaged {
    const vregs = ctx.func.vregs;
    const taken = try ctx.arena.alloc(u32, vregs.len);
    @memset(taken, 0);
    var unread = try std.DynamicBitSetUnmanaged.initEmpty(ctx.arena, vregs.len);
    for (ctx.func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .vector_op) continue;
            switch (inst.extra.vector.op) {
                .shl_all, .lshr_all, .ashr_all => {},
                else => continue,
            }
            if (!countIsImmediate(inst.extra.vector.op, vregs[inst.operands[0]].ty.bits)) continue;
            const count = inst.operands[1];
            if (vector.constantOf(ctx, count) == null) continue;
            taken[count] += 1;
            if (taken[count] == use_counts[count]) unread.set(count);
        }
    }
    return unread;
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
            const out = try vector.outputRegister(ctx, dst);
            const held = try vector.inputRegister(ctx, source, 1);
            switch (info.op) {
                .abs => try switch (from.bits) {
                    8 => unary(ctx, "PABSB", ymm, out, held),
                    16 => unary(ctx, "PABSW", ymm, out, held),
                    else => unary(ctx, "PABSD", ymm, out, held),
                },
                .sqrt => try if (from.bits == 32)
                    pair(ctx, "SQRTPS", ymm, out, held)
                else
                    pair(ctx, "SQRTPD", ymm, out, held),
                .round => if (ymm) {
                    try if (from.bits == 32)
                        encode.encode_VROUNDPS_256(ctx.enc, out, held, info.imm)
                    else
                        encode.encode_VROUNDPD_256(ctx.enc, out, held, info.imm);
                } else if (!ctx.enc.vex) {
                    try if (from.bits == 32)
                        encode.encode_ROUNDPS(ctx.enc, out, held, info.imm)
                    else
                        encode.encode_ROUNDPD(ctx.enc, out, held, info.imm);
                } else {
                    try if (from.bits == 32)
                        encode.encode_VROUNDPS(ctx.enc, out, held, info.imm)
                    else
                        encode.encode_VROUNDPD(ctx.enc, out, held, info.imm);
                },
                .extend_s, .extend_u => {
                    const wide = vector.isYmm(ctx, dst);
                    try emitExtend(ctx, info.op == .extend_s, from.bits, inst.ty.bits, wide, out, held);
                },
                else => try emitConvert(ctx, info.op == .convert_trunc, from, &inst.ty, out, held),
            }
            return ctx.storeVector(dst, out);
        },
        .shl_all, .lshr_all, .ashr_all => {
            if (countIsImmediate(info.op, from.bits)) {
                if (vector.constantOf(ctx, inst.operands[1])) |amount| {
                    // NOTE: a count past the lane gives the same result from 64 up to any 64-bit number.
                    const out = try vector.outputRegister(ctx, dst);
                    const first = try vector.firstSource(ctx, source, out);
                    const count: u8 = @intCast(@min(amount, 255));
                    try emitShiftImmediate(ctx, info.op, from.bits, ymm, out, first, count);
                    return ctx.storeVector(dst, out);
                }
            }
            try ctx.loadRaw(inst.operands[1], .rax);
            try encode.encode_MOVQGprXmm64(ctx.enc, 1, .rax);
            const out = try vector.outputRegister(ctx, dst);
            const first = try vector.firstSource(ctx, source, out);
            try emitBinary(ctx, info.op, info.imm, from.bits, ymm, out, first, 1);
            return ctx.storeVector(dst, out);
        },
        else => {
            const out = try vector.outputRegister(ctx, dst);
            if (info.op == .shuffle_bytes) {
                if (try vector.memoryOperand(ctx, inst.operands[1])) |mask| {
                    const held = try vector.inputRegister(ctx, source, out);
                    try if (ymm)
                        encode.encode_VPSHUFBrm_256(ctx.enc, out, held, mask)
                    else
                        encode.encode_VPSHUFBrm(ctx.enc, out, held, mask);
                    return ctx.storeVector(dst, out);
                }
            }
            const held = try vector.sources(ctx, source, inst.operands[1], out, false);
            try emitBinary(ctx, info.op, info.imm, from.bits, ymm, out, held.first, held.second);
            return ctx.storeVector(dst, out);
        },
    }
}
