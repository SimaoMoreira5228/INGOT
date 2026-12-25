const std = @import("std");
const ir = @import("../../../ir/mod.zig");
const encode = @import("aarch64_gen");
const move_imm = @import("../move_imm.zig");
const abi = @import("../abi.zig");
const ct = @import("../types.zig");
const custom_calls = @import("../custom_calls.zig");

const Value = ir.Value;
const Reg = encode.Reg;
const R = encode.Regs;
const Condition = encode.Condition;

pub fn lowerScalar(ctx: anytype, v: *Value) !void {
    switch (v.op) {
        .const_int => try lowerConstInt(ctx, v),
        .const_float => try lowerConstFloat(ctx, v),
        .const_null => try lowerConstNull(ctx, v),
        .add,
        .sub,
        .mul,
        .umulh,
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
        => try lowerIntBinary(ctx, v),
        .fadd, .fsub, .fmul, .fdiv => try lowerFloatBinary(ctx, v),
        .fneg, .fabs => try lowerFloatUnary(ctx, v),
        .icmp => try lowerIcmp(ctx, v),
        .fcmp => try lowerFcmp(ctx, v),
        .sext, .zext, .trunc => try lowerIntCast(ctx, v),
        .bitcast => try lowerBitcast(ctx, v),
        .sitofp, .uitofp => try lowerIntToFloat(ctx, v),
        .fptosi, .fptoui => try lowerFloatToInt(ctx, v),
        .fpext, .fptrunc => try lowerFloatCast(ctx, v),
        .select => try lowerSelect(ctx, v),
        .freeze => try lowerFreeze(ctx, v),
        .ptradd, .ref_derive => try lowerPtrAdd(ctx, v),
        .udiv_safe, .sdiv_safe, .urem_safe, .srem_safe => try lowerIntBinary(ctx, v),
        else => return error.Unsupported,
    }
}

fn lowerConstInt(ctx: anytype, v: *Value) !void {
    if (!v.ty.isInt()) return error.Unsupported;
    const bits = v.ty.bits;
    if (!ct.intWidthValid(bits)) return error.Unsupported;
    const bytes = switch (v.extra) {
        .int_const => |b| b,
        else => return error.Unsupported,
    };
    const raw = ir.intConstToU64(bytes) orelse return error.Unsupported;
    const masked: u64 = if (bits == 64)
        raw
    else
        raw & ((@as(u64, 1) << @intCast(bits)) - 1);
    try move_imm.emit(ctx.enc, R.x9, masked);
    try ctx.storeRegTo(v, R.x9);
}

fn lowerConstFloat(ctx: anytype, v: *Value) !void {
    if (!v.ty.isFloat()) return error.Unsupported;
    if (v.ty.bits != 32 and v.ty.bits != 64) return error.Unsupported;
    const bits = switch (v.extra) {
        .float_const => |raw| raw,
        else => return error.Unsupported,
    };
    const value: u64 = if (v.ty.bits == 32) @as(u32, @truncate(bits)) else bits;
    try move_imm.emit(ctx.enc, R.x9, value);
    try ctx.storeRegTo(v, R.x9);
}

fn lowerConstNull(ctx: anytype, v: *Value) !void {
    if (!v.ty.isPointer()) return error.Unsupported;
    try move_imm.emit(ctx.enc, R.x9, 0);
    try ctx.storeRegTo(v, R.x9);
}

