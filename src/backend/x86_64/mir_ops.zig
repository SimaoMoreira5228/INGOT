const std = @import("std");
const mir = @import("../../mir/mir.zig");
const encode = @import("x86_64_gen");
const mir_memory = @import("mir_memory.zig");
const mir_call = @import("mir_call.zig");
const mir_float = @import("mir_float.zig");
const mir_isel = @import("mir_isel.zig");
const mir_vector = @import("mir_vector.zig");
const mir_gc = @import("mir_gc.zig");
const mir_atomic = @import("mir_atomic.zig");
const mir_bit = @import("mir_bit.zig");

fn loadImmToReg(ctx: anytype, reg: encode.Reg, value: u64) !void {
    if (value == 0) {
        _ = try mir_isel.requireInst(.XOR32rr);
        try encode.encode_XOR32rr(ctx.enc, reg, reg);
    } else if (value <= std.math.maxInt(u32)) {
        _ = try mir_isel.requireInst(.MOV32ri);
        try encode.encode_MOV32ri(ctx.enc, reg, @intCast(value));
    } else {
        _ = try mir_isel.requireInst(.MOV64ri);
        try encode.encode_MOV64ri(ctx.enc, reg, value);
    }
}

fn loadImmToRax(ctx: anytype, value: u64) !void {
    try loadImmToReg(ctx, .rax, value);
}

fn emitAluImm(ctx: anytype, op: mir.Op, reg: encode.Reg, value: i32, bits: u16) !void {
    const id = try mir_isel.aluImmId(op, value, bits);
    switch (id) {
        .ADD32ri8 => try encode.encode_ADD32ri8(ctx.enc, reg, value),
        .ADD32ri32 => try encode.encode_ADD32ri32(ctx.enc, reg, value),
        .SUB32ri8 => try encode.encode_SUB32ri8(ctx.enc, reg, value),
        .SUB32ri32 => try encode.encode_SUB32ri32(ctx.enc, reg, value),
        .AND32ri8 => try encode.encode_AND32ri8(ctx.enc, reg, value),
        .AND32ri32 => try encode.encode_AND32ri32(ctx.enc, reg, value),
        .OR32ri8 => try encode.encode_OR32ri8(ctx.enc, reg, value),
        .OR32ri32 => try encode.encode_OR32ri32(ctx.enc, reg, value),
        .XOR32ri8 => try encode.encode_XOR32ri8(ctx.enc, reg, value),
        .XOR32ri32 => try encode.encode_XOR32ri32(ctx.enc, reg, value),
        .ADD64ri32 => try encode.encode_ADD64ri32(ctx.enc, reg, value),
        .SUB64ri32 => try encode.encode_SUB64ri32(ctx.enc, reg, value),
        .AND64ri32 => try encode.encode_AND64ri32(ctx.enc, reg, value),
        .OR64ri32 => try encode.encode_OR64ri32(ctx.enc, reg, value),
        .XOR64ri32 => try encode.encode_XOR64ri32(ctx.enc, reg, value),
        else => return error.Unsupported,
    }
}

fn emitShiftImm(ctx: anytype, op: mir.Op, reg: encode.Reg, amount: u8, bits: u16) !void {
    const id = try mir_isel.shiftImmId(op, bits);
    switch (id) {
        .SHL32ri8 => try encode.encode_SHL32ri8(ctx.enc, reg, amount),
        .SHR32ri8 => try encode.encode_SHR32ri8(ctx.enc, reg, amount),
        .SAR32ri8 => try encode.encode_SAR32ri8(ctx.enc, reg, amount),
        .SHL64ri8 => try encode.encode_SHL64ri8(ctx.enc, reg, amount),
        .SHR64ri8 => try encode.encode_SHR64ri8(ctx.enc, reg, amount),
        .SAR64ri8 => try encode.encode_SAR64ri8(ctx.enc, reg, amount),
        else => return error.Unsupported,
    }
}

