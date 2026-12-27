const mir = @import("../../../mir/mod.zig");
const encode = @import("x86_64_gen");
const mir_isel = @import("isel.zig");

pub fn emitInst(ctx: anytype, inst: mir.Inst) !void {
    switch (inst.op) {
        .popcount => try emitPopcount(ctx, inst),
        .byteswap => try emitByteswap(ctx, inst),
        .ctz, .clz => try emitCountZeros(ctx, inst),
        else => return error.Unsupported,
    }
}

fn emitPopcount(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const bits = inst.ty.bits;
    if (inst.operands.len != 1) return error.Unsupported;
    if (bits != 8 and bits != 16 and bits != 32 and bits != 64) return error.Unsupported;
    const source = inst.operands[0];

    if (try ctx.gprLocation(dst)) |dst_reg| {
        try ctx.loadRaw(source, dst_reg);
        try emitPopcountReg(ctx, dst_reg, bits);
        return;
    }

    try ctx.loadRaw(source, .rax);
    try emitPopcountReg(ctx, .rax, bits);
    try ctx.storeRaw(dst, .rax);
}

fn emitPopcountReg(ctx: anytype, reg: encode.Reg, bits: u16) !void {
    try ctx.canonicalizeReg(reg, bits);
    if (bits == 64) {
        _ = try mir_isel.requireInst(.POPCNT64rr);
        try encode.encode_POPCNT64rr(ctx.enc, reg, reg);
        return;
    }
    _ = try mir_isel.requireInst(.POPCNT32rr);
    try encode.encode_POPCNT32rr(ctx.enc, reg, reg);
}

// NOTE: `bsf` and `bsr` leave nothing defined for zero, so narrow values are given a bit that answers for it
// and the full widths take the answer from `rcx` with `cmov`.
fn emitCountZeros(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const bits = inst.ty.bits;
    if (inst.operands.len != 1) return error.Unsupported;
    if (bits != 8 and bits != 16 and bits != 32 and bits != 64) return error.Unsupported;
    try ctx.loadRaw(inst.operands[0], .rax);
    try ctx.canonicalizeReg(.rax, bits);

    if (inst.op == .ctz) {
        if (bits < 32) {
            try encode.encode_OR32ri32(ctx.enc, .rax, @as(i32, 1) << @intCast(bits));
            try encode.encode_BSF32rr(ctx.enc, .rax, .rax);
        } else {
            if (bits == 64) {
                try encode.encode_BSF64rr(ctx.enc, .rax, .rax);
            } else {
                try encode.encode_BSF32rr(ctx.enc, .rax, .rax);
            }
            try encode.encode_MOV32ri(ctx.enc, .rcx, bits);
            try encode.encode_CMOV32rr(ctx.enc, .e, .rax, .rcx);
        }
    } else if (bits < 64) {
        // NOTE: the highest set bit of `2x + 1` is one more than that of `x`, and 0 for zero.
        try encode.encode_LEA64rm(ctx.enc, .rax, .{ .base = .rax, .index = .rax, .scale = 1, .disp = 1 });
        try encode.encode_BSR64rr(ctx.enc, .rax, .rax);
        try encode.encode_NEG64rr(ctx.enc, .rax);
        try encode.encode_LEA64rm(ctx.enc, .rax, .{ .base = .rax, .disp = bits });
    } else {
        // NOTE: `127 ^ 63` is 64.
        try encode.encode_BSR64rr(ctx.enc, .rax, .rax);
        try encode.encode_MOV32ri(ctx.enc, .rcx, 127);
        try encode.encode_CMOV64rr(ctx.enc, .e, .rax, .rcx);
        try encode.encode_XOR32ri8(ctx.enc, .rax, 63);
    }
    try ctx.storeRaw(dst, .rax);
}

fn emitByteswap(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const bits = inst.ty.bits;
    if (inst.operands.len != 1) return error.Unsupported;
    if (bits != 8 and bits != 16 and bits != 32 and bits != 64) return error.Unsupported;
    const source = inst.operands[0];

    const out_reg: encode.Reg = (try ctx.gprLocation(dst)) orelse .rax;
    try ctx.loadRaw(source, out_reg);
    try ctx.canonicalizeReg(out_reg, bits);
    switch (bits) {
        8 => {},
        16 => {
            _ = try mir_isel.requireInst(.BSWAP32r);
            try encode.encode_BSWAP32r(ctx.enc, out_reg);
            _ = try mir_isel.requireInst(.SHR32ri8);
            try encode.encode_SHR32ri8(ctx.enc, out_reg, 16);
        },
        32 => {
            _ = try mir_isel.requireInst(.BSWAP32r);
            try encode.encode_BSWAP32r(ctx.enc, out_reg);
        },
        64 => {
            _ = try mir_isel.requireInst(.BSWAP64r);
            try encode.encode_BSWAP64r(ctx.enc, out_reg);
        },
        else => return error.Unsupported,
    }
    if (bits < 32) {
        try ctx.canonicalizeReg(out_reg, bits);
    }
    if (try ctx.gprLocation(dst) == null) {
        try ctx.storeRaw(dst, .rax);
    }
}
