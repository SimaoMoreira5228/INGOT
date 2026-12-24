const mir = @import("../../../mir/mod.zig");
const encode = @import("riscv64_gen");
const mir_isel = @import("isel.zig");

const R = encode.Regs;

fn bitsOf(ty: mir.MirType) !u16 {
    const bits: u16 = if (ty.isPointer()) 64 else ty.bits;
    return switch (bits) {
        8, 16, 32, 64 => bits,
        else => error.Unsupported,
    };
}

fn atomicInfo(inst: mir.Inst) !mir.AtomicExtra {
    return switch (inst.extra) {
        .atomic => |info| info,
        else => error.Unsupported,
    };
}

fn emitAcquireFence(ctx: anytype) !void {
    _ = try mir_isel.requireInst(.FENCE_R_RW);
    try encode.encode_FENCE_R_RW(ctx.enc);
}

fn emitReleaseFence(ctx: anytype) !void {
    _ = try mir_isel.requireInst(.FENCE_RW_W);
    try encode.encode_FENCE_RW_W(ctx.enc);
}

fn emitFullFence(ctx: anytype) !void {
    _ = try mir_isel.requireInst(.FENCE_RW_RW);
    try encode.encode_FENCE_RW_RW(ctx.enc);
}

fn emitPreFence(ctx: anytype, ordering: @import("../../../ir/mod.zig").MemoryOrdering) !void {
    switch (ordering) {
        .relaxed, .acquire => {},
        .release, .acq_rel => try emitReleaseFence(ctx),
        .seq_cst => try emitFullFence(ctx),
    }
}

fn emitPostFence(ctx: anytype, ordering: @import("../../../ir/mod.zig").MemoryOrdering) !void {
    switch (ordering) {
        .relaxed, .release => {},
        .acquire, .acq_rel => try emitAcquireFence(ctx),
        .seq_cst => try emitFullFence(ctx),
    }
}

fn emitLoadMemory(ctx: anytype, bits: u16, dst: encode.Reg, base: encode.Reg) !void {
    switch (bits) {
        8 => try encode.encode_LBU(ctx.enc, dst, base, 0),
        16 => try encode.encode_LHU(ctx.enc, dst, base, 0),
        32 => try encode.encode_LWU(ctx.enc, dst, base, 0),
        64 => try encode.encode_LD(ctx.enc, dst, base, 0),
        else => return error.Unsupported,
    }
}

fn emitStoreMemory(ctx: anytype, bits: u16, src: encode.Reg, base: encode.Reg) !void {
    switch (bits) {
        8 => try encode.encode_SB(ctx.enc, src, base, 0),
        16 => try encode.encode_SH(ctx.enc, src, base, 0),
        32 => try encode.encode_SW(ctx.enc, src, base, 0),
        64 => try encode.encode_SD(ctx.enc, src, base, 0),
        else => return error.Unsupported,
    }
}

fn emitLoadReserved(ctx: anytype, bits: u16, rd: encode.Reg, addr: encode.Reg) !void {
    if (bits == 32) {
        _ = try mir_isel.requireInst(.LR_W);
        try encode.encode_LR_W(ctx.enc, rd, addr);
    } else {
        _ = try mir_isel.requireInst(.LR_D);
        try encode.encode_LR_D(ctx.enc, rd, addr);
    }
}

fn emitStoreConditional(ctx: anytype, bits: u16, status: encode.Reg, value: encode.Reg, addr: encode.Reg) !void {
    if (bits == 32) {
        _ = try mir_isel.requireInst(.SC_W);
        try encode.encode_SC_W(ctx.enc, status, value, addr);
    } else {
        _ = try mir_isel.requireInst(.SC_D);
        try encode.encode_SC_D(ctx.enc, status, value, addr);
    }
}

pub fn emitLoad(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const info = try atomicInfo(inst);
    const bits = try bitsOf(inst.ty);
    try ctx.loadRawWithScratch(inst.operands[0], R.t0, R.t1);
    if (info.ordering == .seq_cst) {
        try emitFullFence(ctx);
    }
    try emitLoadMemory(ctx, bits, R.t1, R.t0);
    try emitPostFence(ctx, info.ordering);
    try ctx.storeRaw(dst, R.t1);
}