fn lowerIntBinary(ctx: anytype, v: *Value) !void {
    const bits = v.ty.bits;
    if (!ct.intWidthValid(bits)) return error.Unsupported;
    const use_x = bits == 64;
    const lhs = v.operands[0];
    const rhs = v.operands[1];
    try ctx.loadValueToReg(lhs, R.x9);
    try ctx.loadValueToReg(rhs, R.x10);

    switch (v.op) {
        .add => {
            if (use_x) {
                try encode.encode_ADD64rr(ctx.enc, R.x9, R.x9, R.x10);
            } else {
                try encode.encode_ADD32rr(ctx.enc, R.x9, R.x9, R.x10);
            }
        },
        .sub => {
            if (use_x) {
                try encode.encode_SUB64rr(ctx.enc, R.x9, R.x9, R.x10);
            } else {
                try encode.encode_SUB32rr(ctx.enc, R.x9, R.x9, R.x10);
            }
        },
        .umulh => try encode.encode_UMULH(ctx.enc, R.x9, R.x9, R.x10),
        .mul => {
            if (use_x) {
                try encode.encode_MUL64rr(ctx.enc, R.x9, R.x9, R.x10);
            } else {
                try encode.encode_MUL32rr(ctx.enc, R.x9, R.x9, R.x10);
            }
        },
        .and_ => {
            if (use_x) {
                try encode.encode_AND64rr(ctx.enc, R.x9, R.x9, R.x10);
            } else {
                try encode.encode_AND32rr(ctx.enc, R.x9, R.x9, R.x10);
            }
        },
        .or_ => {
            if (use_x) {
                try encode.encode_ORR64rr(ctx.enc, R.x9, R.x9, R.x10);
            } else {
                try encode.encode_ORR32rr(ctx.enc, R.x9, R.x9, R.x10);
            }
        },
        .xor => {
            if (use_x) {
                try encode.encode_EOR64rr(ctx.enc, R.x9, R.x9, R.x10);
            } else {
                try encode.encode_EOR32rr(ctx.enc, R.x9, R.x9, R.x10);
            }
        },
        .shl => {
            if (use_x) {
                try encode.encode_LSL64rr(ctx.enc, R.x9, R.x9, R.x10);
            } else {
                try encode.encode_LSL32rr(ctx.enc, R.x9, R.x9, R.x10);
            }
        },
        .lshr => {
            if (use_x) {
                try encode.encode_LSR64rr(ctx.enc, R.x9, R.x9, R.x10);
            } else {
                try encode.encode_LSR32rr(ctx.enc, R.x9, R.x9, R.x10);
            }
        },
        .ashr => {
            try ctx.signExtend64Reg(R.x9, bits);
            if (use_x) {
                try encode.encode_ASR64rr(ctx.enc, R.x9, R.x9, R.x10);
            } else {
                try encode.encode_ASR32rr(ctx.enc, R.x9, R.x9, R.x10);
            }
        },
        .udiv => {
            if (use_x) {
                try encode.encode_UDIV64rr(ctx.enc, R.x9, R.x9, R.x10);
            } else {
                try encode.encode_UDIV32rr(ctx.enc, R.x9, R.x9, R.x10);
            }
        },
        .urem => {
            try encode.encode_ORR64rr(ctx.enc, R.x11, 31, R.x9);
            if (use_x) {
                try encode.encode_UDIV64rr(ctx.enc, R.x9, R.x9, R.x10);
                try encode.encode_MSUB64rr(ctx.enc, R.x9, R.x9, R.x10, R.x11);
            } else {
                try encode.encode_UDIV32rr(ctx.enc, R.x9, R.x9, R.x10);
                try encode.encode_MSUB32rr(ctx.enc, R.x9, R.x9, R.x10, R.x11);
            }
        },
        .sdiv => {
            try ctx.signExtend64Reg(R.x9, bits);
            try ctx.signExtend64Reg(R.x10, bits);
            if (use_x) {
                try encode.encode_SDIV64rr(ctx.enc, R.x9, R.x9, R.x10);
            } else {
                try encode.encode_SDIV32rr(ctx.enc, R.x9, R.x9, R.x10);
            }
        },
        .srem => {
            try ctx.signExtend64Reg(R.x9, bits);
            try ctx.signExtend64Reg(R.x10, bits);
            try encode.encode_ORR64rr(ctx.enc, R.x11, 31, R.x9);
            if (use_x) {
                try encode.encode_SDIV64rr(ctx.enc, R.x9, R.x9, R.x10);
                try encode.encode_MSUB64rr(ctx.enc, R.x9, R.x9, R.x10, R.x11);
            } else {
                try encode.encode_SDIV32rr(ctx.enc, R.x9, R.x9, R.x10);
                try encode.encode_MSUB32rr(ctx.enc, R.x9, R.x9, R.x10, R.x11);
            }
        },
        .udiv_safe, .urem_safe => {
            const do_div = try ctx.newLabel();
            const done = try ctx.newLabel();
            try ctx.emitCbnz(R.x10, do_div);
            try move_imm.emit(ctx.enc, R.x9, 0);
            try ctx.emitJmp(done);
            try ctx.bindLabel(do_div);
            if (v.op == .urem_safe) {
                try encode.encode_ORR64rr(ctx.enc, R.x11, 31, R.x9);
                if (use_x) {
                    try encode.encode_UDIV64rr(ctx.enc, R.x9, R.x9, R.x10);
                    try encode.encode_MSUB64rr(ctx.enc, R.x9, R.x9, R.x10, R.x11);
                } else {
                    try encode.encode_UDIV32rr(ctx.enc, R.x9, R.x9, R.x10);
                    try encode.encode_MSUB32rr(ctx.enc, R.x9, R.x9, R.x10, R.x11);
                }
            } else {
                if (use_x) {
                    try encode.encode_UDIV64rr(ctx.enc, R.x9, R.x9, R.x10);
                } else {
                    try encode.encode_UDIV32rr(ctx.enc, R.x9, R.x9, R.x10);
                }
            }
            try ctx.bindLabel(done);
        },
        .sdiv_safe, .srem_safe => {
            const do_div = try ctx.newLabel();
            const real_div = try ctx.newLabel();
            const done = try ctx.newLabel();
            try ctx.emitCbnz(R.x10, do_div);
            try move_imm.emit(ctx.enc, R.x9, 0);
            try ctx.emitJmp(done);
            try ctx.bindLabel(do_div);

            try ctx.signExtend64Reg(R.x9, bits);
            try ctx.signExtend64Reg(R.x10, bits);
            const min_shift: u6 = @intCast(bits - 1);
            const min_raw: u64 = @as(u64, 1) << min_shift;
            try move_imm.emit(ctx.enc, R.x12, min_raw);
            if (bits < 64) try ctx.signExtend64Reg(R.x12, bits);
            try encode.encode_CMP64rr(ctx.enc, R.x9, R.x12);
            try ctx.emitBcc(.ne, real_div);
            try move_imm.emit(ctx.enc, R.x13, std.math.maxInt(u64));
            try encode.encode_CMP64rr(ctx.enc, R.x10, R.x13);
            try ctx.emitBcc(.ne, real_div);
            try move_imm.emit(ctx.enc, R.x9, 0);
            try ctx.emitJmp(done);
            try ctx.bindLabel(real_div);

            if (v.op == .srem_safe) {
                try encode.encode_ORR64rr(ctx.enc, R.x11, 31, R.x9);
                if (use_x) {
                    try encode.encode_SDIV64rr(ctx.enc, R.x9, R.x9, R.x10);
                    try encode.encode_MSUB64rr(ctx.enc, R.x9, R.x9, R.x10, R.x11);
                } else {
                    try encode.encode_SDIV32rr(ctx.enc, R.x9, R.x9, R.x10);
                    try encode.encode_MSUB32rr(ctx.enc, R.x9, R.x9, R.x10, R.x11);
                }
            } else {
                if (use_x) {
                    try encode.encode_SDIV64rr(ctx.enc, R.x9, R.x9, R.x10);
                } else {
                    try encode.encode_SDIV32rr(ctx.enc, R.x9, R.x9, R.x10);
                }
            }
            try ctx.bindLabel(done);
        },
        else => return error.Unsupported,
    }

    if (!use_x) try ctx.zeroExtendReg(R.x9, bits);
    try ctx.storeRegTo(v, R.x9);
}

