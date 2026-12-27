const mir = @import("../../../mir/mod.zig");
const encode = @import("riscv64_gen");
const mir_isel = @import("isel.zig");

const R = encode.Regs;

pub fn emitInst(ctx: anytype, inst: mir.Inst) !void {
    switch (inst.op) {
        .popcount, .ctz, .clz => try emitPopcount(ctx, inst),
        .byteswap => try emitByteswap(ctx, inst),
        else => return error.Unsupported,
    }
}

fn finish(ctx: anytype, dst: mir.VReg, value: encode.Reg, bits: u16) !void {
    try ctx.canonicalizeReg(value, bits);
    if (try ctx.gprLocation(dst)) |dst_reg| {
        try ctx.emitMoveGpr(dst_reg, value);
    } else {
        try ctx.storeRaw(dst, value);
    }
}

fn emitPopcount(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const bits = inst.ty.bits;
    if (inst.operands.len != 1) return error.Unsupported;
    if (bits != 8 and bits != 16 and bits != 32 and bits != 64) return error.Unsupported;

    const acc = R.t0;
    const tmp = R.t1;
    const scratch = R.t2;
    try ctx.loadGprWithScratch(inst.operands[0], acc, scratch);
    try ctx.canonicalizeReg(acc, bits);
    // NOTE: the zeros counted are the ones of a mask: below the lowest set bit, or above where the highest
    // has been smeared down to.
    if (inst.op == .ctz) {
        try encode.encode_ADDI(ctx.enc, tmp, acc, -1);
        try encode.encode_XORI(ctx.enc, acc, acc, -1);
        try encode.encode_AND(ctx.enc, acc, acc, tmp);
        try ctx.canonicalizeReg(acc, bits);
    } else if (inst.op == .clz) {
        var shift: u6 = 1;
        while (true) : (shift *= 2) {
            try encode.encode_SRLI(ctx.enc, tmp, acc, shift);
            try encode.encode_OR(ctx.enc, acc, acc, tmp);
            if (shift == bits / 2) break;
        }
        try encode.encode_XORI(ctx.enc, acc, acc, -1);
        try ctx.canonicalizeReg(acc, bits);
    }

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
    _ = try mir_isel.requireInst(.SUB);
    try encode.encode_SUB(ctx.enc, acc, acc, tmp);

    try foldMasked(ctx, acc, tmp, scratch, mask2, 2);
    try foldMasked(ctx, acc, tmp, scratch, mask4, 4);

    if (bits >= 16) {
        if (bits == 16) {
            try finalFold(ctx, acc, scratch, 8, 0x1f);
        } else {
            const mask8: u64 = if (bits == 32) 0x00ff00ff else 0x00ff00ff00ff00ff;
            try foldMasked(ctx, acc, tmp, scratch, mask8, 8);
            if (bits == 32) {
                try finalFold(ctx, acc, scratch, 16, 0x3f);
            } else {
                try foldMasked(ctx, acc, tmp, scratch, 0x0000ffff0000ffff, 16);
                try finalFold(ctx, acc, scratch, 32, 0x7f);
            }
        }
    }

    try finish(ctx, dst, acc, bits);
}

fn shiftedMasked(
    ctx: anytype,
    out: encode.Reg,
    src: encode.Reg,
    scratch: encode.Reg,
    shift: u6,
    mask: u64,
) !void {
    try ctx.emitMoveGpr(out, src);
    _ = try mir_isel.requireInst(.SRLI);
    try encode.encode_SRLI(ctx.enc, out, out, shift);
    try ctx.loadImm(scratch, mask);
    _ = try mir_isel.requireInst(.AND);
    try encode.encode_AND(ctx.enc, out, out, scratch);
}

fn foldMasked(
    ctx: anytype,
    acc: encode.Reg,
    tmp: encode.Reg,
    scratch: encode.Reg,
    mask: u64,
    shift: u6,
) !void {
    try shiftedMasked(ctx, tmp, acc, scratch, shift, mask);
    try ctx.loadImm(scratch, mask);
    _ = try mir_isel.requireInst(.AND);
    try encode.encode_AND(ctx.enc, acc, acc, scratch);
    _ = try mir_isel.requireInst(.ADD);
    try encode.encode_ADD(ctx.enc, acc, acc, tmp);
}

