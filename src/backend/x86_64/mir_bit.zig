const mir = @import("../../mir/mir.zig");
const encode = @import("x86_64_gen");
const mir_isel = @import("mir_isel.zig");

pub fn emitInst(ctx: anytype, inst: mir.Inst) !void {
    switch (inst.op) {
        .popcount => try emitPopcount(ctx, inst),
        .byteswap => try emitByteswap(ctx, inst),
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
