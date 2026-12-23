const mir = @import("../../mir/mir.zig");
const encode = @import("x86_64_gen");
const mir_isel = @import("mir_isel.zig");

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

fn emitMfence(ctx: anytype) !void {
    _ = try mir_isel.requireInst(.MFENCE);
    try encode.encode_MFENCE(ctx.enc);
}

fn loadMemoryBits(ctx: anytype, bits: u16, addr: encode.AddrMode, dst: encode.Reg) !void {
    switch (bits) {
        8 => try encode.encode_MOVZX32m8(ctx.enc, dst, addr),
        16 => try encode.encode_MOVZX32m16(ctx.enc, dst, addr),
        32 => try encode.encode_MOV32rm(ctx.enc, dst, addr),
        64 => try encode.encode_MOV64rm(ctx.enc, dst, addr),
        else => return error.Unsupported,
    }
}

fn storeMemoryBits(ctx: anytype, bits: u16, addr: encode.AddrMode, src: encode.Reg) !void {
    switch (bits) {
        8 => try encode.encode_MOV8mr(ctx.enc, src, addr),
        16 => try encode.encode_MOV16mr(ctx.enc, src, addr),
        32 => try encode.encode_MOV32mr(ctx.enc, src, addr),
        64 => try encode.encode_MOV64mr(ctx.enc, src, addr),
        else => return error.Unsupported,
    }
}

pub fn emitLoad(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const info = try atomicInfo(inst);
    const bits = try bitsOf(inst.ty);
    try ctx.loadRaw(inst.operands[0], .rcx);
    const addr = encode.AddrMode{ .base = .rcx, .disp = 0 };
    const gpr = try ctx.gprLocation(dst);
    const target = gpr orelse .rax;
    try loadMemoryBits(ctx, bits, addr, target);
    if (gpr == null) {
        try ctx.storeRaw(dst, .rax);
    }
    if (info.ordering == .seq_cst) {
        try emitMfence(ctx);
    }
}

pub fn emitStore(ctx: anytype, inst: mir.Inst) !void {
    const info = try atomicInfo(inst);
    const value = inst.operands[1];
    const bits = try bitsOf(ctx.func.vregs[value].ty);
    try ctx.loadRaw(inst.operands[0], .rcx);
    try ctx.loadRaw(value, .rax);
    const addr = encode.AddrMode{ .base = .rcx, .disp = 0 };
    try storeMemoryBits(ctx, bits, addr, .rax);
    if (info.ordering == .seq_cst) {
        try emitMfence(ctx);
    }
}

fn emitXchg(ctx: anytype, bits: u16, addr: encode.AddrMode) !void {
    switch (bits) {
        8 => try encode.encode_XCHG8mr(ctx.enc, .rax, addr),
        16 => try encode.encode_XCHG16mr(ctx.enc, .rax, addr),
        32 => try encode.encode_XCHG32mr(ctx.enc, .rax, addr),
        64 => try encode.encode_XCHG64mr(ctx.enc, .rax, addr),
        else => return error.Unsupported,
    }
}

fn emitXadd(ctx: anytype, bits: u16, addr: encode.AddrMode) !void {
    switch (bits) {
        8 => try encode.encode_XADD8mr(ctx.enc, .rax, addr),
        16 => try encode.encode_XADD16mr(ctx.enc, .rax, addr),
        32 => try encode.encode_XADD32mr(ctx.enc, .rax, addr),
        64 => try encode.encode_XADD64mr(ctx.enc, .rax, addr),
        else => return error.Unsupported,
    }
}

fn emitCmpxchg(ctx: anytype, bits: u16, src: encode.Reg, addr: encode.AddrMode) !void {
    switch (bits) {
        8 => try encode.encode_CMPXCHG8mr(ctx.enc, src, addr),
        16 => try encode.encode_CMPXCHG16mr(ctx.enc, src, addr),
        32 => try encode.encode_CMPXCHG32mr(ctx.enc, src, addr),
        64 => try encode.encode_CMPXCHG64mr(ctx.enc, src, addr),
        else => return error.Unsupported,
    }
}

