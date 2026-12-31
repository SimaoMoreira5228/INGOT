const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const narrow = @import("../../../mir/narrow.zig");
const encode = @import("aarch64_gen");
const move_imm = @import("../move_imm.zig");
const mir_isel = @import("isel.zig");
const mir_memory = @import("memory.zig");
const mir_call = @import("call.zig");
const mir_float = @import("float.zig");
const mir_gc = @import("gc.zig");
const mir_atomic = @import("atomic.zig");
const mir_bit = @import("bit.zig");
const mir_vector = @import("vector.zig");

const R = encode.Regs;

fn intWidth(bits: u16) !u16 {
    return switch (bits) {
        1, 8, 16, 32 => 32,
        64 => 64,
        else => error.Unsupported,
    };
}

fn immediateValue(bits: u16, imm: u64) u64 {
    if (bits >= 64) return imm;
    const mask: u64 = (@as(u64, 1) << @intCast(bits)) - 1;
    return imm & mask;
}

fn emitIntOp(ctx: anytype, id: encode.InstId, rd: encode.Reg, rn: encode.Reg, rm: encode.Reg) !void {
    switch (id) {
        .ADD64rr => try encode.encode_ADD64rr(ctx.enc, rd, rn, rm),
        .ADD32rr => try encode.encode_ADD32rr(ctx.enc, rd, rn, rm),
        .SUB64rr => try encode.encode_SUB64rr(ctx.enc, rd, rn, rm),
        .SUB32rr => try encode.encode_SUB32rr(ctx.enc, rd, rn, rm),
        .AND64rr => try encode.encode_AND64rr(ctx.enc, rd, rn, rm),
        .AND32rr => try encode.encode_AND32rr(ctx.enc, rd, rn, rm),
        .ORR64rr => try encode.encode_ORR64rr(ctx.enc, rd, rn, rm),
        .ORR32rr => try encode.encode_ORR32rr(ctx.enc, rd, rn, rm),
        .EOR64rr => try encode.encode_EOR64rr(ctx.enc, rd, rn, rm),
        .EOR32rr => try encode.encode_EOR32rr(ctx.enc, rd, rn, rm),
        .MUL64rr => try encode.encode_MUL64rr(ctx.enc, rd, rn, rm),
        .MUL32rr => try encode.encode_MUL32rr(ctx.enc, rd, rn, rm),
        .LSL64rr => try encode.encode_LSL64rr(ctx.enc, rd, rn, rm),
        .LSL32rr => try encode.encode_LSL32rr(ctx.enc, rd, rn, rm),
        .LSR64rr => try encode.encode_LSR64rr(ctx.enc, rd, rn, rm),
        .LSR32rr => try encode.encode_LSR32rr(ctx.enc, rd, rn, rm),
        .ASR64rr => try encode.encode_ASR64rr(ctx.enc, rd, rn, rm),
        .ASR32rr => try encode.encode_ASR32rr(ctx.enc, rd, rn, rm),
        else => return error.Unsupported,
    }
}

fn intOpId(op: mir.Op, bits: u16) !encode.InstId {
    const width = try intWidth(bits);
    const expected: []const encode.InstId = switch (op) {
        .add => if (width == 64) &.{.ADD64rr} else &.{.ADD32rr},
        .sub => if (width == 64) &.{.SUB64rr} else &.{.SUB32rr},
        .mul => if (width == 64) &.{.MUL64rr} else &.{.MUL32rr},
        .and_ => if (width == 64) &.{.AND64rr} else &.{.AND32rr},
        .or_ => if (width == 64) &.{.ORR64rr} else &.{.ORR32rr},
        .xor => if (width == 64) &.{.EOR64rr} else &.{.EOR32rr},
        .shl => if (width == 64) &.{.LSL64rr} else &.{.LSL32rr},
        .lshr => if (width == 64) &.{.LSR64rr} else &.{.LSR32rr},
        .ashr => if (width == 64) &.{.ASR64rr} else &.{.ASR32rr},
        else => return error.Unsupported,
    };
    return mir_isel.requirePattern(op, width, null, expected);
}

fn isShift(op: mir.Op) bool {
    return op == .shl or op == .lshr or op == .ashr;
}

fn finishIntResult(ctx: anytype, dst: mir.VReg, bits: u16, out_reg: encode.Reg) !void {
    if (bits < 32) {
        try ctx.canonicalizeReg(out_reg, bits);
    }
    if (try ctx.gprLocation(dst) == null) {
        try ctx.storeRaw(dst, out_reg);
    }
}

