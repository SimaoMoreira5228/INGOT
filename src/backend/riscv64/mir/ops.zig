const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const narrow = @import("../../../mir/narrow.zig");
const encode = @import("riscv64_gen");
const mir_isel = @import("isel.zig");
const mir_memory = @import("memory.zig");
const mir_call = @import("call.zig");
const mir_float = @import("float.zig");
const mir_emit = @import("emit.zig");
const mir_gc = @import("gc.zig");
const mir_atomic = @import("atomic.zig");
const mir_bit = @import("bit.zig");

const R = encode.Regs;
const BranchCond = mir_emit.BranchCond;

fn intWidth(bits: u16) !u16 {
    return switch (bits) {
        1, 8, 16, 32, 64 => bits,
        else => error.Unsupported,
    };
}

fn emitIntOp(ctx: anytype, id: encode.InstId, rd: encode.Reg, rs1: encode.Reg, rs2: encode.Reg) !void {
    switch (id) {
        .ADD => try encode.encode_ADD(ctx.enc, rd, rs1, rs2),
        .SUB => try encode.encode_SUB(ctx.enc, rd, rs1, rs2),
        .AND => try encode.encode_AND(ctx.enc, rd, rs1, rs2),
        .OR => try encode.encode_OR(ctx.enc, rd, rs1, rs2),
        .XOR => try encode.encode_XOR(ctx.enc, rd, rs1, rs2),
        .MUL => try encode.encode_MUL(ctx.enc, rd, rs1, rs2),
        .SLL => try encode.encode_SLL(ctx.enc, rd, rs1, rs2),
        .SRL => try encode.encode_SRL(ctx.enc, rd, rs1, rs2),
        .SRA => try encode.encode_SRA(ctx.enc, rd, rs1, rs2),
        .ADDW => try encode.encode_ADDW(ctx.enc, rd, rs1, rs2),
        .SUBW => try encode.encode_SUBW(ctx.enc, rd, rs1, rs2),
        .MULW => try encode.encode_MULW(ctx.enc, rd, rs1, rs2),
        .SLLW => try encode.encode_SLLW(ctx.enc, rd, rs1, rs2),
        .SRLW => try encode.encode_SRLW(ctx.enc, rd, rs1, rs2),
        .SRAW => try encode.encode_SRAW(ctx.enc, rd, rs1, rs2),
        else => return error.Unsupported,
    }
}

fn intOpId(op: mir.Op, bits: u16) !encode.InstId {
    const w32 = bits == 32;
    const sel_bits: u16 = switch (op) {
        .and_, .or_, .xor => 64,
        else => if (w32) 32 else 64,
    };
    const expected: []const encode.InstId = switch (op) {
        .add => if (w32) &.{.ADDW} else &.{.ADD},
        .sub => if (w32) &.{.SUBW} else &.{.SUB},
        .mul => if (w32) &.{.MULW} else &.{.MUL},
        .and_ => &.{.AND},
        .or_ => &.{.OR},
        .xor => &.{.XOR},
        .shl => if (w32) &.{.SLLW} else &.{.SLL},
        .lshr => if (w32) &.{.SRLW} else &.{.SRL},
        .ashr => if (w32) &.{.SRAW} else &.{.SRA},
        else => return error.Unsupported,
    };
    return mir_isel.requirePattern(op, sel_bits, null, expected);
}

// NOTE: `SRLW` sign extends its result, unlike the other instructions used here.
fn keepsZeroExtension(inst: mir.Inst) bool {
    if (inst.op == .lshr and inst.ty.bits == 32) return false;
    return narrow.keepsZeroExtension(inst);
}

