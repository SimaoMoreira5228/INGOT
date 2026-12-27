const mir = @import("../../../mir/mod.zig");
const encode = @import("aarch64_gen");
const mir_isel = @import("isel.zig");
const move_imm = @import("../move_imm.zig");

const R = encode.Regs;

pub fn emitInst(ctx: anytype, inst: mir.Inst) !void {
    switch (inst.op) {
        .popcount => try emitPopcount(ctx, inst),
        .byteswap => try emitByteswap(ctx, inst),
        .ctz, .clz => try emitCountZeros(ctx, inst),
        else => return error.Unsupported,
    }
}

fn loadConstant(ctx: anytype, reg: encode.Reg, value: u64) !void {
    move_imm.emit(ctx.enc, reg, value) catch return error.InvalidImmediate;
}

fn emitCountZeros(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const bits = inst.ty.bits;
    if (inst.operands.len != 1) return error.Unsupported;
    if (bits != 8 and bits != 16 and bits != 32 and bits != 64) return error.Unsupported;

    const acc = R.x16;
    try ctx.loadRaw(inst.operands[0], acc);
    try ctx.canonicalizeReg(acc, bits);
    if (inst.op == .ctz) {
        // NOTE: a set bit just above a narrow value stops the count at its width.
        if (bits < 32) {
            try loadConstant(ctx, R.x17, @as(u64, 1) << @intCast(bits));
            try encode.encode_ORR32rr(ctx.enc, acc, acc, R.x17);
        }
        if (bits == 64) {
            try encode.encode_RBITX(ctx.enc, acc, acc);
            try encode.encode_CLZX(ctx.enc, acc, acc);
        } else {
            try encode.encode_RBITW(ctx.enc, acc, acc);
            try encode.encode_CLZW(ctx.enc, acc, acc);
        }
    } else if (bits == 64) {
        try encode.encode_CLZX(ctx.enc, acc, acc);
    } else {
        try encode.encode_CLZW(ctx.enc, acc, acc);
        if (bits < 32) {
            try loadConstant(ctx, R.x17, 32 - bits);
            try encode.encode_SUB32rr(ctx.enc, acc, acc, R.x17);
        }
    }
    if (try ctx.gprLocation(dst)) |reg| {
        try encode.encode_ORR64rr(ctx.enc, reg, R.xzr, acc);
    } else {
        try ctx.storeRaw(dst, acc);
    }
}

fn emitPopcount(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const bits = inst.ty.bits;
    if (inst.operands.len != 1) return error.Unsupported;
    if (bits != 8 and bits != 16 and bits != 32 and bits != 64) return error.Unsupported;

    const acc = R.x16;
    const tmp = R.x8;
    const scratch = R.x17;
    try ctx.loadRaw(inst.operands[0], acc);
    try ctx.canonicalizeReg(acc, bits);

    const mask1: u64 = switch (bits) {
        8 => 0x55,
        16 => 0x5555,
        32 => 0x55555555,
        64 => 0x5555555555555555,
        else => unreachable,
    };
    const mask2: u64 = switch (bits) {
        8 => 0x33,
        16 => 0x3333,
        32 => 0x33333333,
        64 => 0x3333333333333333,
        else => unreachable,
    };
    const mask4: u64 = switch (bits) {
        8 => 0x0f,
        16 => 0x0f0f,
        32 => 0x0f0f0f0f,
        64 => 0x0f0f0f0f0f0f0f0f,
        else => unreachable,
    };

    try shiftedMasked(ctx, tmp, acc, scratch, 1, mask1);
    _ = try mir_isel.requireInst(.SUB64rr);
    try encode.encode_SUB64rr(ctx.enc, acc, acc, tmp);

    try foldMasked(ctx, acc, tmp, scratch, mask2, 2);
    try foldMasked(ctx, acc, tmp, scratch, mask4, 4);

    if (bits >= 16) {
        const mask8: u64 = switch (bits) {
            16 => 0x1f,
            32 => 0x00ff00ff,
            64 => 0x00ff00ff00ff00ff,
            else => unreachable,
        };
        if (bits == 16) {
            try finalFold(ctx, acc, tmp, scratch, 8, mask8);
        } else {
            try foldMasked(ctx, acc, tmp, scratch, mask8, 8);
            const mask16: u64 = switch (bits) {
                32 => 0x3f,
                64 => 0x0000ffff0000ffff,
                else => unreachable,
            };
            if (bits == 32) {
                try finalFold(ctx, acc, tmp, scratch, 16, mask16);
            } else {
                try foldMasked(ctx, acc, tmp, scratch, mask16, 16);
                try finalFold(ctx, acc, tmp, scratch, 32, 0x7f);
            }
        }
    }

    if (try ctx.gprLocation(dst)) |dst_reg| {
        try ctx.emitMoveGpr(dst_reg, acc);
    } else {
        try ctx.storeRaw(dst, acc);
    }
}