fn lowerFloatBinary(ctx: anytype, v: *Value) !void {
    if (!v.ty.isFloat()) return error.Unsupported;
    if (v.ty.bits != 32 and v.ty.bits != 64) return error.Unsupported;
    const is_f64 = v.ty.bits == 64;
    try ctx.loadFloatToReg(v.operands[0], 0);
    try ctx.loadFloatToReg(v.operands[1], 1);
    switch (v.op) {
        .fadd => if (is_f64) {
            try encode.encode_FADD64rr(ctx.enc, 0, 0, 1);
        } else {
            try encode.encode_FADD32rr(ctx.enc, 0, 0, 1);
        },
        .fsub => if (is_f64) {
            try encode.encode_FSUB64rr(ctx.enc, 0, 0, 1);
        } else {
            try encode.encode_FSUB32rr(ctx.enc, 0, 0, 1);
        },
        .fmul => if (is_f64) {
            try encode.encode_FMUL64rr(ctx.enc, 0, 0, 1);
        } else {
            try encode.encode_FMUL32rr(ctx.enc, 0, 0, 1);
        },
        .fdiv => if (is_f64) {
            try encode.encode_FDIV64rr(ctx.enc, 0, 0, 1);
        } else {
            try encode.encode_FDIV32rr(ctx.enc, 0, 0, 1);
        },
        else => return error.Unsupported,
    }
    try ctx.storeFloatFromReg(v, 0);
}