fn finalFold(
    ctx: anytype,
    acc: encode.Reg,
    scratch: encode.Reg,
    shift: u6,
    mask: u64,
) !void {
    try ctx.emitMoveGpr(R.t1, acc);
    _ = try mir_isel.requireInst(.SRLI);
    try encode.encode_SRLI(ctx.enc, R.t1, R.t1, shift);
    _ = try mir_isel.requireInst(.ADD);
    try encode.encode_ADD(ctx.enc, acc, acc, R.t1);
    try ctx.loadImm(scratch, mask);
    _ = try mir_isel.requireInst(.AND);
    try encode.encode_AND(ctx.enc, acc, acc, scratch);
}

fn emitByteswap(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const bits = inst.ty.bits;
    if (inst.operands.len != 1) return error.Unsupported;
    if (bits != 8 and bits != 16 and bits != 32 and bits != 64) return error.Unsupported;

    const acc = R.t0;
    const tmp = R.t1;
    const scratch = R.t2;
    try ctx.loadGprWithScratch(inst.operands[0], acc, scratch);
    try ctx.canonicalizeReg(acc, bits);

    switch (bits) {
        8 => {},
        16 => {
            try ctx.loadImm(scratch, 0xff);
            _ = try mir_isel.requireInst(.AND);
            try encode.encode_AND(ctx.enc, tmp, acc, scratch);
            _ = try mir_isel.requireInst(.SLLI);
            try encode.encode_SLLI(ctx.enc, tmp, tmp, 8);
            _ = try mir_isel.requireInst(.SRLI);
            try encode.encode_SRLI(ctx.enc, acc, acc, 8);
            _ = try mir_isel.requireInst(.OR);
            try encode.encode_OR(ctx.enc, acc, acc, tmp);
        },
        32 => {
            try swapBytesStage(ctx, acc, tmp, scratch, 0x00ff00ff, 8);
            _ = try mir_isel.requireInst(.SLLI);
            try encode.encode_SLLI(ctx.enc, tmp, acc, 16);
            _ = try mir_isel.requireInst(.SRLI);
            try encode.encode_SRLI(ctx.enc, acc, acc, 16);
            _ = try mir_isel.requireInst(.OR);
            try encode.encode_OR(ctx.enc, acc, acc, tmp);
        },
        64 => {
            try swapBytesStage(ctx, acc, tmp, scratch, 0x00ff00ff00ff00ff, 8);
            try swapBytesStage(ctx, acc, tmp, scratch, 0x0000ffff0000ffff, 16);
            _ = try mir_isel.requireInst(.SLLI);
            try encode.encode_SLLI(ctx.enc, tmp, acc, 32);
            _ = try mir_isel.requireInst(.SRLI);
            try encode.encode_SRLI(ctx.enc, acc, acc, 32);
            _ = try mir_isel.requireInst(.OR);
            try encode.encode_OR(ctx.enc, acc, acc, tmp);
        },
        else => return error.Unsupported,
    }

    try finish(ctx, dst, acc, bits);
}

fn swapBytesStage(
    ctx: anytype,
    acc: encode.Reg,
    tmp: encode.Reg,
    scratch: encode.Reg,
    mask: u64,
    shift: u6,
) !void {
    try ctx.loadImm(scratch, mask);
    _ = try mir_isel.requireInst(.AND);
    try encode.encode_AND(ctx.enc, tmp, acc, scratch);
    _ = try mir_isel.requireInst(.SLLI);
    try encode.encode_SLLI(ctx.enc, tmp, tmp, shift);
    _ = try mir_isel.requireInst(.SRLI);
    try encode.encode_SRLI(ctx.enc, acc, acc, shift);
    _ = try mir_isel.requireInst(.AND);
    try encode.encode_AND(ctx.enc, acc, acc, scratch);
    _ = try mir_isel.requireInst(.OR);
    try encode.encode_OR(ctx.enc, acc, acc, tmp);
}
