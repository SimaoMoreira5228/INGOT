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

// NOTE: `popcnt` is not part of x86-64, so bits are summed in pairs, nibbles and bytes, and a multiplication
// adds the bytes into the top one. The value is zero-extended, so one 64-bit sequence serves every width.
fn emitPopcount(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const bits = inst.ty.bits;
    if (inst.operands.len != 1) return error.Unsupported;
    if (bits != 8 and bits != 16 and bits != 32 and bits != 64) return error.Unsupported;
    try ctx.loadRaw(inst.operands[0], .rax);
    try ctx.canonicalizeReg(.rax, bits);

    _ = try mir_isel.requireInst(.IMUL64rr);
    try encode.encode_MOV64rr(ctx.enc, .rdx, .rax);
    try encode.encode_SHR64ri8(ctx.enc, .rdx, 1);
    try encode.encode_MOV64ri(ctx.enc, .rcx, 0x5555555555555555);
    try encode.encode_AND64rr(ctx.enc, .rdx, .rcx);
    try encode.encode_SUB64rr(ctx.enc, .rax, .rdx);

    try encode.encode_MOV64ri(ctx.enc, .rcx, 0x3333333333333333);
    try encode.encode_MOV64rr(ctx.enc, .rdx, .rax);
    try encode.encode_SHR64ri8(ctx.enc, .rdx, 2);
    try encode.encode_AND64rr(ctx.enc, .rax, .rcx);
    try encode.encode_AND64rr(ctx.enc, .rdx, .rcx);
    try encode.encode_ADD64rr(ctx.enc, .rax, .rdx);

    try encode.encode_MOV64rr(ctx.enc, .rdx, .rax);
    try encode.encode_SHR64ri8(ctx.enc, .rdx, 4);
    try encode.encode_ADD64rr(ctx.enc, .rax, .rdx);
    try encode.encode_MOV64ri(ctx.enc, .rcx, 0x0f0f0f0f0f0f0f0f);
    try encode.encode_AND64rr(ctx.enc, .rax, .rcx);

    try encode.encode_MOV64ri(ctx.enc, .rcx, 0x0101010101010101);
    try encode.encode_IMUL64rr(ctx.enc, .rax, .rcx);
    try encode.encode_SHR64ri8(ctx.enc, .rax, 56);
    try ctx.storeRaw(dst, .rax);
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
