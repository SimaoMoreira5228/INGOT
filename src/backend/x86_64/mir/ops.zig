const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const narrow = @import("../../../mir/narrow.zig");
const branch_emit = @import("branch.zig");
const encode = @import("x86_64_gen");
const mir_memory = @import("memory.zig");
const inline_asm = @import("inline_asm.zig");
const mir_call = @import("call.zig");
const mir_float = @import("float.zig");
const mir_x87 = @import("x87.zig");
const float_compare = @import("float_compare.zig");
const mir_isel = @import("isel.zig");
const mir_vector = @import("vector.zig");
const mir_vector_op = @import("vector_op.zig");
const mir_gc = @import("gc.zig");
const mir_atomic = @import("atomic.zig");
const mir_bit = @import("bit.zig");
const compare_mod = @import("compare.zig");
const mir_overflow = @import("overflow.zig");
pub const emitIcmpFlags = compare_mod.emitIcmpFlags;
const emitIcmp = compare_mod.emitIcmp;
const emitIntCast = compare_mod.emitIntCast;
const emitBitcast = compare_mod.emitBitcast;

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

pub fn emitAluImm(ctx: anytype, op: mir.Op, reg: encode.Reg, value: i32, bits: u16) !void {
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

pub fn slotAddr(ctx: anytype, vreg: mir.VReg) !encode.AddrMode {
    if (try ctx.locationOf(vreg) != .slot) return error.Unsupported;
    return .{ .base = ctx.base, .disp = try ctx.valueDisp(vreg) };
}

pub fn emitBinOpWith(ctx: anytype, op: mir.Op, dst: encode.Reg, src: mir.VReg, bits: u16) !void {
    if (try ctx.gprLocation(src)) |reg| return emitRegBinOp(ctx, op, dst, reg, bits);
    const slot = try slotAddr(ctx, src);
    switch (try mir_isel.regBinId(op, bits)) {
        .ADD32rr => try encode.encode_ADD32rm(ctx.enc, dst, slot),
        .SUB32rr => try encode.encode_SUB32rm(ctx.enc, dst, slot),
        .IMUL32rr => try encode.encode_IMUL32rm(ctx.enc, dst, slot),
        .AND32rr => try encode.encode_AND32rm(ctx.enc, dst, slot),
        .OR32rr => try encode.encode_OR32rm(ctx.enc, dst, slot),
        .XOR32rr => try encode.encode_XOR32rm(ctx.enc, dst, slot),
        .ADD64rr => try encode.encode_ADD64rm(ctx.enc, dst, slot),
        .SUB64rr => try encode.encode_SUB64rm(ctx.enc, dst, slot),
        .IMUL64rr => try encode.encode_IMUL64rm(ctx.enc, dst, slot),
        .AND64rr => try encode.encode_AND64rm(ctx.enc, dst, slot),
        .OR64rr => try encode.encode_OR64rm(ctx.enc, dst, slot),
        .XOR64rr => try encode.encode_XOR64rm(ctx.enc, dst, slot),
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

pub fn imm32Of(value: u64) i32 {
    return @bitCast(@as(u32, @truncate(value)));
}

fn alreadyThere(ctx: anytype, inst: mir.Inst) !bool {
    const dst = inst.dst orelse return false;
    const src = inst.operands[0];
    if (try ctx.locationOf(dst) != .slot or try ctx.locationOf(src) != .slot) return false;
    return try ctx.valueDisp(dst) == try ctx.valueDisp(src);
}

pub fn emitInst(ctx: anytype, inst: mir.Inst) !void {
    switch (inst.op) {
        .mov, .freeze => {
            if (try alreadyThere(ctx, inst)) return;
            if (inst.ty.isWide()) {
                try mir_vector.emitMove(ctx, inst);
            } else {
                try emitMove(ctx, inst);
            }
        },
        .const_int, .const_null => {
            if (inst.dst) |dst| {
                if (ctx.unread.isSet(dst)) return;
            }
            try emitConstInt(ctx, inst);
        },
        .const_float => {
            if (inst.dst) |dst| {
                if (ctx.unread.isSet(dst)) return;
            }
            try mir_float.emitConstFloat(ctx, inst);
        },
        .rotl => try emitRotate(ctx, inst),
        .umulh => try emitHighProduct(ctx, inst),
        .add_ovf, .sub_ovf, .smul_ovf, .umul_ovf => try mir_overflow.emitArithmetic(ctx, inst),
        .overflow => try mir_overflow.emitFlag(ctx, inst),
        .popcount, .byteswap, .ctz, .clz => try mir_bit.emitInst(ctx, inst),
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
            if (inst.ty.isX87()) {
                try mir_x87.emitBinary(ctx, inst);
            } else if (inst.ty.isVector()) {
                try mir_vector.emitFloatBinary(ctx, inst);
            } else {
                try mir_float.emitFloatBinary(ctx, inst);
            }
        },
        .fneg, .fabs => if (inst.ty.isX87()) {
            try mir_x87.emitUnary(ctx, inst);
        } else {
            if (inst.ty.isVector()) {
                try mir_vector.emitFloatUnary(ctx, inst);
            } else {
                try mir_float.emitFloatUnary(ctx, inst);
            }
        },
        .splat, .extract, .insert, .shuffle => try mir_vector.emitInst(ctx, inst),
        .vector_op => try mir_vector_op.emit(ctx, inst),
        .icmp => {
            if (inst.ty.isVector()) {
                try mir_vector.emitCompare(ctx, inst);
            } else {
                try emitIcmp(ctx, inst);
            }
        },
        .fcmp => try float_compare.emitFcmp(ctx, inst),
        .sext, .zext, .trunc => try emitIntCast(ctx, inst),
        .bitcast => {
            if (!inst.ty.isVector() and ctx.func.vregs[inst.operands[0]].ty.isVector()) {
                try mir_vector.emitGather(ctx, inst);
            } else if (inst.ty.isVector()) {
                try mir_vector.emitMove(ctx, inst);
            } else {
                try emitBitcast(ctx, inst);
            }
        },
        .sitofp, .uitofp => if (inst.ty.isX87()) {
            try mir_x87.emitFromInt(ctx, inst);
        } else {
            try mir_float.emitIntToFloat(ctx, inst);
        },
        .fptosi, .fptoui => if (ctx.func.vregs[inst.operands[0]].ty.isX87()) {
            try mir_x87.emitToInt(ctx, inst);
        } else {
            try mir_float.emitFloatToInt(ctx, inst);
        },
        .fpext, .fptrunc => if (inst.ty.isX87()) {
            try mir_x87.emitExtend(ctx, inst);
        } else if (ctx.func.vregs[inst.operands[0]].ty.isX87()) {
            try mir_x87.emitTruncate(ctx, inst);
        } else {
            try mir_float.emitFloatCast(ctx, inst);
        },
        .select => if (inst.ty.isX87()) {
            try mir_x87.emitSelect(ctx, inst);
        } else {
            try emitSelect(ctx, inst, null);
        },
        .ptradd, .ref_derive => try emitPtrAdd(ctx, inst),
        .alloca => try mir_memory.emitAlloca(ctx, inst),
        .alloca_dynamic => try mir_memory.emitDynamicAlloca(ctx, inst),
        .stack_save => try ctx.storeRaw(inst.dst orelse return error.MissingSlot, .rsp),
        .stack_restore => try ctx.loadRaw(inst.operands[0], .rsp),
        .frame_address => try ctx.storeRaw(inst.dst orelse return error.MissingSlot, .rbp),
        .prefetch => try emitPrefetch(ctx, inst),
        .va_area => try mir_memory.emitVaArea(ctx, inst),
        .load => try mir_memory.emitLoad(ctx, inst),
        .store => try mir_memory.emitStore(ctx, inst),
        .global_addr => try mir_memory.emitGlobalAddr(ctx, inst),
        .call => try mir_call.emitCall(ctx, inst),
        .call_result => try mir_call.emitCallResult(ctx, inst),
        .asm_ => try inline_asm.emit(ctx, inst),
        .asm_result => try inline_asm.emitResult(ctx, inst),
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
        const held = try ctx.xmmLocation(src);
        if (held == null) try ctx.loadFloat(src, 0);
        try ctx.storeXmm(dst, held orelse 0);
        return;
    }
    if (try ctx.gprLocation(dst)) |dreg| {
        try ctx.loadRaw(src, dreg);
        return;
    }
    const held = try ctx.gprLocation(src);
    if (held == null) try ctx.loadRaw(src, .rax);
    try ctx.storeRaw(dst, held orelse .rax);
}

pub fn emitKeepingFlags(ctx: anytype, inst: mir.Inst) !void {
    if (inst.op == .mov) return emitInst(ctx, inst);
    if (inst.op == .global_addr) return mir_memory.emitGlobalAddr(ctx, inst);
    // NOTE: loading a float register leaves the flags alone, unlike the `xor` of an integer zero.
    if (inst.op == .const_float) {
        const dst = inst.dst orelse return error.MissingSlot;
        if (ctx.unread.isSet(dst)) return;
        if (try ctx.xmmLocation(dst) != null) return mir_float.emitConstFloat(ctx, inst);
    }
    if (inst.imm != 0) return emitConstInt(ctx, inst);

    const dst = inst.dst orelse return error.MissingSlot;
    const reg = (try ctx.gprLocation(dst)) orelse .rax;
    _ = try mir_isel.requireOpName("const.i32", 1, &.{.MOV32ri});
    try encode.encode_MOV32ri(ctx.enc, reg, 0);
    if (try ctx.gprLocation(dst) == null) try ctx.storeRaw(dst, .rax);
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

pub fn emitMulImm(ctx: anytype, bits: u16, dst: encode.Reg, src: encode.Reg, imm: i32) !void {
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

// NOTE: nothing lives in `rdx` here, so it may be overwritten.
fn emitHighProduct(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    try ctx.loadRaw(inst.operands[0], .rax);
    try ctx.loadRaw(inst.operands[1], .rcx);
    _ = try mir_isel.requireInst(.MUL64r);
    try encode.encode_MUL64r(ctx.enc, .rax, .rcx);
    try ctx.storeRaw(dst, .rdx);
}

fn emitIntBinary(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const bits = inst.ty.bits;
    const is32 = bits == 32;
    const canonicalize = !is32 and !narrow.keepsZeroExtension(inst);

    if (inst.imm_operand == .rhs) {
        const lhs_imm = inst.operands[0];
        const imm = imm32Of(inst.imm);
        if (try ctx.gprLocation(dst)) |dreg| {
            if (inst.op == .add) {
                if (try ctx.gprLocation(lhs_imm)) |lreg| {
                    try emitLea(ctx, bits, dreg, .{ .base = lreg, .disp = imm });
                    if (canonicalize) try ctx.canonicalizeReg(dreg, bits);
                    return;
                }
            }
            if (inst.op == .sub and imm != std.math.minInt(i32)) {
                if (try ctx.gprLocation(lhs_imm)) |lreg| {
                    try emitLea(ctx, bits, dreg, .{ .base = lreg, .disp = -imm });
                    if (canonicalize) try ctx.canonicalizeReg(dreg, bits);
                    return;
                }
            }
            if (inst.op == .mul) {
                if (try ctx.gprLocation(lhs_imm)) |lreg| {
                    try emitMulImm(ctx, bits, dreg, lreg, imm);
                    if (canonicalize) try ctx.canonicalizeReg(dreg, bits);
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
            if (canonicalize) try ctx.canonicalizeReg(dreg, bits);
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
        if (canonicalize) try ctx.canonicalizeRax(bits);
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
                    if (canonicalize) try ctx.canonicalizeReg(dreg, bits);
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
                    try emitBinOpWith(ctx, inst.op, dreg, lhs, bits);
                    if (canonicalize) try ctx.canonicalizeReg(dreg, bits);
                    return;
                }
                try ctx.loadRaw(lhs, dreg);
                try emitBinOpWith(ctx, inst.op, dreg, rhs, bits);
                if (canonicalize) try ctx.canonicalizeReg(dreg, bits);
                return;
            },
            .shl, .lshr, .ashr => {
                try ctx.loadRaw(rhs, .rcx);
                try ctx.loadRaw(lhs, dreg);
                if (inst.op == .ashr and !is32) try ctx.signExtend64(dreg, bits);
                try emitShiftReg(ctx, inst.op, dreg, bits);
                if (canonicalize) try ctx.canonicalizeReg(dreg, bits);
                return;
            },
            else => {},
        }
    }

    try ctx.loadRaw(lhs, .rax);

    switch (inst.op) {
        .add, .sub, .mul, .and_, .or_, .xor => {
            try emitBinOpWith(ctx, inst.op, .rax, rhs, bits);
            if (canonicalize) try ctx.canonicalizeRax(bits);
        },
        .shl, .lshr, .ashr => {
            if (inst.op == .ashr and !is32) try ctx.signExtend64(.rax, bits);
            try ctx.loadRaw(rhs, .rcx);
            try emitShiftReg(ctx, inst.op, .rax, bits);
            if (canonicalize) try ctx.canonicalizeRax(bits);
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
                if (canonicalize) try ctx.canonicalizeRax(bits);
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
                if (canonicalize) try ctx.canonicalizeRax(bits);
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

// NOTE: `flags` holds the condition when the compare before this left it in the flags.
pub fn emitSelect(ctx: anytype, inst: mir.Inst, flags: ?encode.Condition) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const cond = inst.operands[0];
    const if_true = inst.operands[1];
    const if_false = inst.operands[2];
    if (inst.ty.isFloat()) {
        const condition: ?float_compare.Condition = if (flags) |code| .{ .code = code } else null;
        return float_compare.emitSelect(ctx, inst, condition);
    }
    const expected: []const encode.InstId = if (inst.ty.bits == 32) &.{.CMOV32rr} else &.{.CMOV64rr};
    const id = try mir_isel.requireSelect(inst.ty.bits, expected);

    const dreg = try ctx.gprLocation(dst);
    const out = dreg orelse .rax;
    // NOTE: test the condition first; the following moves leave the flags alone.
    if (flags == null) {
        _ = try mir_isel.requireInst(.TEST64rr);
        const test_reg = (try ctx.gprLocation(cond)) orelse blk: {
            try ctx.loadRaw(cond, .rax);
            break :blk .rax;
        };
        try encode.encode_TEST64rr(ctx.enc, test_reg, test_reg);
    }

    var source = if_true;
    var condition = flags orelse encode.Condition.ne;
    const true_reg = try ctx.gprLocation(if_true);
    if (true_reg != null and true_reg.? == out) {
        source = if_false;
        condition = branch_emit.invertCondition(condition);
    } else {
        try ctx.loadRaw(if_false, out);
    }
    if (try ctx.gprLocation(source)) |reg| {
        switch (id) {
            .CMOV32rr => try encode.encode_CMOV32rr(ctx.enc, condition, out, reg),
            .CMOV64rr => try encode.encode_CMOV64rr(ctx.enc, condition, out, reg),
            else => return error.Unsupported,
        }
    } else {
        const slot = try slotAddr(ctx, source);
        switch (id) {
            .CMOV32rr => try encode.encode_CMOV32rm(ctx.enc, condition, out, slot),
            .CMOV64rr => try encode.encode_CMOV64rm(ctx.enc, condition, out, slot),
            else => return error.Unsupported,
        }
    }
    if (dreg == null) try ctx.storeRaw(dst, out);
}

fn emitPtrAdd(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const base = inst.operands[0];

    if (inst.imm_operand == .rhs) {
        const signed: i64 = @bitCast(inst.imm);
        const fits = signed >= std.math.minInt(i32) and signed <= std.math.maxInt(i32);
        // NOTE: an offset too wide for the instruction passes through `rax`, which `dst` may be.
        if (try ctx.gprLocation(dst)) |dreg| if (fits or dreg != .rax) {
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
            try loadImmToRax(ctx, inst.imm);
            _ = try mir_isel.requirePattern(.add, 64, null, &.{.ADD64rr});
            try encode.encode_ADD64rr(ctx.enc, dreg, .rax);
            return;
        };
        if (fits) {
            try ctx.loadRaw(base, .rax);
            _ = try mir_isel.requirePattern(.add, 64, null, &.{.ADD64ri32});
            try encode.encode_ADD64ri32(ctx.enc, .rax, @intCast(signed));
        } else {
            try loadImmToRax(ctx, inst.imm);
            try emitBinOpWith(ctx, .add, .rax, base, 64);
        }
        try ctx.storeRaw(dst, .rax);
        return;
    }

    const offset = inst.operands[1];
    const offset_ty = ctx.func.vregs[offset].ty;
    _ = try mir_isel.requirePattern(.add, 64, null, &.{.ADD64rr});
    const dreg = try ctx.gprLocation(dst);
    const out = dreg orelse .rax;
    const breg = try ctx.gprLocation(base);
    const oreg = try ctx.gprLocation(offset);

    if (oreg) |index| {
        if (offset_ty.bits == 64 and breg != null and index != .rsp) {
            try emitLea(ctx, 64, out, .{ .base = breg.?, .index = index, .scale = 1, .disp = 0 });
            if (dreg == null) try ctx.storeRaw(dst, out);
            return;
        }
    }
    if (offset_ty.bits == 64) {
        if (oreg != null and oreg.? == out) {
            try emitBinOpWith(ctx, .add, out, base, 64);
        } else {
            try ctx.loadRaw(base, out);
            try emitBinOpWith(ctx, .add, out, offset, 64);
        }
    } else if (breg != null and breg.? == out) {
        // NOTE: the offset is widened aside, since the sum overwrites the base.
        try ctx.loadSigned(offset, .rax, offset_ty.bits);
        try encode.encode_ADD64rr(ctx.enc, out, .rax);
    } else {
        try ctx.loadSigned(offset, out, offset_ty.bits);
        try emitBinOpWith(ctx, .add, out, base, 64);
    }
    if (dreg == null) try ctx.storeRaw(dst, out);
}

pub fn emitCheckBounds(ctx: anytype, inst: mir.Inst) !void {
    if (inst.operands.len != 2) return error.Unsupported;
    const ok = try ctx.newLabel();
    try ctx.loadRaw(inst.operands[0], .rax);
    // NOTE: unsigned below one is zero, which needs no register for the bound.
    if (ctx.constants[inst.operands[1]] == 1) {
        _ = try mir_isel.requireInst(.TEST64rr);
        try encode.encode_TEST64rr(ctx.enc, .rax, .rax);
        try ctx.emitJcc(.e, ok);
    } else {
        try ctx.loadRaw(inst.operands[1], .rcx);
        _ = try mir_isel.requireInst(.CMP64rr);
        try encode.encode_CMP64rr(ctx.enc, .rax, .rcx);
        try ctx.emitJcc(.b, ok);
    }
    try ctx.emitTrap(inst.trap_code);
    try ctx.bindLabel(ok);
}

// NOTE: `prefetchw` is not part of baseline x86-64.
fn emitPrefetch(ctx: anytype, inst: mir.Inst) !void {
    const info = switch (inst.extra) {
        .prefetch => |p| p,
        else => return error.Unsupported,
    };
    var base: encode.Reg = .rax;
    if (try ctx.gprLocation(inst.operands[0])) |reg| base = reg else try ctx.loadRaw(inst.operands[0], .rax);
    const addr = encode.AddrMode{ .base = base, .disp = 0 };
    switch (info.locality) {
        0 => try encode.encode_PREFETCHNTA(ctx.enc, addr),
        1 => try encode.encode_PREFETCHT2(ctx.enc, addr),
        2 => try encode.encode_PREFETCHT1(ctx.enc, addr),
        3 => try encode.encode_PREFETCHT0(ctx.enc, addr),
    }
}