fn emitRegBinOp(ctx: anytype, op: mir.Op, dst: encode.Reg, src: encode.Reg, bits: u16) !void {
    const id = try mir_isel.regBinId(op, bits);
    switch (id) {
        .ADD32rr => try encode.encode_ADD32rr(ctx.enc, dst, src),
        .SUB32rr => try encode.encode_SUB32rr(ctx.enc, dst, src),
        .IMUL32rr => try encode.encode_IMUL32rr(ctx.enc, dst, src),
        .AND32rr => try encode.encode_AND32rr(ctx.enc, dst, src),
        .OR32rr => try encode.encode_OR32rr(ctx.enc, dst, src),
        .XOR32rr => try encode.encode_XOR32rr(ctx.enc, dst, src),
        .ADD64rr => try encode.encode_ADD64rr(ctx.enc, dst, src),
        .SUB64rr => try encode.encode_SUB64rr(ctx.enc, dst, src),
        .IMUL64rr => try encode.encode_IMUL64rr(ctx.enc, dst, src),
        .AND64rr => try encode.encode_AND64rr(ctx.enc, dst, src),
        .OR64rr => try encode.encode_OR64rr(ctx.enc, dst, src),
        .XOR64rr => try encode.encode_XOR64rr(ctx.enc, dst, src),
        else => return error.Unsupported,
    }
}

fn emitShiftReg(ctx: anytype, op: mir.Op, reg: encode.Reg, bits: u16) !void {
    const id = try mir_isel.shiftRegId(op, bits);
    switch (id) {
        .SHL32rCL => try encode.encode_SHL32rCL(ctx.enc, reg, .rcx),
        .SHR32rCL => try encode.encode_SHR32rCL(ctx.enc, reg, .rcx),
        .SAR32rCL => try encode.encode_SAR32rCL(ctx.enc, reg, .rcx),
        .SHL64rCL => try encode.encode_SHL64rCL(ctx.enc, reg, .rcx),
        .SHR64rCL => try encode.encode_SHR64rCL(ctx.enc, reg, .rcx),
        .SAR64rCL => try encode.encode_SAR64rCL(ctx.enc, reg, .rcx),
        else => return error.Unsupported,
    }
}

fn encodeDivide(ctx: anytype, id: encode.InstId, divisor: encode.Reg) !void {
    switch (id) {
        .DIV32r => try encode.encode_DIV32r(ctx.enc, .rax, divisor),
        .DIV64r => try encode.encode_DIV64r(ctx.enc, .rax, divisor),
        .IDIV32r => try encode.encode_IDIV32r(ctx.enc, .rax, divisor),
        .IDIV64r => try encode.encode_IDIV64r(ctx.enc, .rax, divisor),
        else => return error.Unsupported,
    }
}

fn shiftAmount(value: u64) u8 {
    return @truncate(value);
}

fn imm32Of(value: u64) i32 {
    return @bitCast(@as(u32, @truncate(value)));
}