fn emitIntImmediate(ctx: anytype, inst: mir.Inst, id: encode.InstId) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const bits = inst.ty.bits;
    const lhs = inst.operands[0];
    const out_reg: encode.Reg = (try ctx.gprLocation(dst)) orelse R.x16;
    var rn: encode.Reg = undefined;

    if (isShift(inst.op) and inst.op == .ashr and bits < 64) {
        try ctx.loadRaw(lhs, R.x16);
        try ctx.signExtend64(R.x16, bits);
        rn = R.x16;
    } else if (try ctx.gprLocation(lhs)) |lreg| {
        rn = lreg;
    } else {
        try ctx.loadRaw(lhs, out_reg);
        rn = out_reg;
    }

    move_imm.emit(ctx.enc, R.x17, immediateValue(bits, inst.imm)) catch return error.InvalidImmediate;
    try emitIntOp(ctx, id, out_reg, rn, R.x17);
    const result_bits: u16 = if (narrow.keepsZeroExtension(inst)) 64 else bits;
    try finishIntResult(ctx, dst, result_bits, out_reg);
}

fn emitIntRegister(ctx: anytype, inst: mir.Inst, id: encode.InstId) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const bits = inst.ty.bits;
    const lhs = inst.operands[0];
    const rhs = inst.operands[1];
    const out_reg: encode.Reg = (try ctx.gprLocation(dst)) orelse R.x16;
    var lreg: encode.Reg = undefined;
    var rreg: encode.Reg = undefined;

    if (inst.op == .ashr and bits < 64) {
        try ctx.loadGprWithScratch(lhs, R.x16, R.x8);
        try ctx.signExtend64(R.x16, bits);
        lreg = R.x16;
        if (try ctx.gprLocation(rhs)) |r| {
            rreg = r;
        } else {
            try ctx.loadGprWithScratch(rhs, R.x17, R.x8);
            rreg = R.x17;
        }
    } else {
        if (try ctx.gprLocation(lhs)) |l| {
            lreg = l;
        } else {
            try ctx.loadGprWithScratch(lhs, R.x16, R.x8);
            lreg = R.x16;
        }
        if (try ctx.gprLocation(rhs)) |r| {
            rreg = r;
        } else {
            try ctx.loadGprWithScratch(rhs, R.x17, R.x8);
            rreg = R.x17;
        }
    }

    try emitIntOp(ctx, id, out_reg, lreg, rreg);
    const result_bits: u16 = if (narrow.keepsZeroExtension(inst)) 64 else bits;
    try finishIntResult(ctx, dst, result_bits, out_reg);
}

fn minSigned64(bits: u16) u64 {
    if (bits >= 64) return 0x8000000000000000;
    const raw: u64 = @as(u64, 1) << @intCast(bits - 1);
    const shift: u6 = @intCast(64 - bits);
    return @bitCast(@as(i64, @bitCast(raw << shift)) >> shift);
}