fn lowerFloatUnary(ctx: anytype, v: *Value) !void {
    if (!v.ty.isFloat()) return error.Unsupported;
    if (v.ty.bits != 32 and v.ty.bits != 64) return error.Unsupported;
    const is_f64 = v.ty.bits == 64;
    try ctx.loadFloatToReg(v.operands[0], 0);
    switch (v.op) {
        .fneg => if (is_f64) {
            try encode.encode_FNEG64(ctx.enc, 0, 0);
        } else {
            try encode.encode_FNEG32(ctx.enc, 0, 0);
        },
        .fabs => if (is_f64) {
            try encode.encode_FABS64(ctx.enc, 0, 0);
        } else {
            try encode.encode_FABS32(ctx.enc, 0, 0);
        },
        else => return error.Unsupported,
    }
    try ctx.storeFloatFromReg(v, 0);
}

fn lowerIcmp(ctx: anytype, v: *Value) !void {
    const pred = switch (v.extra) {
        .cmp => |p| p,
        else => return error.Unsupported,
    };
    const lhs = v.operands[0];
    const rhs = v.operands[1];
    try ctx.loadValueToReg(lhs, R.x9);
    try ctx.loadValueToReg(rhs, R.x10);

    const signed = pred == .slt or pred == .sle or pred == .sgt or pred == .sge;
    if (signed and lhs.ty.isInt()) {
        try ctx.signExtend64Reg(R.x9, lhs.ty.bits);
        try ctx.signExtend64Reg(R.x10, rhs.ty.bits);
    }

    try encode.encode_CMP64rr(ctx.enc, R.x9, R.x10);
    const cond: Condition = switch (pred) {
        .eq => .eq,
        .ne => .ne,
        .ult => .cc,
        .ule => .ls,
        .ugt => .hi,
        .uge => .cs,
        .slt => .lt,
        .sle => .le,
        .sgt => .gt,
        .sge => .ge,
        else => return error.Unsupported,
    };
    try encode.encode_CSET64(ctx.enc, R.x9, encode.invertCondition(cond));
    try ctx.storeRegTo(v, R.x9);
}

fn lowerFcmp(ctx: anytype, v: *Value) !void {
    const pred = switch (v.extra) {
        .cmp => |p| p,
        else => return error.Unsupported,
    };
    const lhs = v.operands[0];
    const rhs = v.operands[1];
    if (!lhs.ty.isFloat()) return error.Unsupported;
    if (lhs.ty.bits != 32 and lhs.ty.bits != 64) return error.Unsupported;
    const is_f64 = lhs.ty.bits == 64;
    try ctx.loadFloatToReg(lhs, 0);
    try ctx.loadFloatToReg(rhs, 1);
    if (is_f64) {
        try encode.encode_FCMP64(ctx.enc, 0, 1);
    } else {
        try encode.encode_FCMP32(ctx.enc, 0, 1);
    }

    switch (pred) {
        .oeq, .eq => try encode.encode_CSET64(ctx.enc, R.x9, encode.invertCondition(.eq)),
        .ne => try encode.encode_CSET64(ctx.enc, R.x9, encode.invertCondition(.ne)),
        .one => {
            try encode.encode_CSET64(ctx.enc, R.x9, encode.invertCondition(.ne));
            try encode.encode_CSET64(ctx.enc, R.x10, encode.invertCondition(.vc));
            try encode.encode_AND64rr(ctx.enc, R.x9, R.x9, R.x10);
        },
        .olt => try encode.encode_CSET64(ctx.enc, R.x9, encode.invertCondition(.mi)),
        .ole => try encode.encode_CSET64(ctx.enc, R.x9, encode.invertCondition(.ls)),
        .ogt => try encode.encode_CSET64(ctx.enc, R.x9, encode.invertCondition(.gt)),
        .oge => try encode.encode_CSET64(ctx.enc, R.x9, encode.invertCondition(.ge)),
        .ord => try encode.encode_CSET64(ctx.enc, R.x9, encode.invertCondition(.vc)),
        .uno => try encode.encode_CSET64(ctx.enc, R.x9, encode.invertCondition(.vs)),
        else => return error.Unsupported,
    }

    try ctx.storeRegTo(v, R.x9);
}

