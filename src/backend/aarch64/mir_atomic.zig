const mir = @import("../../mir/mir.zig");
const encode = @import("aarch64_gen");
const mir_isel = @import("mir_isel.zig");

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

fn emitDmbIsh(ctx: anytype) !void {
    _ = try mir_isel.requireInst(.DMB_ISH);
    try encode.encode_DMB_ISH(ctx.enc);
}

fn emitLoadMemory(ctx: anytype, bits: u16, rt: encode.Reg, rn: encode.Reg, acquire: bool) !void {
    if (acquire) {
        switch (bits) {
            8 => try encode.encode_LDAR8rt(ctx.enc, rt, rn),
            16 => try encode.encode_LDAR16rt(ctx.enc, rt, rn),
            32 => try encode.encode_LDAR32rt(ctx.enc, rt, rn),
            64 => try encode.encode_LDAR64rt(ctx.enc, rt, rn),
            else => return error.Unsupported,
        }
        return;
    }
    switch (bits) {
        8 => try encode.encode_LDR8rt(ctx.enc, rt, rn, 0),
        16 => try encode.encode_LDR16rt(ctx.enc, rt, rn, 0),
        32 => try encode.encode_LDR32rt(ctx.enc, rt, rn, 0),
        64 => try encode.encode_LDR64rt(ctx.enc, rt, rn, 0),
        else => return error.Unsupported,
    }
}

fn emitStoreMemory(ctx: anytype, bits: u16, rt: encode.Reg, rn: encode.Reg, release: bool) !void {
    if (release) {
        switch (bits) {
            8 => try encode.encode_STLR8rt(ctx.enc, rt, rn),
            16 => try encode.encode_STLR16rt(ctx.enc, rt, rn),
            32 => try encode.encode_STLR32rt(ctx.enc, rt, rn),
            64 => try encode.encode_STLR64rt(ctx.enc, rt, rn),
            else => return error.Unsupported,
        }
        return;
    }
    switch (bits) {
        8 => try encode.encode_STR8rt(ctx.enc, rt, rn, 0),
        16 => try encode.encode_STR16rt(ctx.enc, rt, rn, 0),
        32 => try encode.encode_STR32rt(ctx.enc, rt, rn, 0),
        64 => try encode.encode_STR64rt(ctx.enc, rt, rn, 0),
        else => return error.Unsupported,
    }
}

fn emitLoadExclusive(ctx: anytype, bits: u16, rt: encode.Reg, rn: encode.Reg) !void {
    switch (bits) {
        8 => try encode.encode_LDAXR8rt(ctx.enc, rt, rn),
        16 => try encode.encode_LDAXR16rt(ctx.enc, rt, rn),
        32 => try encode.encode_LDAXR32rt(ctx.enc, rt, rn),
        64 => try encode.encode_LDAXR64rt(ctx.enc, rt, rn),
        else => return error.Unsupported,
    }
}

fn emitStoreExclusive(ctx: anytype, bits: u16, status: encode.Reg, rt: encode.Reg, rn: encode.Reg) !void {
    switch (bits) {
        8 => try encode.encode_STLXR8rs(ctx.enc, status, rt, rn),
        16 => try encode.encode_STLXR16rs(ctx.enc, status, rt, rn),
        32 => try encode.encode_STLXR32rs(ctx.enc, status, rt, rn),
        64 => try encode.encode_STLXR64rs(ctx.enc, status, rt, rn),
        else => return error.Unsupported,
    }
}

pub fn emitLoad(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const info = try atomicInfo(inst);
    const bits = try bitsOf(inst.ty);
    try ctx.loadRawWithScratch(inst.operands[0], R.x16, R.x17);
    const seq_cst = info.ordering == .seq_cst;
    if (seq_cst) {
        try emitDmbIsh(ctx);
    }
    try emitLoadMemory(ctx, bits, R.x8, R.x16, info.ordering != .relaxed);
    if (seq_cst) {
        try emitDmbIsh(ctx);
    }
    try ctx.storeRaw(dst, R.x8);
}