fn emitDiv(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const bits = inst.ty.bits;
    if (bits != 1 and bits != 8 and bits != 16 and bits != 32 and bits != 64) {
        return error.Unsupported;
    }
    const signed = inst.op == .sdiv or inst.op == .srem or
        inst.op == .sdiv_safe or inst.op == .srem_safe;
    const is_rem = inst.op == .urem or inst.op == .srem or
        inst.op == .urem_safe or inst.op == .srem_safe;
    const is_safe = inst.op == .udiv_safe or inst.op == .sdiv_safe or
        inst.op == .urem_safe or inst.op == .srem_safe;

    const lhs = inst.operands[0];
    const rhs = inst.operands[1];
    try ctx.loadGprWithScratch(lhs, R.x16, R.x8);
    try ctx.loadGprWithScratch(rhs, R.x17, R.x8);
    if (signed) {
        try ctx.signExtend64(R.x16, bits);
        try ctx.signExtend64(R.x17, bits);
    }

    const do_div = if (is_safe) try ctx.newLabel() else 0;
    const done = if (is_safe) try ctx.newLabel() else 0;

    if (is_safe) {
        try ctx.emitCbnz(R.x17, do_div);
        move_imm.emit(ctx.enc, R.x8, 0) catch return error.InvalidImmediate;
        try ctx.emitJmp(done);
        try ctx.bindLabel(do_div);
        if (signed) {
            const real_div = try ctx.newLabel();
            move_imm.emit(ctx.enc, R.x8, minSigned64(bits)) catch return error.InvalidImmediate;
            try encode.encode_CMP64rr(ctx.enc, R.x16, R.x8);
            try ctx.emitBcc(.ne, real_div);
            move_imm.emit(ctx.enc, R.x8, std.math.maxInt(u64)) catch return error.InvalidImmediate;
            try encode.encode_CMP64rr(ctx.enc, R.x17, R.x8);
            try ctx.emitBcc(.ne, real_div);
            move_imm.emit(ctx.enc, R.x8, 0) catch return error.InvalidImmediate;
            try ctx.emitJmp(done);
            try ctx.bindLabel(real_div);
        }
    }

    if (signed) {
        try encode.encode_SDIV64rr(ctx.enc, R.x8, R.x16, R.x17);
    } else {
        try encode.encode_UDIV64rr(ctx.enc, R.x8, R.x16, R.x17);
    }
    if (is_rem) {
        try encode.encode_MSUB64rr(ctx.enc, R.x8, R.x8, R.x17, R.x16);
    }
    if (is_safe) {
        try ctx.bindLabel(done);
    }

    if (!narrow.keepsZeroExtension(inst)) try ctx.canonicalizeReg(R.x8, bits);
    if (try ctx.gprLocation(dst)) |dreg| {
        try ctx.emitMoveGpr(dreg, R.x8);
    } else {
        try ctx.storeRaw(dst, R.x8);
    }
}

fn emitRotate(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const bits = inst.ty.bits;
    if (bits != 32 and bits != 64) return error.Unsupported;
    if (inst.operands.len != 1 or inst.imm_operand != .rhs) return error.Unsupported;
    const amount = inst.imm & (bits - 1);
    if (amount == 0) {
        var move = inst;
        move.op = .mov;
        move.imm = 0;
        move.imm_operand = .none;
        return emitMove(ctx, move);
    }

    const src = inst.operands[0];
    const out_reg: encode.Reg = (try ctx.gprLocation(dst)) orelse R.x16;
    try ctx.loadRaw(src, out_reg);
    const lsb: u6 = @intCast(bits - amount);
    if (bits == 32) {
        _ = try mir_isel.requireInst(.EXTR32rr);
        try encode.encode_EXTR32rr(ctx.enc, out_reg, out_reg, out_reg, lsb);
    } else {
        _ = try mir_isel.requireInst(.EXTR64rr);
        try encode.encode_EXTR64rr(ctx.enc, out_reg, out_reg, out_reg, lsb);
    }
    if (try ctx.gprLocation(dst) == null) {
        try ctx.storeRaw(dst, out_reg);
    }
}

fn emitHighProduct(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    try ctx.loadRaw(inst.operands[0], R.x16);
    try ctx.loadRaw(inst.operands[1], R.x17);
    _ = try mir_isel.requireInst(.UMULH);
    try encode.encode_UMULH(ctx.enc, R.x16, R.x16, R.x17);
    try ctx.storeRaw(dst, R.x16);
}

fn emitIntBinary(ctx: anytype, inst: mir.Inst) !void {
    if (inst.op == .udiv or inst.op == .sdiv or inst.op == .urem or inst.op == .srem or
        inst.op == .udiv_safe or inst.op == .sdiv_safe or inst.op == .urem_safe or inst.op == .srem_safe)
    {
        return emitDiv(ctx, inst);
    }
    const id = try intOpId(inst.op, inst.ty.bits);
    if (inst.imm_operand == .rhs) {
        return emitIntImmediate(ctx, inst, id);
    }
    return emitIntRegister(ctx, inst, id);
}

fn intPredCondition(pred: mir.CmpPred) !encode.Condition {
    return switch (pred) {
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
        else => error.Unsupported,
    };
}