fn lowerIntCast(ctx: anytype, v: *Value) !void {
    const src = v.operands[0];
    try ctx.loadValueToReg(src, R.x9);
    switch (v.op) {
        .sext => try ctx.signExtend64Reg(R.x9, src.ty.bits),
        .zext => {},
        .trunc => {},
        else => return error.Unsupported,
    }
    try ctx.zeroExtendReg(R.x9, v.ty.bits);
    try ctx.storeRegTo(v, R.x9);
}

fn lowerBitcast(ctx: anytype, v: *Value) !void {
    const src = v.operands[0];
    const total_bits = v.ty.totalBits();
    if (src.ty.totalBits() != total_bits) return error.Unsupported;
    if (total_bits != 32 and total_bits != 64) return error.Unsupported;
    try ctx.loadValueToReg(src, R.x9);
    if (total_bits == 32) try ctx.zeroExtendReg(R.x9, 32);
    try ctx.storeRegTo(v, R.x9);
}

fn lowerIntToFloat(ctx: anytype, v: *Value) !void {
    if (!v.ty.isFloat()) return error.Unsupported;
    if (v.ty.bits != 32 and v.ty.bits != 64) return error.Unsupported;
    const src = v.operands[0];
    if (!src.ty.isInt()) return error.Unsupported;
    if (!ct.intWidthValid(src.ty.bits)) return error.Unsupported;
    const dst_f64 = v.ty.bits == 64;
    try ctx.loadValueToReg(src, R.x9);
    switch (v.op) {
        .sitofp => {
            try ctx.signExtend64Reg(R.x9, src.ty.bits);
            if (dst_f64) {
                try encode.encode_SCVTF64(ctx.enc, 0, R.x9);
            } else {
                try encode.encode_SCVTF32(ctx.enc, 0, R.x9);
            }
        },
        .uitofp => {
            if (dst_f64) {
                try encode.encode_UCVTF64(ctx.enc, 0, R.x9);
            } else {
                try encode.encode_UCVTF32(ctx.enc, 0, R.x9);
            }
        },
        else => return error.Unsupported,
    }
    try ctx.storeFloatFromReg(v, 0);
}

fn lowerFloatToInt(ctx: anytype, v: *Value) !void {
    if (!v.ty.isInt()) return error.Unsupported;
    if (!ct.intWidthValid(v.ty.bits)) return error.Unsupported;
    const src = v.operands[0];
    if (!src.ty.isFloat()) return error.Unsupported;
    if (src.ty.bits != 32 and src.ty.bits != 64) return error.Unsupported;
    const src_f64 = src.ty.bits == 64;
    try ctx.loadFloatToReg(src, 0);
    switch (v.op) {
        .fptosi => if (src_f64) {
            try encode.encode_FCVTZSD(ctx.enc, R.x9, 0);
        } else {
            try encode.encode_FCVTZSS(ctx.enc, R.x9, 0);
        },
        .fptoui => if (src_f64) {
            try encode.encode_FCVTZUD(ctx.enc, R.x9, 0);
        } else {
            try encode.encode_FCVTZUS(ctx.enc, R.x9, 0);
        },
        else => return error.Unsupported,
    }
    try ctx.zeroExtendReg(R.x9, v.ty.bits);
    try ctx.storeRegTo(v, R.x9);
}