pub fn emitInst(ctx: anytype, inst: mir.Inst) !void {
    switch (inst.op) {
        .mov, .freeze => {
            if (inst.ty.isVector()) {
                try mir_vector.emitMove(ctx, inst);
            } else {
                try emitMove(ctx, inst);
            }
        },
        .const_int, .const_null => try emitConstInt(ctx, inst),
        .const_float => try emitConstFloat(ctx, inst),
        .rotl => try emitRotate(ctx, inst),
        .popcount, .byteswap => try mir_bit.emitInst(ctx, inst),
        .add,
        .sub,
        .mul,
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
        .udiv_safe,
        .sdiv_safe,
        .urem_safe,
        .srem_safe,
        => {
            if (inst.ty.isVector()) {
                try mir_vector.emitIntBinary(ctx, inst);
            } else {
                try emitIntBinary(ctx, inst);
            }
        },
        .fadd, .fsub, .fmul, .fdiv => {
            if (inst.ty.isVector()) {
                try mir_vector.emitFloatBinary(ctx, inst);
            } else {
                try mir_float.emitFloatBinary(ctx, inst);
            }
        },
        .fneg, .fabs => {
            if (inst.ty.isVector()) {
                try mir_vector.emitFloatUnary(ctx, inst);
            } else {
                try mir_float.emitFloatUnary(ctx, inst);
            }
        },
        .splat, .extract, .insert, .shuffle => try mir_vector.emitInst(ctx, inst),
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
        .load => try mir_memory.emitLoad(ctx, inst),
        .store => try mir_memory.emitStore(ctx, inst),
        .global_addr => try mir_memory.emitGlobalAddr(ctx, inst),
        .call => try mir_call.emitCall(ctx, inst),
        .call_second => try mir_call.emitCallSecond(ctx, inst),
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

fn emitMove(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    if (dst == src) return;
    if (inst.ty.isFloat()) {
        if (try ctx.xmmLocation(dst)) |xdst| {
            try ctx.loadFloat(src, xdst);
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
    try ctx.loadRaw(src, .rax);
    try ctx.storeRaw(dst, .rax);
}

fn emitConstInt(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    if (inst.imm == 0) {
        _ = try mir_isel.requireInst(.XOR32rr);
    } else if (inst.imm <= std.math.maxInt(u32)) {
        _ = try mir_isel.requireOpName("const.i32", 1, &.{.MOV32ri});
    } else {
        _ = try mir_isel.requireOpName("const.i64", 1, &.{.MOV64ri});
    }
    if (try ctx.gprLocation(dst)) |dreg| {
        try loadImmToReg(ctx, dreg, inst.imm);
        return;
    }
    try loadImmToRax(ctx, inst.imm);
    try ctx.storeRaw(dst, .rax);
}

fn emitConstFloat(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    try loadImmToRax(ctx, inst.imm);
    try ctx.storeRaw(dst, .rax);
}

fn minSignedValue(bits: u16) u64 {
    if (bits >= 64) return 0x8000000000000000;
    const raw: u64 = @as(u64, 1) << @intCast(bits - 1);
    const shift: u6 = @intCast(64 - bits);
    return @bitCast(@as(i64, @bitCast(raw << shift)) >> shift);
}

fn emitLea(ctx: anytype, bits: u16, dst: encode.Reg, addr: encode.AddrMode) !void {
    const id = try mir_isel.leaId(bits);
    switch (id) {
        .LEA32rm => try encode.encode_LEA32rm(ctx.enc, dst, addr),
        .LEA64rm => try encode.encode_LEA64rm(ctx.enc, dst, addr),
        else => return error.Unsupported,
    }
}

fn emitMulImm(ctx: anytype, bits: u16, dst: encode.Reg, src: encode.Reg, imm: i32) !void {
    const sel_bits: u16 = if (bits == 32) 32 else 64;
    const expected: []const encode.InstId = if (sel_bits == 32) &.{.IMUL32rri} else &.{.IMUL64rri};
    const id = try mir_isel.requirePattern(.mul, sel_bits, null, expected);
    switch (id) {
        .IMUL32rri => try encode.encode_IMUL32rri(ctx.enc, dst, src, imm),
        .IMUL64rri => try encode.encode_IMUL64rri(ctx.enc, dst, src, imm),
        else => return error.Unsupported,
    }
}

fn emitRotate(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const amount_u64 = inst.imm;
    const bits = inst.ty.bits;
    if (bits != 32 and bits != 64) return error.Unsupported;
    if (inst.operands.len != 1 or inst.imm_operand != .rhs) return error.Unsupported;
    const amount: u8 = @intCast(amount_u64 & (bits - 1));
    const src = inst.operands[0];

    if (try ctx.gprLocation(dst)) |dreg| {
        try ctx.loadRaw(src, dreg);
        if (bits == 32) {
            _ = try mir_isel.requireInst(.ROL32ri8);
            try encode.encode_ROL32ri8(ctx.enc, dreg, amount);
        } else {
            _ = try mir_isel.requireInst(.ROL64ri8);
            try encode.encode_ROL64ri8(ctx.enc, dreg, amount);
        }
        return;
    }

    try ctx.loadRaw(src, .rax);
    if (bits == 32) {
        _ = try mir_isel.requireInst(.ROL32ri8);
        try encode.encode_ROL32ri8(ctx.enc, .rax, amount);
    } else {
        _ = try mir_isel.requireInst(.ROL64ri8);
        try encode.encode_ROL64ri8(ctx.enc, .rax, amount);
    }
    try ctx.storeRaw(dst, .rax);
}

fn emitIntBinary(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const bits = inst.ty.bits;
    const is32 = bits == 32;

    if (inst.imm_operand == .rhs) {
        const lhs_imm = inst.operands[0];
        const imm = imm32Of(inst.imm);
        if (try ctx.gprLocation(dst)) |dreg| {
            if (inst.op == .add) {
                if (try ctx.gprLocation(lhs_imm)) |lreg| {
                    try emitLea(ctx, bits, dreg, .{ .base = lreg, .disp = imm });
                    if (!is32) try ctx.canonicalizeReg(dreg, bits);
                    return;
                }
            }
            if (inst.op == .sub and imm != std.math.minInt(i32)) {
                if (try ctx.gprLocation(lhs_imm)) |lreg| {
                    try emitLea(ctx, bits, dreg, .{ .base = lreg, .disp = -imm });
                    if (!is32) try ctx.canonicalizeReg(dreg, bits);
                    return;
                }
            }
            if (inst.op == .mul) {
                if (try ctx.gprLocation(lhs_imm)) |lreg| {
                    try emitMulImm(ctx, bits, dreg, lreg, imm);
                    if (!is32) try ctx.canonicalizeReg(dreg, bits);
                    return;
                }
            }
            try ctx.loadRaw(lhs_imm, dreg);
            switch (inst.op) {
                .add, .sub, .and_, .or_, .xor => try emitAluImm(ctx, inst.op, dreg, imm, bits),
                .mul => try emitMulImm(ctx, bits, dreg, dreg, imm),
                .shl, .lshr, .ashr => {
                    if (inst.op == .ashr and !is32) try ctx.signExtend64(dreg, bits);
                    try emitShiftImm(ctx, inst.op, dreg, shiftAmount(inst.imm), bits);
                },
                else => return error.Unsupported,
            }
            if (!is32) try ctx.canonicalizeReg(dreg, bits);
            return;
        }

        try ctx.loadRaw(lhs_imm, .rax);
        switch (inst.op) {
            .add, .sub, .and_, .or_, .xor => try emitAluImm(ctx, inst.op, .rax, imm, bits),
            .mul => try emitMulImm(ctx, bits, .rax, .rax, imm),
            .shl, .lshr, .ashr => {
                if (inst.op == .ashr and !is32) try ctx.signExtend64(.rax, bits);
                try emitShiftImm(ctx, inst.op, .rax, shiftAmount(inst.imm), bits);
            },
            else => return error.Unsupported,
        }
        if (!is32) try ctx.canonicalizeRax(bits);
        try ctx.storeRaw(dst, .rax);
        return;
    }

    const lhs = inst.operands[0];
    const rhs = inst.operands[1];

    if (try ctx.gprLocation(dst)) |dreg| {
        switch (inst.op) {
            .add, .sub, .mul, .and_, .or_, .xor => {
                const lhs_reg = try ctx.gprLocation(lhs);
                const rhs_reg = try ctx.gprLocation(rhs);
                if (inst.op == .add and lhs_reg != null and rhs_reg != null) {
                    try emitLea(ctx, bits, dreg, .{ .base = lhs_reg.?, .index = rhs_reg.?, .scale = 1, .disp = 0 });
                    if (!is32) try ctx.canonicalizeReg(dreg, bits);
                    return;
                }
                if (rhs_reg != null and rhs_reg.? == dreg) {
                    if (inst.op == .sub) {
                        try ctx.loadRaw(lhs, .rax);
                        const sel_bits: u16 = if (is32) 32 else 64;
                        const expected: []const encode.InstId = if (is32) &.{.SUB32rr} else &.{.SUB64rr};
                        const id = try mir_isel.requirePattern(.sub, sel_bits, null, expected);
                        switch (id) {
                            .SUB32rr => {
                                try encode.encode_SUB32rr(ctx.enc, .rax, dreg);
                                _ = try mir_isel.requireInst(.MOV32rr);
                                try encode.encode_MOV32rr(ctx.enc, dreg, .rax);
                            },
                            .SUB64rr => {
                                try encode.encode_SUB64rr(ctx.enc, .rax, dreg);
                                _ = try mir_isel.requireInst(.MOV64rr);
                                try encode.encode_MOV64rr(ctx.enc, dreg, .rax);
                                try ctx.canonicalizeReg(dreg, bits);
                            },
                            else => return error.Unsupported,
                        }
                        return;
                    }
                    if (lhs_reg) |lreg| {
                        if (inst.op == .add) {
                            try emitLea(ctx, bits, dreg, .{ .base = lreg, .index = dreg, .scale = 1, .disp = 0 });
                        } else {
                            try emitRegBinOp(ctx, inst.op, dreg, lreg, bits);
                        }
                    } else {
                        try ctx.loadRaw(lhs, .rcx);
                        try emitRegBinOp(ctx, inst.op, dreg, .rcx, bits);
                    }
                    if (!is32) try ctx.canonicalizeReg(dreg, bits);
                    return;
                }
                try ctx.loadRaw(lhs, dreg);
                if (rhs_reg) |rreg| {
                    try emitRegBinOp(ctx, inst.op, dreg, rreg, bits);
                } else {
                    try ctx.loadRaw(rhs, .rcx);
                    try emitRegBinOp(ctx, inst.op, dreg, .rcx, bits);
                }
                if (!is32) try ctx.canonicalizeReg(dreg, bits);
                return;
            },
            .shl, .lshr, .ashr => {
                try ctx.loadRaw(rhs, .rcx);
                try ctx.loadRaw(lhs, dreg);
                if (inst.op == .ashr and !is32) try ctx.signExtend64(dreg, bits);
                try emitShiftReg(ctx, inst.op, dreg, bits);
                if (!is32) try ctx.canonicalizeReg(dreg, bits);
                return;
            },
            else => {},
        }
    }

    try ctx.loadRaw(lhs, .rax);

    switch (inst.op) {
        .add, .sub, .mul, .and_, .or_, .xor => {
            if (try ctx.gprLocation(rhs)) |rreg| {
                try emitRegBinOp(ctx, inst.op, .rax, rreg, bits);
            } else {
                try ctx.loadRaw(rhs, .rcx);
                try emitRegBinOp(ctx, inst.op, .rax, .rcx, bits);
            }
            if (!is32) try ctx.canonicalizeRax(bits);
        },
        .shl, .lshr, .ashr => {
            if (inst.op == .ashr and !is32) try ctx.signExtend64(.rax, bits);
            try ctx.loadRaw(rhs, .rcx);
            try emitShiftReg(ctx, inst.op, .rax, bits);
            if (!is32) try ctx.canonicalizeRax(bits);
        },
        .udiv, .urem, .udiv_safe, .urem_safe => {
            const expected: []const encode.InstId = if (is32) &.{.DIV32r} else &.{.DIV64r};
            const div_id = try mir_isel.requireDiv(inst.op, bits, expected);
            const is_safe = inst.op == .udiv_safe or inst.op == .urem_safe;
            const is_rem = inst.op == .urem or inst.op == .urem_safe;
            try ctx.loadRaw(rhs, .rcx);
            if (!is_safe) {
                _ = try mir_isel.requireInst(.XOR32rr);
                try encode.encode_XOR32rr(ctx.enc, .rdx, .rdx);
                try encodeDivide(ctx, div_id, .rcx);
                if (is_rem) {
                    _ = try mir_isel.requireInst(.MOV64rr);
                    try encode.encode_MOV64rr(ctx.enc, .rax, .rdx);
                }
                try ctx.canonicalizeRax(bits);
            } else {
                const do_div = try ctx.newLabel();
                const done = try ctx.newLabel();
                _ = try mir_isel.requireInst(.TEST64rr);
                try encode.encode_TEST64rr(ctx.enc, .rcx, .rcx);
                try ctx.emitJcc(.ne, do_div);
                _ = try mir_isel.requireInst(.XOR32rr);
                try encode.encode_XOR32rr(ctx.enc, .rax, .rax);
                try ctx.emitJmp(done);
                try ctx.bindLabel(do_div);
                _ = try mir_isel.requireInst(.XOR32rr);
                try encode.encode_XOR32rr(ctx.enc, .rdx, .rdx);
                try encodeDivide(ctx, div_id, .rcx);
                if (is_rem) {
                    _ = try mir_isel.requireInst(.MOV64rr);
                    try encode.encode_MOV64rr(ctx.enc, .rax, .rdx);
                }
                try ctx.canonicalizeRax(bits);
                try ctx.bindLabel(done);
            }
        },
        .sdiv, .srem, .sdiv_safe, .srem_safe => {
            const expected: []const encode.InstId = if (is32) &.{.IDIV32r} else &.{.IDIV64r};
            const div_id = try mir_isel.requireDiv(inst.op, bits, expected);
            const is_safe = inst.op == .sdiv_safe or inst.op == .srem_safe;
            const is_rem = inst.op == .srem or inst.op == .srem_safe;
            try ctx.loadRaw(rhs, .rcx);
            if (!is_safe) {
                try ctx.signExtend64(.rax, bits);
                try ctx.signExtend64(.rcx, bits);
                _ = try mir_isel.requireInst(.CQO);
                try encode.encode_CQO(ctx.enc);
                try encodeDivide(ctx, div_id, .rcx);
                if (is_rem) {
                    _ = try mir_isel.requireInst(.MOV64rr);
                    try encode.encode_MOV64rr(ctx.enc, .rax, .rdx);
                }
                try ctx.canonicalizeRax(bits);
            } else {
                const do_div = try ctx.newLabel();
                const real_div = try ctx.newLabel();
                const done = try ctx.newLabel();
                _ = try mir_isel.requireInst(.TEST64rr);
                try encode.encode_TEST64rr(ctx.enc, .rcx, .rcx);
                try ctx.emitJcc(.ne, do_div);
                _ = try mir_isel.requireInst(.XOR32rr);
                try encode.encode_XOR32rr(ctx.enc, .rax, .rax);
                try ctx.emitJmp(done);
                try ctx.bindLabel(do_div);
                try ctx.signExtend64(.rax, bits);
                try ctx.signExtend64(.rcx, bits);
                const min_value = minSignedValue(bits);
                _ = try mir_isel.requireInst(.MOV64ri);
                try encode.encode_MOV64ri(ctx.enc, .rdx, min_value);
                _ = try mir_isel.requireInst(.CMP64rr);
                try encode.encode_CMP64rr(ctx.enc, .rax, .rdx);
                try ctx.emitJcc(.ne, real_div);
                try encode.encode_MOV64ri(ctx.enc, .rdx, std.math.maxInt(u64));
                try encode.encode_CMP64rr(ctx.enc, .rcx, .rdx);
                try ctx.emitJcc(.ne, real_div);
                try encode.encode_XOR32rr(ctx.enc, .rax, .rax);
                try ctx.emitJmp(done);
                try ctx.bindLabel(real_div);
                _ = try mir_isel.requireInst(.CQO);
                try encode.encode_CQO(ctx.enc);
                try encodeDivide(ctx, div_id, .rcx);
                if (is_rem) {
                    _ = try mir_isel.requireInst(.MOV64rr);
                    try encode.encode_MOV64rr(ctx.enc, .rax, .rdx);
                }
                try ctx.canonicalizeRax(bits);
                try ctx.bindLabel(done);
            }
        },
        else => return error.Unsupported,
    }

    try ctx.storeRaw(dst, .rax);
}

pub fn emitIcmpFlags(ctx: anytype, inst: mir.Inst) !encode.Condition {
    const pred = switch (inst.extra) {
        .cmp => |p| p,
        else => return error.Unsupported,
    };
    const lhs = inst.operands[0];
    const signed = pred == .slt or pred == .sle or pred == .sgt or pred == .sge;
    const lhs_ty = ctx.func.vregs[lhs].ty;
    const narrow_signed = signed and lhs_ty.kind == .int and lhs_ty.bits < 64;

    if (inst.imm_operand == .rhs) {
        _ = try mir_isel.requirePattern(.icmp, 64, pred, &.{.CMP64ri32});
        if (narrow_signed) {
            try ctx.loadRaw(lhs, .rax);
            try ctx.signExtend64(.rax, lhs_ty.bits);
            try encode.encode_CMP64ri32(ctx.enc, .rax, imm32Of(inst.imm));
        } else if (try ctx.gprLocation(lhs)) |lreg| {
            try encode.encode_CMP64ri32(ctx.enc, lreg, imm32Of(inst.imm));
        } else {
            try ctx.loadRaw(lhs, .rax);
            try encode.encode_CMP64ri32(ctx.enc, .rax, imm32Of(inst.imm));
        }
    } else {
        _ = try mir_isel.requirePattern(.icmp, 64, pred, &.{.CMP64rr});
        const rhs = inst.operands[1];
        if (narrow_signed) {
            try ctx.loadRaw(lhs, .rax);
            try ctx.loadRaw(rhs, .rcx);
            try ctx.signExtend64(.rax, lhs_ty.bits);
            try ctx.signExtend64(.rcx, lhs_ty.bits);
            try encode.encode_CMP64rr(ctx.enc, .rax, .rcx);
        } else if (try ctx.gprLocation(lhs)) |lreg| {
            if (try ctx.gprLocation(rhs)) |rreg| {
                try encode.encode_CMP64rr(ctx.enc, lreg, rreg);
            } else {
                try ctx.loadRaw(rhs, .rcx);
                try encode.encode_CMP64rr(ctx.enc, lreg, .rcx);
            }
        } else if (try ctx.gprLocation(rhs)) |rreg| {
            try ctx.loadRaw(lhs, .rax);
            try encode.encode_CMP64rr(ctx.enc, .rax, rreg);
        } else {
            try ctx.loadRaw(lhs, .rax);
            try ctx.loadRaw(rhs, .rcx);
            try encode.encode_CMP64rr(ctx.enc, .rax, .rcx);
        }
    }

    return switch (pred) {
        .eq => .e,
        .ne => .ne,
        .ult => .b,
        .ule => .be,
        .ugt => .a,
        .uge => .ae,
        .slt => .l,
        .sle => .le,
        .sgt => .g,
        .sge => .ge,
        else => error.Unsupported,
    };
}

fn emitIcmp(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const cond = try emitIcmpFlags(ctx, inst);
    _ = try mir_isel.requireInst(.SETccReg);
    _ = try mir_isel.requireCast(.zext, 8, 32, &.{.MOVZX32r8});

    if (try ctx.gprLocation(dst)) |dreg| {
        try encode.encode_SETccReg(ctx.enc, cond, dreg);
        try encode.encode_MOVZX32r8(ctx.enc, dreg, dreg);
        return;
    }

    try encode.encode_SETccReg(ctx.enc, cond, .rax);
    try encode.encode_MOVZX32r8(ctx.enc, .rax, .rax);
    try ctx.storeRaw(dst, .rax);
}

fn emitIntCast(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const src_ty = ctx.func.vregs[src].ty;
    const src_bits = src_ty.bits;
    const dst_bits = inst.ty.bits;
    const expected: []const encode.InstId = switch (inst.op) {
        .sext => switch (src_bits) {
            1 => &.{.SHL64ri8},
            8 => &.{.MOVSX64r8},
            16 => &.{.MOVSX64r16},
            32 => &.{.MOVSXD64},
            else => return error.Unsupported,
        },
        .zext => switch (src_bits) {
            1 => &.{.AND32ri8},
            8 => &.{.MOVZX32r8},
            16 => &.{.MOVZX32r16},
            32 => &.{.MOV32rr},
            64 => &.{.MOV64rr},
            else => return error.Unsupported,
        },
        .trunc => switch (dst_bits) {
            1 => &.{.AND32ri8},
            8 => &.{.MOVZX32r8},
            16 => &.{.MOVZX32r16},
            32 => &.{.MOV32rr},
            else => return error.Unsupported,
        },
        else => return error.Unsupported,
    };
    _ = try mir_isel.requireCast(inst.op, src_bits, dst_bits, expected);

    if (try ctx.gprLocation(dst)) |dreg| {
        try ctx.loadRaw(src, dreg);
        switch (inst.op) {
            .sext => try ctx.signExtend64(dreg, src_ty.bits),
            .zext, .trunc => {},
            else => return error.Unsupported,
        }
        if (inst.op != .zext) {
            try ctx.canonicalizeReg(dreg, inst.ty.bits);
        }
        return;
    }

    try ctx.loadRaw(src, .rax);
    switch (inst.op) {
        .sext => try ctx.signExtend64(.rax, src_ty.bits),
        .zext, .trunc => {},
        else => return error.Unsupported,
    }
    if (inst.op != .zext) {
        try ctx.canonicalizeRax(inst.ty.bits);
    }
    try ctx.storeRaw(dst, .rax);
}

fn emitBitcast(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const src_ty = ctx.func.vregs[src].ty;
    const bits: u16 = if (inst.ty.isPointer()) 64 else inst.ty.bits;
    if (src_ty.isFloat()) {
        const expected: []const encode.InstId = if (bits == 32) &.{.MOVDXmmGpr32} else &.{.MOVQXmmGpr64};
        _ = try mir_isel.requireBitcast(false, bits, expected);
    } else {
        _ = try mir_isel.requireInst(.MOV64rr);
    }
    if (inst.ty.isFloat()) {
        const expected: []const encode.InstId = if (bits == 32) &.{.MOVDGprXmm32} else &.{.MOVQGprXmm64};
        _ = try mir_isel.requireBitcast(true, bits, expected);
    }
    if (try ctx.gprLocation(dst)) |dreg| {
        try ctx.loadRaw(src, dreg);
        return;
    }
    try ctx.loadRaw(src, .rax);
    try ctx.storeRaw(dst, .rax);
}

fn emitSelect(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const cond = inst.operands[0];
    const if_true = inst.operands[1];
    const if_false = inst.operands[2];
    const expected: []const encode.InstId = if (inst.ty.bits == 32) &.{.CMOV32rr} else &.{.CMOV64rr};
    const id = try mir_isel.requireSelect(inst.ty.bits, expected);
    _ = try mir_isel.requireInst(.TEST64rr);

    if (try ctx.gprLocation(dst)) |dreg| {
        try ctx.loadRaw(if_false, dreg);
        try ctx.loadRaw(if_true, .rcx);
        try ctx.loadRaw(cond, .rdx);
        try encode.encode_TEST64rr(ctx.enc, .rdx, .rdx);
        switch (id) {
            .CMOV32rr => try encode.encode_CMOV32rr(ctx.enc, .ne, dreg, .rcx),
            .CMOV64rr => try encode.encode_CMOV64rr(ctx.enc, .ne, dreg, .rcx),
            else => return error.Unsupported,
        }
        return;
    }

    try ctx.loadRaw(if_false, .rax);
    try ctx.loadRaw(if_true, .rcx);
    try ctx.loadRaw(cond, .rdx);
    try encode.encode_TEST64rr(ctx.enc, .rdx, .rdx);
    switch (id) {
        .CMOV32rr => try encode.encode_CMOV32rr(ctx.enc, .ne, .rax, .rcx),
        .CMOV64rr => try encode.encode_CMOV64rr(ctx.enc, .ne, .rax, .rcx),
        else => return error.Unsupported,
    }
    try ctx.storeRaw(dst, .rax);
}

fn emitPtrAdd(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const base = inst.operands[0];

    if (inst.imm_operand == .rhs) {
        const signed: i64 = @bitCast(inst.imm);
        const fits = signed >= std.math.minInt(i32) and signed <= std.math.maxInt(i32);
        if (try ctx.gprLocation(dst)) |dreg| {
            if (fits) {
                if (try ctx.gprLocation(base)) |breg| {
                    try emitLea(ctx, 64, dreg, .{ .base = breg, .disp = @intCast(signed) });
                    return;
                }
                try ctx.loadRaw(base, dreg);
                _ = try mir_isel.requirePattern(.add, 64, null, &.{.ADD64ri32});
                try encode.encode_ADD64ri32(ctx.enc, dreg, @intCast(signed));
                return;
            }
            try ctx.loadRaw(base, dreg);
            try loadImmToReg(ctx, .rcx, inst.imm);
            _ = try mir_isel.requirePattern(.add, 64, null, &.{.ADD64rr});
            try encode.encode_ADD64rr(ctx.enc, dreg, .rcx);
            return;
        }
        try ctx.loadRaw(base, .rax);
        if (fits) {
            _ = try mir_isel.requirePattern(.add, 64, null, &.{.ADD64ri32});
            try encode.encode_ADD64ri32(ctx.enc, .rax, @intCast(signed));
        } else {
            try loadImmToReg(ctx, .rcx, inst.imm);
            _ = try mir_isel.requirePattern(.add, 64, null, &.{.ADD64rr});
            try encode.encode_ADD64rr(ctx.enc, .rax, .rcx);
        }
        try ctx.storeRaw(dst, .rax);
        return;
    }

    const offset = inst.operands[1];
    const offset_ty = ctx.func.vregs[offset].ty;
    _ = try mir_isel.requirePattern(.add, 64, null, &.{.ADD64rr});

    if (try ctx.gprLocation(dst)) |dreg| {
        try ctx.loadRaw(base, dreg);
        try ctx.loadRaw(offset, .rcx);
        try ctx.signExtend64(.rcx, offset_ty.bits);
        try encode.encode_ADD64rr(ctx.enc, dreg, .rcx);
        return;
    }

    try ctx.loadRaw(base, .rax);
    try ctx.loadRaw(offset, .rcx);
    try ctx.signExtend64(.rcx, offset_ty.bits);
    try encode.encode_ADD64rr(ctx.enc, .rax, .rcx);
    try ctx.storeRaw(dst, .rax);
}

fn emitCheckBounds(ctx: anytype, inst: mir.Inst) !void {
    if (inst.operands.len != 2) return error.Unsupported;
    const ok = try ctx.newLabel();
    try ctx.loadRaw(inst.operands[0], .rax);
    try ctx.loadRaw(inst.operands[1], .rcx);
    _ = try mir_isel.requireInst(.CMP64rr);
    try encode.encode_CMP64rr(ctx.enc, .rax, .rcx);
    try ctx.emitJcc(.b, ok);
    try ctx.emitTrap(inst.trap_code);
    try ctx.bindLabel(ok);
}