pub fn emitStore(ctx: anytype, inst: mir.Inst) !void {
    const info = try atomicInfo(inst);
    const value = inst.operands[1];
    const bits = try bitsOf(ctx.func.vregs[value].ty);
    try ctx.loadRawWithScratch(inst.operands[0], R.x16, R.x17);
    try ctx.loadRawWithScratch(value, R.x17, R.x8);
    const seq_cst = info.ordering == .seq_cst;
    if (seq_cst) {
        try emitDmbIsh(ctx);
    }
    try emitStoreMemory(ctx, bits, R.x17, R.x16, info.ordering != .relaxed);
    if (seq_cst) {
        try emitDmbIsh(ctx);
    }
}

pub fn emitRmw(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const info = try atomicInfo(inst);
    const bits = try bitsOf(inst.ty);
    try ctx.loadRawWithScratch(inst.operands[0], R.x16, R.x17);
    try ctx.loadRawWithScratch(inst.operands[1], R.x17, R.x8);
    const seq_cst = info.ordering == .seq_cst;
    if (seq_cst) {
        try emitDmbIsh(ctx);
    }

    const loop = try ctx.newLabel();
    try ctx.bindLabel(loop);
    try emitLoadExclusive(ctx, bits, R.x8, R.x16);
    switch (info.rmw_op) {
        .xchg => try ctx.emitMoveGpr(R.x0, R.x17),
        .add => {
            _ = try mir_isel.requireInst(.ADD64rr);
            try encode.encode_ADD64rr(ctx.enc, R.x0, R.x8, R.x17);
        },
        .sub => {
            _ = try mir_isel.requireInst(.SUB64rr);
            try encode.encode_SUB64rr(ctx.enc, R.x0, R.x8, R.x17);
        },
        .and_ => {
            _ = try mir_isel.requireInst(.AND64rr);
            try encode.encode_AND64rr(ctx.enc, R.x0, R.x8, R.x17);
        },
        .or_ => {
            _ = try mir_isel.requireInst(.ORR64rr);
            try encode.encode_ORR64rr(ctx.enc, R.x0, R.x8, R.x17);
        },
        .xor => {
            _ = try mir_isel.requireInst(.EOR64rr);
            try encode.encode_EOR64rr(ctx.enc, R.x0, R.x8, R.x17);
        },
    }
    try emitStoreExclusive(ctx, bits, R.x1, R.x0, R.x16);
    try ctx.emitCbnz(R.x1, loop);
    if (seq_cst) {
        try emitDmbIsh(ctx);
    }
    try ctx.storeRaw(dst, R.x8);
}

pub fn emitCmpxchgInst(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const info = try atomicInfo(inst);
    const bits = try bitsOf(inst.ty);
    try ctx.loadRawWithScratch(inst.operands[0], R.x16, R.x17);
    try ctx.loadRawWithScratch(inst.operands[1], R.x17, R.x8);
    try ctx.loadRawWithScratch(inst.operands[2], R.x1, R.x0);
    const seq_cst = info.ordering == .seq_cst;
    if (seq_cst) {
        try emitDmbIsh(ctx);
    }

    const loop = try ctx.newLabel();
    const done = try ctx.newLabel();
    try ctx.bindLabel(loop);
    try emitLoadExclusive(ctx, bits, R.x8, R.x16);
    _ = try mir_isel.requireInst(.CMP64rr);
    try encode.encode_CMP64rr(ctx.enc, R.x8, R.x17);
    try ctx.emitBcc(.ne, done);
    try emitStoreExclusive(ctx, bits, R.x2, R.x1, R.x16);
    try ctx.emitCbnz(R.x2, loop);
    try ctx.bindLabel(done);
    if (seq_cst) {
        try emitDmbIsh(ctx);
    }
    try ctx.storeRaw(dst, R.x8);
}

pub fn emitFence(ctx: anytype, inst: mir.Inst) !void {
    const info = try atomicInfo(inst);
    switch (info.ordering) {
        .acquire => {
            _ = try mir_isel.requireInst(.DMB_ISHLD);
            try encode.encode_DMB_ISHLD(ctx.enc);
        },
        .release => {
            _ = try mir_isel.requireInst(.DMB_ISHST);
            try encode.encode_DMB_ISHST(ctx.enc);
        },
        .acq_rel, .seq_cst => try emitDmbIsh(ctx),
        .relaxed => return error.Unsupported,
    }
}