pub fn emitIcmpFlags(ctx: anytype, inst: mir.Inst) !encode.Condition {
    const pred = switch (inst.extra) {
        .cmp => |p| p,
        else => return error.Unsupported,
    };
    _ = try mir_isel.requireOpName("icmp.eq.i64", 2, &.{.CMP64rr});
    const lhs = inst.operands[0];
    const lhs_ty = ctx.func.vregs[lhs].ty;
    const signed = pred == .slt or pred == .sle or pred == .sgt or pred == .sge;
    const narrow_signed = signed and lhs_ty.kind == .int and lhs_ty.bits < 64;

    if (inst.imm_operand == .rhs) {
        if (narrow_signed) {
            try ctx.loadGprWithScratch(lhs, R.x16, R.x8);
            try ctx.signExtend64(R.x16, lhs_ty.bits);
            move_imm.emit(ctx.enc, R.x17, inst.imm) catch return error.InvalidImmediate;
            try encode.encode_CMP64rr(ctx.enc, R.x16, R.x17);
        } else {
            move_imm.emit(ctx.enc, R.x17, inst.imm) catch return error.InvalidImmediate;
            if (try ctx.gprLocation(lhs)) |lreg| {
                try encode.encode_CMP64rr(ctx.enc, lreg, R.x17);
            } else {
                try ctx.loadGprWithScratch(lhs, R.x16, R.x8);
                try encode.encode_CMP64rr(ctx.enc, R.x16, R.x17);
            }
        }
    } else {
        const rhs = inst.operands[1];
        if (narrow_signed) {
            try ctx.loadGprWithScratch(lhs, R.x16, R.x8);
            try ctx.loadGprWithScratch(rhs, R.x17, R.x8);
            try ctx.signExtend64(R.x16, lhs_ty.bits);
            try ctx.signExtend64(R.x17, ctx.func.vregs[rhs].ty.bits);
            try encode.encode_CMP64rr(ctx.enc, R.x16, R.x17);
        } else if (try ctx.gprLocation(lhs)) |lreg| {
            if (try ctx.gprLocation(rhs)) |rreg| {
                try encode.encode_CMP64rr(ctx.enc, lreg, rreg);
            } else {
                try ctx.loadGprWithScratch(rhs, R.x17, R.x8);
                try encode.encode_CMP64rr(ctx.enc, lreg, R.x17);
            }
        } else if (try ctx.gprLocation(rhs)) |rreg| {
            try ctx.loadGprWithScratch(lhs, R.x16, R.x8);
            try encode.encode_CMP64rr(ctx.enc, R.x16, rreg);
        } else {
            try ctx.loadGprWithScratch(lhs, R.x16, R.x8);
            try ctx.loadGprWithScratch(rhs, R.x17, R.x8);
            try encode.encode_CMP64rr(ctx.enc, R.x16, R.x17);
        }
    }
    return intPredCondition(pred);
}

fn emitIcmp(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const cond = try emitIcmpFlags(ctx, inst);
    const out_reg: encode.Reg = (try ctx.gprLocation(dst)) orelse R.x16;
    try ctx.emitCset(out_reg, cond);
    if (try ctx.gprLocation(dst) == null) {
        try ctx.storeRaw(dst, out_reg);
    }
}