pub fn emitStore(ctx: anytype, inst: mir.Inst) !void {
    const info = try atomicInfo(inst);
    const value = inst.operands[1];
    const bits = try bitsOf(ctx.func.vregs[value].ty);
    try ctx.loadRawWithScratch(inst.operands[0], R.t0, R.t1);
    try ctx.loadRawWithScratch(value, R.t1, R.t2);
    try emitPreFence(ctx, info.ordering);
    try emitStoreMemory(ctx, bits, R.t1, R.t0);
    if (info.ordering == .seq_cst) {
        try emitFullFence(ctx);
    }
}

pub fn emitRmw(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const info = try atomicInfo(inst);
    const bits = try bitsOf(inst.ty);
    try ctx.loadRawWithScratch(inst.operands[0], R.t0, R.t1);
    try ctx.loadRawWithScratch(inst.operands[1], R.t1, R.t2);
    try ctx.canonicalizeReg(R.t1, bits);
    try emitPreFence(ctx, info.ordering);

    if (bits == 8 or bits == 16) {
        try emitSubwordRmw(ctx, info.rmw_op, bits);
    } else {
        try emitWordRmw(ctx, info.rmw_op, bits);
    }
    try emitPostFence(ctx, info.ordering);
    if (bits == 8 or bits == 16) {
        try ctx.storeRaw(dst, R.a2);
    } else {
        try ctx.storeRaw(dst, R.a0);
    }
}

fn emitWordRmw(ctx: anytype, op: @import("../../../ir/mod.zig").AtomicRmwOp, bits: u16) !void {
    const loop = try ctx.newLabel();
    try ctx.bindLabel(loop);
    try emitLoadReserved(ctx, bits, R.a0, R.t0);
    try ctx.canonicalizeReg(R.a0, bits);
    switch (op) {
        .xchg => try ctx.emitMoveGpr(R.a1, R.t1),
        .add => try encode.encode_ADD(ctx.enc, R.a1, R.a0, R.t1),
        .sub => try encode.encode_SUB(ctx.enc, R.a1, R.a0, R.t1),
        .and_ => try encode.encode_AND(ctx.enc, R.a1, R.a0, R.t1),
        .or_ => try encode.encode_OR(ctx.enc, R.a1, R.a0, R.t1),
        .xor => try encode.encode_XOR(ctx.enc, R.a1, R.a0, R.t1),
    }
    try emitStoreConditional(ctx, bits, R.a2, R.a1, R.t0);
    try ctx.emitBranch(.ne, R.a2, R.zero, loop);
}

fn emitSubwordRmw(ctx: anytype, op: @import("../../../ir/mod.zig").AtomicRmwOp, bits: u16) !void {
    try encode.encode_ANDI(ctx.enc, R.t2, R.t0, 3);
    try encode.encode_SLLI(ctx.enc, R.t2, R.t2, 3);
    try encode.encode_ANDI(ctx.enc, R.t0, R.t0, -4);
    const low_mask: u64 = if (bits == 8) 0xFF else 0xFFFF;
    try ctx.loadImm(R.a4, low_mask);
    try encode.encode_SLL(ctx.enc, R.a0, R.a4, R.t2);
    try encode.encode_XORI(ctx.enc, R.a5, R.a0, -1);

    const loop = try ctx.newLabel();
    try ctx.bindLabel(loop);
    try emitLoadReserved(ctx, 32, R.a1, R.t0);
    try ctx.canonicalizeReg(R.a1, 32);
    try encode.encode_SRL(ctx.enc, R.a2, R.a1, R.t2);
    try encode.encode_AND(ctx.enc, R.a2, R.a2, R.a4);
    switch (op) {
        .xchg => try ctx.emitMoveGpr(R.a3, R.t1),
        .add => {
            try encode.encode_ADD(ctx.enc, R.a3, R.a2, R.t1);
            try encode.encode_AND(ctx.enc, R.a3, R.a3, R.a4);
        },
        .sub => {
            try encode.encode_SUB(ctx.enc, R.a3, R.a2, R.t1);
            try encode.encode_AND(ctx.enc, R.a3, R.a3, R.a4);
        },
        .and_ => try encode.encode_AND(ctx.enc, R.a3, R.a2, R.t1),
        .or_ => try encode.encode_OR(ctx.enc, R.a3, R.a2, R.t1),
        .xor => try encode.encode_XOR(ctx.enc, R.a3, R.a2, R.t1),
    }
    try encode.encode_SLL(ctx.enc, R.a3, R.a3, R.t2);
    try encode.encode_AND(ctx.enc, R.a3, R.a3, R.a0);
    try encode.encode_AND(ctx.enc, R.a1, R.a1, R.a5);
    try encode.encode_OR(ctx.enc, R.a1, R.a1, R.a3);
    try emitStoreConditional(ctx, 32, R.a3, R.a1, R.t0);
    try ctx.emitBranch(.ne, R.a3, R.zero, loop);
}