fn finishIntResult(ctx: anytype, dst: mir.VReg, bits: u16, out_reg: encode.Reg) !void {
    if (bits < 64) {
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
    const out_reg: encode.Reg = (try ctx.gprLocation(dst)) orelse R.t0;
    var rn: encode.Reg = undefined;

    if (inst.op == .ashr and bits < 64) {
        try ctx.loadGprWithScratch(lhs, R.t0, R.t2);
        try ctx.signExtend64(R.t0, bits);
        rn = R.t0;
    } else if (try ctx.gprLocation(lhs)) |lreg| {
        rn = lreg;
    } else {
        try ctx.loadGprWithScratch(lhs, out_reg, R.t2);
        rn = out_reg;
    }

    try ctx.loadImm(R.t1, inst.imm);
    try emitIntOp(ctx, id, out_reg, rn, R.t1);
    const result_bits: u16 = if (keepsZeroExtension(inst)) 64 else bits;
    try finishIntResult(ctx, dst, result_bits, out_reg);
}

fn emitIntRegister(ctx: anytype, inst: mir.Inst, id: encode.InstId) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const bits = inst.ty.bits;
    const lhs = inst.operands[0];
    const rhs = inst.operands[1];
    const out_reg: encode.Reg = (try ctx.gprLocation(dst)) orelse R.t0;
    var lreg: encode.Reg = undefined;
    var rreg: encode.Reg = undefined;

    if (inst.op == .ashr and bits < 64) {
        try ctx.loadGprWithScratch(lhs, R.t0, R.t2);
        try ctx.signExtend64(R.t0, bits);
        lreg = R.t0;
        if (try ctx.gprLocation(rhs)) |r| {
            rreg = r;
        } else {
            try ctx.loadGprWithScratch(rhs, R.t1, R.t2);
            rreg = R.t1;
        }
    } else {
        if (try ctx.gprLocation(lhs)) |l| {
            lreg = l;
        } else {
            try ctx.loadGprWithScratch(lhs, R.t0, R.t2);
            lreg = R.t0;
        }
        if (try ctx.gprLocation(rhs)) |r| {
            rreg = r;
        } else {
            try ctx.loadGprWithScratch(rhs, R.t1, R.t2);
            rreg = R.t1;
        }
    }

    try emitIntOp(ctx, id, out_reg, lreg, rreg);
    const result_bits: u16 = if (keepsZeroExtension(inst)) 64 else bits;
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
    try ctx.loadGprWithScratch(lhs, R.t0, R.t2);
    try ctx.loadGprWithScratch(rhs, R.t1, R.t2);
    if (signed) {
        try ctx.signExtend64(R.t0, bits);
        try ctx.signExtend64(R.t1, bits);
    }

    const id: encode.InstId = if (signed)
        (if (is_rem) .REM else .DIV)
    else
        (if (is_rem) .REMU else .DIVU);
    _ = try mir_isel.requireInst(id);

    const result = R.t2;
    const do_div = if (is_safe) try ctx.newLabel() else 0;
    const done = if (is_safe) try ctx.newLabel() else 0;

    if (is_safe) {
        try ctx.emitBranch(.ne, R.t1, R.zero, do_div);
        try ctx.loadImm(result, 0);
        try ctx.emitJmp(done);
        try ctx.bindLabel(do_div);
        if (signed) {
            const real_div = try ctx.newLabel();
            try ctx.loadImm(result, minSigned64(bits));
            try ctx.emitBranch(.ne, R.t0, result, real_div);
            try ctx.loadImm(result, std.math.maxInt(u64));
            try ctx.emitBranch(.ne, R.t1, result, real_div);
            try ctx.loadImm(result, 0);
            try ctx.emitJmp(done);
            try ctx.bindLabel(real_div);
        }
    }

    switch (id) {
        .DIV => try encode.encode_DIV(ctx.enc, result, R.t0, R.t1),
        .DIVU => try encode.encode_DIVU(ctx.enc, result, R.t0, R.t1),
        .REM => try encode.encode_REM(ctx.enc, result, R.t0, R.t1),
        .REMU => try encode.encode_REMU(ctx.enc, result, R.t0, R.t1),
        else => return error.Unsupported,
    }
    if (is_safe) {
        try ctx.bindLabel(done);
    }

    if (!narrow.keepsZeroExtension(inst)) try ctx.canonicalizeReg(result, bits);
    if (try ctx.gprLocation(dst)) |dreg| {
        try ctx.emitMoveGpr(dreg, result);
    } else {
        try ctx.storeRaw(dst, result);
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

    _ = try mir_isel.requireInst(.SLLI);
    _ = try mir_isel.requireInst(.SRLI);
    _ = try mir_isel.requireInst(.OR);
    const src = inst.operands[0];
    try ctx.loadRaw(src, R.t0);
    const left: u6 = @intCast(amount);
    const right: u6 = @intCast(bits - amount);
    try encode.encode_SLLI(ctx.enc, R.t1, R.t0, left);
    try encode.encode_SRLI(ctx.enc, R.t0, R.t0, right);
    try encode.encode_OR(ctx.enc, R.t0, R.t1, R.t0);
    if (bits == 32) try ctx.canonicalizeReg(R.t0, 32);

    const out_reg: encode.Reg = (try ctx.gprLocation(dst)) orelse R.t0;
    if (out_reg != R.t0) {
        try ctx.emitMoveGpr(out_reg, R.t0);
    }
    if (try ctx.gprLocation(dst) == null) {
        try ctx.storeRaw(dst, out_reg);
    }
}

fn emitHighProduct(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    try ctx.loadGprWithScratch(inst.operands[0], R.t0, R.t2);
    try ctx.loadGprWithScratch(inst.operands[1], R.t1, R.t2);
    _ = try mir_isel.requireInst(.MULHU);
    try encode.encode_MULHU(ctx.enc, R.t0, R.t0, R.t1);
    try ctx.storeRaw(dst, R.t0);
}

fn emitIntBinary(ctx: anytype, inst: mir.Inst) !void {
    if (inst.op == .udiv or inst.op == .sdiv or inst.op == .urem or inst.op == .srem or
        inst.op == .udiv_safe or inst.op == .sdiv_safe or inst.op == .urem_safe or inst.op == .srem_safe)
    {
        return emitDiv(ctx, inst);
    }
    const bits = inst.ty.bits;
    _ = try intWidth(bits);
    const id = try intOpId(inst.op, bits);
    if (inst.imm_operand == .rhs) {
        return emitIntImmediate(ctx, inst, id);
    }
    return emitIntRegister(ctx, inst, id);
}

const CmpRegs = struct {
    lhs: encode.Reg,
    rhs: encode.Reg,
};

fn loadIcmpRegs(ctx: anytype, inst: mir.Inst, pred: mir.CmpPred) !CmpRegs {
    const lhs = inst.operands[0];
    const lhs_ty = ctx.func.vregs[lhs].ty;
    const signed = pred == .slt or pred == .sle or pred == .sgt or pred == .sge;
    const narrow_signed = signed and lhs_ty.kind == .int and lhs_ty.bits < 64;

    if (narrow_signed) {
        try ctx.loadGprWithScratch(lhs, R.t0, R.t2);
        try ctx.signExtend64(R.t0, lhs_ty.bits);
        if (inst.imm_operand == .rhs) {
            try ctx.loadImm(R.t1, inst.imm);
        } else {
            const rhs = inst.operands[1];
            try ctx.loadGprWithScratch(rhs, R.t1, R.t2);
            const rhs_ty = ctx.func.vregs[rhs].ty;
            try ctx.signExtend64(R.t1, rhs_ty.bits);
        }
        return .{ .lhs = R.t0, .rhs = R.t1 };
    }

    var lreg: encode.Reg = undefined;
    var rreg: encode.Reg = undefined;
    if (try ctx.gprLocation(lhs)) |l| {
        lreg = l;
    } else {
        try ctx.loadGprWithScratch(lhs, R.t0, R.t2);
        lreg = R.t0;
    }
    if (inst.imm_operand == .rhs) {
        try ctx.loadImm(R.t1, inst.imm);
        rreg = R.t1;
    } else {
        const rhs = inst.operands[1];
        if (try ctx.gprLocation(rhs)) |r| {
            rreg = r;
        } else {
            try ctx.loadGprWithScratch(rhs, R.t1, R.t2);
            rreg = R.t1;
        }
    }
    return .{ .lhs = lreg, .rhs = rreg };
}

fn validateIcmpForms() !void {
    _ = try mir_isel.requirePattern(.icmp, 64, .slt, &.{.SLT});
    _ = try mir_isel.requirePattern(.icmp, 64, .ult, &.{.SLTU});
    _ = try mir_isel.requireInst(.SLTIU);
    _ = try mir_isel.requireInst(.XORI);
    _ = try mir_isel.requireInst(.XOR);
}

fn emitSetPredicate(ctx: anytype, pred: mir.CmpPred, out: encode.Reg, lhs: encode.Reg, rhs: encode.Reg) !void {
    switch (pred) {
        .eq => {
            try encode.encode_XOR(ctx.enc, out, lhs, rhs);
            try encode.encode_SLTIU(ctx.enc, out, out, 1);
        },
        .ne => {
            try encode.encode_XOR(ctx.enc, out, lhs, rhs);
            try encode.encode_SLTU(ctx.enc, out, R.zero, out);
        },
        .slt => try encode.encode_SLT(ctx.enc, out, lhs, rhs),
        .sgt => try encode.encode_SLT(ctx.enc, out, rhs, lhs),
        .sle => {
            try encode.encode_SLT(ctx.enc, out, rhs, lhs);
            try encode.encode_XORI(ctx.enc, out, out, 1);
        },
        .sge => {
            try encode.encode_SLT(ctx.enc, out, lhs, rhs);
            try encode.encode_XORI(ctx.enc, out, out, 1);
        },
        .ult => try encode.encode_SLTU(ctx.enc, out, lhs, rhs),
        .ugt => try encode.encode_SLTU(ctx.enc, out, rhs, lhs),
        .ule => {
            try encode.encode_SLTU(ctx.enc, out, rhs, lhs);
            try encode.encode_XORI(ctx.enc, out, out, 1);
        },
        .uge => {
            try encode.encode_SLTU(ctx.enc, out, lhs, rhs);
            try encode.encode_XORI(ctx.enc, out, out, 1);
        },
        else => return error.Unsupported,
    }
}

fn emitIcmp(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const pred = switch (inst.extra) {
        .cmp => |p| p,
        else => return error.Unsupported,
    };
    try validateIcmpForms();
    const regs = try loadIcmpRegs(ctx, inst, pred);
    const out_reg: encode.Reg = (try ctx.gprLocation(dst)) orelse R.t0;
    try emitSetPredicate(ctx, pred, out_reg, regs.lhs, regs.rhs);
    if (try ctx.gprLocation(dst) == null) {
        try ctx.storeRaw(dst, out_reg);
    }
}

const BranchMap = struct {
    cond: BranchCond,
    swap: bool,
};

fn branchCat(pred: mir.CmpPred) !BranchMap {
    return switch (pred) {
        .eq => .{ .cond = .eq, .swap = false },
        .ne => .{ .cond = .ne, .swap = false },
        .slt => .{ .cond = .lt, .swap = false },
        .sgt => .{ .cond = .lt, .swap = true },
        .sle => .{ .cond = .ge, .swap = true },
        .sge => .{ .cond = .ge, .swap = false },
        .ult => .{ .cond = .ltu, .swap = false },
        .ugt => .{ .cond = .ltu, .swap = true },
        .ule => .{ .cond = .geu, .swap = true },
        .uge => .{ .cond = .geu, .swap = false },
        else => error.Unsupported,
    };
}

pub fn emitIcmpBranch(ctx: anytype, inst: mir.Inst, info: mir.BrIfInfo) !void {
    const pred = switch (inst.extra) {
        .cmp => |p| p,
        else => return error.Unsupported,
    };
    try validateIcmpForms();
    const regs = try loadIcmpRegs(ctx, inst, pred);
    const map = try branchCat(pred);
    if (map.swap) {
        try ctx.emitFusedBranch(map.cond, regs.rhs, regs.lhs, info);
    } else {
        try ctx.emitFusedBranch(map.cond, regs.lhs, regs.rhs, info);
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
        try ctx.storeFloat(dst, 0);
        return;
    }
    if (try ctx.gprLocation(dst)) |dreg| {
        try ctx.loadRaw(src, dreg);
        return;
    }
    try ctx.loadRaw(src, R.t0);
    try ctx.storeRaw(dst, R.t0);
}

fn emitConstInt(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    if (try ctx.gprLocation(dst)) |dreg| {
        try ctx.loadImm(dreg, inst.imm);
        return;
    }
    try ctx.loadImm(R.t0, inst.imm);
    try ctx.storeRaw(dst, R.t0);
}

fn emitConstFloat(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    try ctx.loadImm(R.t0, inst.imm);
    try ctx.storeRaw(dst, R.t0);
}

fn emitIntCast(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const src_bits = ctx.func.vregs[src].ty.bits;
    const out_reg: encode.Reg = (try ctx.gprLocation(dst)) orelse R.t0;
    try ctx.loadRaw(src, out_reg);
    switch (inst.op) {
        .sext => {
            try ctx.signExtend64(out_reg, src_bits);
            try ctx.canonicalizeReg(out_reg, inst.ty.bits);
        },
        .zext => try ctx.canonicalizeReg(out_reg, inst.ty.bits),
        .trunc => try ctx.canonicalizeReg(out_reg, inst.ty.bits),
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
    try ctx.loadRaw(src, R.t0);
    try ctx.storeRaw(dst, R.t0);
}

// NOTE: never branches, since the condition may be secret. The result is `false ^ ((true ^ false) & mask)`.
fn emitSelect(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    try ctx.loadRawWithScratch(inst.operands[1], R.t1, R.t0);
    try ctx.loadRawWithScratch(inst.operands[2], R.t2, R.t0);
    try encode.encode_XOR(ctx.enc, R.t1, R.t1, R.t2);

    try ctx.loadRawWithScratch(inst.operands[0], R.t0, R.t0);
    try encode.encode_SLTU(ctx.enc, R.t0, R.zero, R.t0);
    try encode.encode_SUB(ctx.enc, R.t0, R.zero, R.t0);

    try encode.encode_AND(ctx.enc, R.t1, R.t1, R.t0);
    const in_register = if (inst.ty.isFloat()) null else try ctx.gprLocation(dst);
    const out_reg: encode.Reg = in_register orelse R.t0;
    try encode.encode_XOR(ctx.enc, out_reg, R.t1, R.t2);
    if (in_register == null) {
        try ctx.storeRaw(dst, out_reg);
    }
}

fn emitPtrAdd(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const base = inst.operands[0];
    const out_reg: encode.Reg = (try ctx.gprLocation(dst)) orelse R.t0;

    if (inst.imm_operand == .rhs) {
        try ctx.loadRaw(base, out_reg);
        const offset: i64 = @bitCast(inst.imm);
        if (offset >= -2048 and offset <= 2047) {
            try encode.encode_ADDI(ctx.enc, out_reg, out_reg, @intCast(offset));
        } else {
            try ctx.loadImm(R.t1, inst.imm);
            try encode.encode_ADD(ctx.enc, out_reg, out_reg, R.t1);
        }
        if (try ctx.gprLocation(dst) == null) {
            try ctx.storeRaw(dst, out_reg);
        }
        return;
    }

    const offset_vreg = inst.operands[1];
    const offset_ty = ctx.func.vregs[offset_vreg].ty;
    try ctx.loadRawWithScratch(base, R.t0, R.t1);
    if (try ctx.gprLocation(offset_vreg)) |r| {
        try ctx.emitMoveGpr(R.t1, r);
    } else {
        try ctx.loadGprWithScratch(offset_vreg, R.t1, R.t2);
    }
    if (offset_ty.kind == .int and offset_ty.bits < 64) {
        try ctx.signExtend64(R.t1, offset_ty.bits);
    }
    try encode.encode_ADD(ctx.enc, R.t0, R.t0, R.t1);
    if (out_reg != R.t0) {
        try ctx.emitMoveGpr(out_reg, R.t0);
    }
    if (try ctx.gprLocation(dst) == null) {
        try ctx.storeRaw(dst, out_reg);
    }
}

// NOTE: whether a copy's value and its source share a stack slot, where it already is.
fn alreadyThere(ctx: anytype, inst: mir.Inst) !bool {
    const dst = inst.dst orelse return false;
    const src = inst.operands[0];
    if (try ctx.locationOf(dst) != .slot or try ctx.locationOf(src) != .slot) return false;
    return try ctx.valueDisp(dst) == try ctx.valueDisp(src);
}

pub fn emitInst(ctx: anytype, inst: mir.Inst) !void {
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
        .stack_save => try ctx.storeRaw(inst.dst orelse return error.MissingSlot, R.sp),
        .stack_restore => try ctx.loadRaw(inst.operands[0], R.sp),
        .va_area => try mir_memory.emitVaArea(ctx, inst),
        // NOTE: the baseline has no prefetch, and a hint may be left out.
        .prefetch => {},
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
    try ctx.loadRaw(inst.operands[0], R.t0);
    try ctx.loadRaw(inst.operands[1], R.t1);
    try ctx.emitBranch(.ltu, R.t0, R.t1, ok);
    try ctx.emitTrap(inst.trap_code);
    try ctx.bindLabel(ok);
}