fn emitLoopRmw(ctx: anytype, op: mir.Op, bits: u16, value: mir.VReg, addr: encode.AddrMode) !void {
    try loadMemoryBits(ctx, bits, addr, .rax);
    const loop = try ctx.newLabel();
    try ctx.bindLabel(loop);
    try ctx.canonicalizeReg(.rax, bits);
    try ctx.loadRaw(value, .rdx);
    switch (op) {
        .sub => {
            _ = try mir_isel.requireInst(if (bits == 32) .NEG32rr else .NEG64rr);
            if (bits == 32) {
                try encode.encode_NEG32rr(ctx.enc, .rdx);
                try encode.encode_ADD32rr(ctx.enc, .rdx, .rax);
            } else {
                try encode.encode_NEG64rr(ctx.enc, .rdx);
                try encode.encode_ADD64rr(ctx.enc, .rdx, .rax);
            }
        },
        .and_ => {
            _ = try mir_isel.requireInst(.AND64rr);
            try encode.encode_AND64rr(ctx.enc, .rdx, .rax);
        },
        .or_ => {
            _ = try mir_isel.requireInst(.OR64rr);
            try encode.encode_OR64rr(ctx.enc, .rdx, .rax);
        },
        .xor => {
            _ = try mir_isel.requireInst(.XOR64rr);
            try encode.encode_XOR64rr(ctx.enc, .rdx, .rax);
        },
        .add => {
            _ = try mir_isel.requireInst(.ADD64rr);
            try encode.encode_ADD64rr(ctx.enc, .rdx, .rax);
        },
        else => return error.Unsupported,
    }
    try emitCmpxchg(ctx, bits, .rdx, addr);
    try ctx.emitJcc(.ne, loop);
}

pub fn emitRmw(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const info = try atomicInfo(inst);
    const bits = try bitsOf(inst.ty);
    try ctx.loadRaw(inst.operands[0], .rcx);
    const addr = encode.AddrMode{ .base = .rcx, .disp = 0 };
    const value = inst.operands[1];

    switch (info.rmw_op) {
        .xchg => {
            try ctx.loadRaw(value, .rax);
            try emitXchg(ctx, bits, addr);
            try ctx.canonicalizeReg(.rax, bits);
        },
        .add => {
            try ctx.loadRaw(value, .rax);
            try emitXadd(ctx, bits, addr);
            try ctx.canonicalizeReg(.rax, bits);
        },
        .sub => try emitLoopRmw(ctx, .sub, bits, value, addr),
        .and_ => try emitLoopRmw(ctx, .and_, bits, value, addr),
        .or_ => try emitLoopRmw(ctx, .or_, bits, value, addr),
        .xor => try emitLoopRmw(ctx, .xor, bits, value, addr),
    }
    try ctx.storeRaw(dst, .rax);
}

pub fn emitCmpxchgInst(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const bits = try bitsOf(inst.ty);
    try ctx.loadRaw(inst.operands[0], .rcx);
    try ctx.loadRaw(inst.operands[1], .rax);
    try ctx.loadRaw(inst.operands[2], .rdx);
    const addr = encode.AddrMode{ .base = .rcx, .disp = 0 };
    try emitCmpxchg(ctx, bits, .rdx, addr);
    try ctx.canonicalizeReg(.rax, bits);
    try ctx.storeRaw(dst, .rax);
}

pub fn emitFence(ctx: anytype, inst: mir.Inst) !void {
    const info = try atomicInfo(inst);
    switch (info.ordering) {
        .acquire => {
            _ = try mir_isel.requireInst(.LFENCE);
            try encode.encode_LFENCE(ctx.enc);
        },
        .release => {
            _ = try mir_isel.requireInst(.SFENCE);
            try encode.encode_SFENCE(ctx.enc);
        },
        .acq_rel, .seq_cst => try emitMfence(ctx),
        .relaxed => return error.Unsupported,
    }
}