pub fn emitCmpxchgInst(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const info = try atomicInfo(inst);
    const bits = try bitsOf(inst.ty);
    try ctx.loadRawWithScratch(inst.operands[0], R.t0, R.t1);
    try ctx.loadRawWithScratch(inst.operands[1], R.t1, R.t2);
    try ctx.canonicalizeReg(R.t1, bits);
    try emitPreFence(ctx, info.ordering);

    if (bits == 8 or bits == 16) {
        try emitSubwordCmpxchg(ctx, inst, bits);
        try emitPostFence(ctx, info.ordering);
        try ctx.storeRaw(dst, R.a2);
        return;
    }

    try ctx.loadRawWithScratch(inst.operands[2], R.a1, R.a0);
    try ctx.canonicalizeReg(R.a1, bits);
    const loop = try ctx.newLabel();
    const done = try ctx.newLabel();
    try ctx.bindLabel(loop);
    try emitLoadReserved(ctx, bits, R.a0, R.t0);
    try ctx.canonicalizeReg(R.a0, bits);
    try ctx.emitBranch(.ne, R.a0, R.t1, done);
    try emitStoreConditional(ctx, bits, R.a2, R.a1, R.t0);
    try ctx.emitBranch(.ne, R.a2, R.zero, loop);
    try ctx.bindLabel(done);
    try emitPostFence(ctx, info.ordering);
    try ctx.storeRaw(dst, R.a0);
}

fn emitSubwordCmpxchg(ctx: anytype, inst: mir.Inst, bits: u16) !void {
    try ctx.loadRawWithScratch(inst.operands[2], R.a3, R.a7);
    try ctx.canonicalizeReg(R.a3, bits);
    try encode.encode_ANDI(ctx.enc, R.t2, R.t0, 3);
    try encode.encode_SLLI(ctx.enc, R.t2, R.t2, 3);
    try encode.encode_ANDI(ctx.enc, R.t0, R.t0, -4);
    const low_mask: u64 = if (bits == 8) 0xFF else 0xFFFF;
    try ctx.loadImm(R.a4, low_mask);
    try encode.encode_SLL(ctx.enc, R.a0, R.a4, R.t2);
    try encode.encode_XORI(ctx.enc, R.a5, R.a0, -1);
    try encode.encode_SLL(ctx.enc, R.a7, R.a3, R.t2);
    try encode.encode_AND(ctx.enc, R.a7, R.a7, R.a0);

    const loop = try ctx.newLabel();
    const done = try ctx.newLabel();
    try ctx.bindLabel(loop);
    try emitLoadReserved(ctx, 32, R.a1, R.t0);
    try ctx.canonicalizeReg(R.a1, 32);
    try encode.encode_SRL(ctx.enc, R.a2, R.a1, R.t2);
    try encode.encode_AND(ctx.enc, R.a2, R.a2, R.a4);
    try ctx.emitBranch(.ne, R.a2, R.t1, done);
    try encode.encode_AND(ctx.enc, R.a1, R.a1, R.a5);
    try encode.encode_OR(ctx.enc, R.a1, R.a1, R.a7);
    try emitStoreConditional(ctx, 32, R.a6, R.a1, R.t0);
    try ctx.emitBranch(.ne, R.a6, R.zero, loop);
    try ctx.bindLabel(done);
}

pub fn emitFence(ctx: anytype, inst: mir.Inst) !void {
    const info = try atomicInfo(inst);
    switch (info.ordering) {
        .acquire => try emitAcquireFence(ctx),
        .release => try emitReleaseFence(ctx),
        .acq_rel, .seq_cst => try emitFullFence(ctx),
        .relaxed => return error.Unsupported,
    }
}
