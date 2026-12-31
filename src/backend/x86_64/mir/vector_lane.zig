const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const encode = @import("x86_64_gen");
const mir_isel = @import("isel.zig");
const vector = @import("vector.zig");
const vector_move = @import("vector_move.zig");

const isYmm = vector.isYmm;
const inputRegister = vector.inputRegister;
const outputRegister = vector.outputRegister;
const scratchAddr = vector.scratchAddr;
const storeVectorToScratch = vector.storeVectorToScratch;
const loadVectorFromScratch = vector.loadVectorFromScratch;
const memLoadScalar = vector.memLoadScalar;
const memStoreScalar = vector.memStoreScalar;

pub fn emitExtract(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    if (inst.ty.isFloat() and !isYmm(ctx, src)) return extractFloat(ctx, inst);

    const elem_bytes: i32 = inst.ty.bits / 8;
    const lane_offset = std.math.mul(i32, @intCast(inst.imm), elem_bytes) catch return error.OutputTooLarge;

    try storeVectorToScratch(ctx, src, 0);
    const addr = try scratchAddr(ctx, lane_offset);

    if (inst.ty.isFloat()) {
        const out_xmm = try ctx.xmmLocation(dst) orelse 0;
        switch (inst.ty.bits) {
            32 => {
                _ = try mir_isel.requireInst(.MOVSSrm);
                try encode.encode_MOVSSrm(ctx.enc, out_xmm, addr);
            },
            64 => {
                _ = try mir_isel.requireInst(.MOVSDrm);
                try encode.encode_MOVSDrm(ctx.enc, out_xmm, addr);
            },
            else => return error.Unsupported,
        }
        if (try ctx.xmmLocation(dst) == null) {
            try ctx.storeXmm(dst, out_xmm);
        }
        return;
    }

    try memLoadScalar(ctx, inst.ty.bits, addr);
    try ctx.storeRaw(dst, .rax);
}

pub fn emitInsert(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const vec = inst.operands[0];
    const scalar = inst.operands[1];
    if (inst.ty.elem_kind == .float and inst.ty.bits == 32 and inst.ty.lanes == 2) {
        return insertFloatPair(ctx, inst);
    }

    const elem_bytes: i32 = inst.ty.bits / 8;
    const lane_offset = std.math.mul(i32, @intCast(inst.imm), elem_bytes) catch return error.OutputTooLarge;

    if (ctx.enc.vex) return insertInRegister(ctx, inst);

    try storeVectorToScratch(ctx, vec, 0);
    try ctx.loadRaw(scalar, .rax);
    try memStoreScalar(ctx, inst.ty.bits, try scratchAddr(ctx, lane_offset));
    try loadVectorFromScratch(ctx, dst, 0);
}

// NOTE: a 128-bit VEX insert clears the upper half, so a 256-bit vector takes the lane through `xmm1`.
fn insertInRegister(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const ymm = isYmm(ctx, dst);
    const per: u32 = 128 / inst.ty.bits;
    const half: u8 = @intCast(inst.imm / per);
    const lane: u8 = @intCast(inst.imm % per);
    const target: u4 = if (ymm) 1 else 0;

    try ctx.loadRaw(inst.operands[1], .rax);
    try ctx.loadVector(inst.operands[0], 0);
    if (ymm) try encode.encode_VEXTRACTI128_256(ctx.enc, 0, 1, half);
    switch (inst.ty.bits) {
        8 => try encode.encode_VPINSRB(ctx.enc, target, target, .rax, lane),
        16 => try encode.encode_VPINSRW(ctx.enc, target, target, .rax, lane),
        32 => try encode.encode_VPINSRD(ctx.enc, target, target, .rax, lane),
        64 => try encode.encode_VPINSRQ(ctx.enc, target, target, .rax, lane),
        else => return error.Unsupported,
    }
    if (ymm) try encode.encode_VINSERTI128_256(ctx.enc, 0, 0, 1, half);
    try ctx.storeVector(dst, 0);
}

// NOTE: the lanes above a float are never read, so a shuffle may leave anything in them.
fn extractFloat(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const out = try outputRegister(ctx, dst);
    const source = try inputRegister(ctx, inst.operands[0], out);
    const lane: u8 = @intCast(inst.imm);

    if (lane == 0) {
        if (source != out) try vector_move.register(ctx, false, out, source);
    } else {
        const order: u8 = if (inst.ty.bits == 64) 0xee else lane;
        _ = try mir_isel.requireInst(.PSHUFD);
        try encode.encode_PSHUFD(ctx.enc, out, source, order);
    }
    try ctx.storeXmm(dst, out);
}

// NOTE: only the low half of a two lane vector is read, so an unpack may fill the rest.
fn insertFloatPair(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const out = try outputRegister(ctx, dst);
    var scalar = try ctx.xmmLocation(inst.operands[1]) orelse 1;
    try ctx.loadFloat(inst.operands[1], scalar);
    if (scalar == out) {
        try vector_move.register(ctx, false, 1, scalar);
        scalar = 1;
    }
    try ctx.loadVector(inst.operands[0], out);

    if (inst.imm == 0) {
        _ = try mir_isel.requireInst(.MOVSSrr);
        try encode.encode_MOVSSrr(ctx.enc, out, scalar);
    } else {
        _ = try mir_isel.requireInst(.PUNPCKLDQ);
        try encode.encode_PUNPCKLDQ(ctx.enc, out, scalar);
    }
    try ctx.storeVector(dst, out);
}