fn shiftedMasked(
    ctx: anytype,
    out: encode.Reg,
    src: encode.Reg,
    scratch: encode.Reg,
    shift: u64,
    mask: u64,
) !void {
    try ctx.emitMoveGpr(out, src);
    try loadConstant(ctx, scratch, shift);
    _ = try mir_isel.requireInst(.LSR64rr);
    try encode.encode_LSR64rr(ctx.enc, out, out, scratch);
    try loadConstant(ctx, scratch, mask);
    _ = try mir_isel.requireInst(.AND64rr);
    try encode.encode_AND64rr(ctx.enc, out, out, scratch);
}

fn foldMasked(
    ctx: anytype,
    acc: encode.Reg,
    tmp: encode.Reg,
    scratch: encode.Reg,
    mask: u64,
    shift: u64,
) !void {
    try shiftedMasked(ctx, tmp, acc, scratch, shift, mask);
    try loadConstant(ctx, scratch, mask);
    _ = try mir_isel.requireInst(.AND64rr);
    try encode.encode_AND64rr(ctx.enc, acc, acc, scratch);
    _ = try mir_isel.requireInst(.ADD64rr);
    try encode.encode_ADD64rr(ctx.enc, acc, acc, tmp);
}

fn finalFold(
    ctx: anytype,
    acc: encode.Reg,
    tmp: encode.Reg,
    scratch: encode.Reg,
    shift: u64,
    mask: u64,
) !void {
    try ctx.emitMoveGpr(tmp, acc);
    try loadConstant(ctx, scratch, shift);
    _ = try mir_isel.requireInst(.LSR64rr);
    try encode.encode_LSR64rr(ctx.enc, tmp, tmp, scratch);
    _ = try mir_isel.requireInst(.ADD64rr);
    try encode.encode_ADD64rr(ctx.enc, acc, acc, tmp);
    try loadConstant(ctx, scratch, mask);
    _ = try mir_isel.requireInst(.AND64rr);
    try encode.encode_AND64rr(ctx.enc, acc, acc, scratch);
}

fn emitByteswap(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const bits = inst.ty.bits;
    if (inst.operands.len != 1) return error.Unsupported;
    if (bits != 8 and bits != 16 and bits != 32 and bits != 64) return error.Unsupported;

    const out = R.x16;
    try ctx.loadRaw(inst.operands[0], out);
    try ctx.canonicalizeReg(out, bits);
    switch (bits) {
        8 => {},
        16 => {
            _ = try mir_isel.requireInst(.REV16W);
            try encode.encode_REV16W(ctx.enc, out, out);
        },
        32 => {
            _ = try mir_isel.requireInst(.REV32W);
            try encode.encode_REV32W(ctx.enc, out, out);
        },
        64 => {
            _ = try mir_isel.requireInst(.REV64X);
            try encode.encode_REV64X(ctx.enc, out, out);
        },
        else => return error.Unsupported,
    }
    if (try ctx.gprLocation(dst)) |dst_reg| {
        try ctx.emitMoveGpr(dst_reg, out);
    } else {
        try ctx.storeRaw(dst, out);
    }
}