fn emitMove(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    if (dst == src) return;
    if (inst.ty.isFloat()) {
        if (try ctx.fprLocation(dst)) |dreg| {
            try ctx.loadFloat(src, dreg);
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
    try ctx.loadRaw(src, R.x16);
    try ctx.storeRaw(dst, R.x16);
}

fn emitConstInt(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    if (try ctx.gprLocation(dst)) |dreg| {
        move_imm.emit(ctx.enc, dreg, inst.imm) catch return error.InvalidImmediate;
        return;
    }
    move_imm.emit(ctx.enc, R.x16, inst.imm) catch return error.InvalidImmediate;
    try ctx.storeRaw(dst, R.x16);
}

fn emitConstFloat(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    move_imm.emit(ctx.enc, R.x16, inst.imm) catch return error.InvalidImmediate;
    try ctx.storeRaw(dst, R.x16);
}

fn emitIntCast(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const src_bits = ctx.func.vregs[src].ty.bits;
    const out_reg: encode.Reg = (try ctx.gprLocation(dst)) orelse R.x16;
    try ctx.loadRaw(src, out_reg);
    switch (inst.op) {
        .sext => {
            try ctx.signExtend64(out_reg, src_bits);
            try ctx.canonicalizeReg(out_reg, inst.ty.bits);
        },
        .zext => {},
        .trunc => if (!inst.drops_zeros) {
            try ctx.canonicalizeReg(out_reg, inst.ty.bits);
        },
        else => return error.Unsupported,
    }
    if (try ctx.gprLocation(dst) == null) {
        try ctx.storeRaw(dst, out_reg);
    }
}

fn emitBitcast(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    if (try ctx.gprLocation(dst)) |dreg| {
        try ctx.loadRaw(src, dreg);
        return;
    }
    try ctx.loadRaw(src, R.x16);
    try ctx.storeRaw(dst, R.x16);
}

fn emitSelect(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const cond = inst.operands[0];
    const if_true = inst.operands[1];
    const if_false = inst.operands[2];

    if (inst.ty.isFloat()) {
        try ctx.loadRawWithScratch(if_true, R.x16, R.x0);
        try ctx.loadRawWithScratch(if_false, R.x17, R.x0);
        try ctx.loadRawWithScratch(cond, R.x8, R.x0);
        try encode.encode_CMP64rr(ctx.enc, R.x8, R.xzr);
        try encode.encode_CSEL64rr(ctx.enc, R.x16, R.x16, R.x17, .ne);
        try ctx.storeRaw(dst, R.x16);
        return;
    }

    try ctx.loadRaw(cond, R.x8);
    const true_reg: encode.Reg = if (try ctx.gprLocation(if_true)) |r| r else blk: {
        try ctx.loadGprWithScratch(if_true, R.x16, R.x0);
        break :blk R.x16;
    };
    const false_reg: encode.Reg = if (try ctx.gprLocation(if_false)) |r| r else blk: {
        try ctx.loadGprWithScratch(if_false, R.x17, R.x0);
        break :blk R.x17;
    };
    const out_reg: encode.Reg = (try ctx.gprLocation(dst)) orelse R.x16;
    try encode.encode_CMP64rr(ctx.enc, R.x8, R.xzr);
    const is64 = inst.ty.kind == .ptr or inst.ty.kind == .ref or inst.ty.bits == 64;
    if (is64) {
        try encode.encode_CSEL64rr(ctx.enc, out_reg, true_reg, false_reg, .ne);
    } else {
        try encode.encode_CSEL32rr(ctx.enc, out_reg, true_reg, false_reg, .ne);
    }
    if (try ctx.gprLocation(dst) == null) {
        try ctx.storeRaw(dst, out_reg);
    }
}

fn emitPtrAdd(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const base = inst.operands[0];
    const out_reg: encode.Reg = (try ctx.gprLocation(dst)) orelse R.x16;

    if (inst.imm_operand == .rhs) {
        try ctx.loadRaw(base, out_reg);
        const offset: i64 = @bitCast(inst.imm);
        if (offset >= 0 and offset <= 4095) {
            try encode.encode_ADD64ri(ctx.enc, out_reg, out_reg, @intCast(offset));
        } else if (offset < 0 and -offset <= 4095) {
            try encode.encode_SUB64ri(ctx.enc, out_reg, out_reg, @intCast(-offset));
        } else {
            move_imm.emit(ctx.enc, R.x17, inst.imm) catch return error.InvalidImmediate;
            try encode.encode_ADD64rr(ctx.enc, out_reg, out_reg, R.x17);
        }
        if (try ctx.gprLocation(dst) == null) {
            try ctx.storeRaw(dst, out_reg);
        }
        return;
    }

    const offset_vreg = inst.operands[1];
    const offset_ty = ctx.func.vregs[offset_vreg].ty;
    try ctx.loadRawWithScratch(base, R.x16, R.x0);
    if (try ctx.gprLocation(offset_vreg)) |r| {
        try ctx.emitMoveGpr(R.x17, r);
    } else {
        try ctx.loadGprWithScratch(offset_vreg, R.x17, R.x0);
    }
    if (offset_ty.kind == .int and offset_ty.bits < 64) {
        try ctx.signExtend64(R.x17, offset_ty.bits);
    }
    try encode.encode_ADD64rr(ctx.enc, R.x16, R.x16, R.x17);
    if (out_reg != R.x16) {
        try ctx.emitMoveGpr(out_reg, R.x16);
    }
    if (try ctx.gprLocation(dst) == null) {
        try ctx.storeRaw(dst, out_reg);
    }
}

fn alreadyThere(ctx: anytype, inst: mir.Inst) !bool {
    const dst = inst.dst orelse return false;
    const src = inst.operands[0];
    if (try ctx.locationOf(dst) != .slot or try ctx.locationOf(src) != .slot) return false;
    return try ctx.valueDisp(dst) == try ctx.valueDisp(src);
}

pub fn emitInst(ctx: anytype, inst: mir.Inst) !void {
    if (mir_vector.involvesVector(ctx.func, inst)) return mir_vector.emitInst(ctx, inst);
    switch (inst.op) {
        .mov, .freeze => if (!try alreadyThere(ctx, inst)) try emitMove(ctx, inst),
        .const_int, .const_null => try emitConstInt(ctx, inst),
        .const_float => try emitConstFloat(ctx, inst),
        .rotl => try emitRotate(ctx, inst),
        .umulh => try emitHighProduct(ctx, inst),
        .popcount, .byteswap, .ctz, .clz => try mir_bit.emitInst(ctx, inst),
        .add, .sub, .mul, .and_, .or_, .xor, .shl, .lshr, .ashr => try emitIntBinary(ctx, inst),
        .udiv, .sdiv, .urem, .srem, .udiv_safe, .sdiv_safe, .urem_safe, .srem_safe => try emitIntBinary(ctx, inst),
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
        .ptradd, .ref_derive => try emitPtrAdd(ctx, inst),
        .alloca => try mir_memory.emitAlloca(ctx, inst),
        .alloca_dynamic => try mir_memory.emitDynamicAlloca(ctx, inst),
        .frame_address => {
            try encode.encode_ADD64ri(ctx.enc, R.x16, R.x29, 0);
            try ctx.storeRaw(inst.dst orelse return error.MissingSlot, R.x16);
        },
        .stack_save => {
            try encode.encode_ADD64ri(ctx.enc, R.x16, R.sp, 0);
            try ctx.storeRaw(inst.dst orelse return error.MissingSlot, R.x16);
        },
        .stack_restore => {
            try ctx.loadRaw(inst.operands[0], R.x16);
            try encode.encode_ADD64ri(ctx.enc, R.sp, R.x16, 0);
        },
        .va_area => try mir_memory.emitVaArea(ctx, inst),
        .prefetch => {
            const info = switch (inst.extra) {
                .prefetch => |p| p,
                else => return error.Unsupported,
            };
            try ctx.loadRaw(inst.operands[0], R.x16);
            switch (info.locality) {
                0 => try if (info.write) encode.encode_PRFM_PSTL1STRM(ctx.enc, R.x16) else encode.encode_PRFM_PLDL1STRM(ctx.enc, R.x16),
                1 => try if (info.write) encode.encode_PRFM_PSTL3KEEP(ctx.enc, R.x16) else encode.encode_PRFM_PLDL3KEEP(ctx.enc, R.x16),
                2 => try if (info.write) encode.encode_PRFM_PSTL2KEEP(ctx.enc, R.x16) else encode.encode_PRFM_PLDL2KEEP(ctx.enc, R.x16),
                3 => try if (info.write) encode.encode_PRFM_PSTL1KEEP(ctx.enc, R.x16) else encode.encode_PRFM_PLDL1KEEP(ctx.enc, R.x16),
            }
        },
        .load => try mir_memory.emitLoad(ctx, inst),
        .store => try mir_memory.emitStore(ctx, inst),
        .global_addr => try mir_memory.emitGlobalAddr(ctx, inst),
        .call => try mir_call.emitCall(ctx, inst),
        .call_result => try mir_call.emitCallResult(ctx, inst),
        .check_bounds => try emitCheckBounds(ctx, inst),
        .gc_load_ref => try mir_gc.emitLoadRef(ctx, inst),
        .gc_store_ref => try mir_gc.emitStoreRef(ctx, inst),
        .atomic_load => try mir_atomic.emitLoad(ctx, inst),
        .atomic_store => try mir_atomic.emitStore(ctx, inst),
        .atomic_rmw => try mir_atomic.emitRmw(ctx, inst),
        .atomic_cmpxchg => try mir_atomic.emitCmpxchgInst(ctx, inst),
        .fence => try mir_atomic.emitFence(ctx, inst),
        else => return error.Unsupported,
    }
}

fn emitCheckBounds(ctx: anytype, inst: mir.Inst) !void {
    if (inst.operands.len != 2) return error.Unsupported;
    const ok = try ctx.newLabel();
    try ctx.loadRaw(inst.operands[0], R.x16);
    try ctx.loadRaw(inst.operands[1], R.x17);
    _ = try mir_isel.requireInst(.CMP64rr);
    try encode.encode_CMP64rr(ctx.enc, R.x16, R.x17);
    try ctx.emitBcc(.cc, ok);
    try ctx.emitTrap(inst.trap_code);
    try ctx.bindLabel(ok);
}