fn lowerFloatCast(ctx: anytype, v: *Value) !void {
    const src = v.operands[0];
    if (!src.ty.isFloat() or !v.ty.isFloat()) return error.Unsupported;
    if (src.ty.bits != 32 and src.ty.bits != 64) return error.Unsupported;
    if (v.ty.bits != 32 and v.ty.bits != 64) return error.Unsupported;
    try ctx.loadFloatToReg(src, 0);
    switch (v.op) {
        .fpext => {
            if (src.ty.bits != 32 or v.ty.bits != 64) return error.Unsupported;
            try encode.encode_FCVTS2D(ctx.enc, 0, 0);
        },
        .fptrunc => {
            if (src.ty.bits != 64 or v.ty.bits != 32) return error.Unsupported;
            try encode.encode_FCVTD2S(ctx.enc, 0, 0);
        },
        else => return error.Unsupported,
    }
    try ctx.storeFloatFromReg(v, 0);
}

fn lowerSelect(ctx: anytype, v: *Value) !void {
    if (v.ty.isVoid()) return error.Unsupported;
    const cond = v.operands[0];
    const if_true = v.operands[1];
    const if_false = v.operands[2];
    try ctx.loadValueToReg(if_false, R.x9);
    try ctx.loadValueToReg(if_true, R.x10);
    try ctx.loadValueToReg(cond, R.x11);
    try encode.encode_CMP64rr(ctx.enc, R.x11, R.xzr);
    try encode.encode_CSEL64rr(ctx.enc, R.x9, R.x10, R.x9, .ne);
    try ctx.storeRegTo(v, R.x9);
}

fn lowerFreeze(ctx: anytype, v: *Value) !void {
    if (v.ty.isVoid()) return error.Unsupported;
    try ctx.loadValueToReg(v.operands[0], R.x9);
    try ctx.storeRegTo(v, R.x9);
}

fn lowerPtrAdd(ctx: anytype, v: *Value) !void {
    const base = v.operands[0];
    const offset = v.operands[1];
    if (!offset.ty.isInt()) return error.Unsupported;
    if (!ct.intWidthValid(offset.ty.bits)) return error.Unsupported;
    try ctx.loadValueToReg(base, R.x9);
    try ctx.loadValueToReg(offset, R.x10);
    try ctx.signExtend64Reg(R.x10, offset.ty.bits);
    try encode.encode_ADD64rr(ctx.enc, R.x9, R.x9, R.x10);
    try ctx.storeRegTo(v, R.x9);
}

pub fn lowerLoad(ctx: anytype, v: *Value) !void {
    if (v.ty.isVoid()) return error.Unsupported;
    const ptr = v.operands[0];
    try ctx.loadValueToReg(ptr, R.x9);
    switch (v.ty.kind) {
        .int => switch (v.ty.bits) {
            1 => {
                try encode.encode_LDR8rt(ctx.enc, R.x10, R.x9, 0);
                try ctx.zeroExtendReg(R.x10, 1);
            },
            8 => try encode.encode_LDR8rt(ctx.enc, R.x10, R.x9, 0),
            16 => try encode.encode_LDR16rt(ctx.enc, R.x10, R.x9, 0),
            32 => try encode.encode_LDR32rt(ctx.enc, R.x10, R.x9, 0),
            64 => try encode.encode_LDR64rt(ctx.enc, R.x10, R.x9, 0),
            else => return error.Unsupported,
        },
        .ptr, .ref => try encode.encode_LDR64rt(ctx.enc, R.x10, R.x9, 0),
        .float => switch (v.ty.bits) {
            32 => try encode.encode_LDR32rt(ctx.enc, R.x10, R.x9, 0),
            64 => try encode.encode_LDR64rt(ctx.enc, R.x10, R.x9, 0),
            else => return error.Unsupported,
        },
        else => return error.Unsupported,
    }
    try ctx.storeRegTo(v, R.x10);
}

pub fn lowerStore(ctx: anytype, v: *Value) !void {
    const ptr = v.operands[0];
    const value = v.operands[1];
    if (value.ty.isVoid()) return error.Unsupported;
    try ctx.loadValueToReg(ptr, R.x9);
    try ctx.loadValueToReg(value, R.x10);
    switch (value.ty.kind) {
        .int => switch (value.ty.bits) {
            1, 8 => try encode.encode_STR8rt(ctx.enc, R.x10, R.x9, 0),
            16 => try encode.encode_STR16rt(ctx.enc, R.x10, R.x9, 0),
            32 => try encode.encode_STR32rt(ctx.enc, R.x10, R.x9, 0),
            64 => try encode.encode_STR64rt(ctx.enc, R.x10, R.x9, 0),
            else => return error.Unsupported,
        },
        .ptr, .ref => try encode.encode_STR64rt(ctx.enc, R.x10, R.x9, 0),
        .float => switch (value.ty.bits) {
            32 => try encode.encode_STR32rt(ctx.enc, R.x10, R.x9, 0),
            64 => try encode.encode_STR64rt(ctx.enc, R.x10, R.x9, 0),
            else => return error.Unsupported,
        },
        else => return error.Unsupported,
    }
}

pub fn lowerGlobalAddr(ctx: anytype, v: *Value) !void {
    const global = switch (v.extra) {
        .global => |g| g,
        else => return error.Unsupported,
    };
    if (global.name.len == 0) return error.Unsupported;
    const adrp_off = ctx.enc.len();
    try encode.encode_ADRP(ctx.enc, R.x9, 0, 0);
    if (adrp_off > std.math.maxInt(u32)) return error.OutputTooLarge;
    try ctx.relocs.append(ctx.gpa, .{
        .offset = @intCast(adrp_off),
        .symbol = global.name,
        .kind = .adr_prel_pg_hi21,
        .addend = 0,
    });
    const add_off = ctx.enc.len();
    try encode.encode_ADD64ri(ctx.enc, R.x9, R.x9, 0);
    if (add_off > std.math.maxInt(u32)) return error.OutputTooLarge;
    try ctx.relocs.append(ctx.gpa, .{
        .offset = @intCast(add_off),
        .symbol = global.name,
        .kind = .add_abs_lo12_nc,
        .addend = 0,
    });
    try ctx.storeRegTo(v, R.x9);
}

pub fn lowerCheckNull(ctx: anytype, v: *Value) !void {
    const ok = try ctx.newLabel();
    try ctx.loadValueToReg(v.operands[0], R.x9);
    try ctx.emitCbnz(R.x9, ok);
    try ctx.emitTrap(v.trap_code);
    try ctx.bindLabel(ok);
}

pub fn lowerCheckBounds(ctx: anytype, v: *Value) !void {
    const ok = try ctx.newLabel();
    try ctx.loadValueToReg(v.operands[0], R.x9);
    try ctx.loadValueToReg(v.operands[1], R.x10);
    try encode.encode_CMP64rr(ctx.enc, R.x9, R.x10);
    try ctx.emitBcc(.cc, ok);
    try ctx.emitTrap(v.trap_code);
    try ctx.bindLabel(ok);
}

pub fn lowerCall(ctx: anytype, v: *Value) !void {
    const info = switch (v.extra) {
        .call => |c| c,
        else => return error.Unsupported,
    };
    switch (info.cc) {
        .custom => {
            const conv = try abi.resolve(ctx.arena, ctx.func.module, info.cc);
            try custom_calls.lowerCustomCall(ctx, v, info, conv);
            return;
        },
        .c => {},
        else => return error.Unsupported,
    }

    if (info.tail) {
        try custom_calls.lowerCTailCall(ctx, v, info);
        return;
    }

    const arg_values: []*Value = if (info.callee == .indirect) blk: {
        if (v.operands.len == 0) return error.Unsupported;
        break :blk v.operands[1..];
    } else v.operands;
    try custom_calls.loadArgs(ctx, &abi.int_arg_regs, &abi.float_arg_regs, arg_values);

    switch (info.callee) {
        .function => |callee| {
            if (callee.name.len == 0) return error.Unsupported;
            try custom_calls.emitCallSymbol(ctx, callee.name);
        },
        .symbol => |name| {
            if (name.len == 0) return error.Unsupported;
            try custom_calls.emitCallSymbol(ctx, name);
        },
        .indirect => {
            const callee = v.operands[0];
            const target = try custom_calls.selectIndirectReg(
                &abi.int_arg_regs,
                ctx.preserved,
                false,
            );
            try ctx.loadValueToRegScratch(callee, target, R.x30);
            try encode.encode_BLR(ctx.enc, target);
        },
    }

    try custom_calls.storeCResult(ctx, v);
}
