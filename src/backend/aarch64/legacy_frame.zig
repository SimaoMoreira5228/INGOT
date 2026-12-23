const std = @import("std");
const encode = @import("aarch64_gen");
const mir_isel = @import("mir_isel.zig");
const hardening_emit = @import("hardening.zig");

const R = encode.Regs;
const no_slot = @import("codegen_types.zig").no_slot;

pub fn emitPrologue(ctx: anytype, frame: u32) !void {
    if (ctx.hardening.bti) {
        _ = try mir_isel.requireInst(.BTI);
        try encode.encode_BTI(ctx.enc);
    }
    if (ctx.hardening.pac) {
        _ = try mir_isel.requireInst(.PACIASP);
        try encode.encode_PACIASP(ctx.enc);
    }
    try encode.encode_STP64pre(ctx.enc, R.x29, R.x30, R.sp, -16);
    try encode.encode_ADD64ri(ctx.enc, R.x29, R.sp, 0);
    if (ctx.hardening.stack_clash and frame > 4096) {
        try hardening_emit.emitStackProbe(ctx, frame, R.x30);
    } else if (frame > 0 and frame <= 4095) {
        try encode.encode_SUB64ri(ctx.enc, R.sp, R.sp, @intCast(frame));
    } else if (frame > 4095) {
        try encode.encode_ADD64ri(ctx.enc, R.x30, R.sp, 0);
        try ctx.subConstant(R.x30, frame);
        try encode.encode_ADD64ri(ctx.enc, R.sp, R.x30, 0);
    }
    if (ctx.custom) |conv| {
        if (conv.stack_align > 16) {
            const shift: u6 = @intCast(std.math.log2_int(u32, conv.stack_align));
            try encode.encode_ADD64ri(ctx.enc, R.x30, R.sp, 0);
            if (shift < 1 or shift > 63) return error.InvalidImmediate;
            const immr: u6 = @intCast((64 - @as(u32, shift)) & 0x3F);
            const imms: u6 = @intCast((63 - @as(u32, shift)) & 0x3F);
            try encode.encode_AND64bitmask(ctx.enc, R.x30, R.x30, immr, imms);
            try encode.encode_ADD64ri(ctx.enc, R.sp, R.x30, 0);
        }
    }
    try ctx.savePreserved();
    try ctx.spillParams();
    if (ctx.canary_slot != no_slot) {
        const symbol = ctx.guard_symbol orelse return error.MissingSlot;
        if (ctx.canary_slot > ctx.frame_size) return error.MissingSlot;
        try hardening_emit.emitLegacyCanaryInit(ctx, symbol, ctx.frame_size - ctx.canary_slot);
    }
}

pub fn emitEpilogue(ctx: anytype) !void {
    try encode.encode_ADD64ri(ctx.enc, R.sp, R.x29, 0);
    try encode.encode_LDP64post(ctx.enc, R.x29, R.x30, R.sp, 16);
    if (ctx.hardening.pac) {
        _ = try mir_isel.requireInst(.AUTIASP);
        try encode.encode_AUTIASP(ctx.enc);
    }
    try encode.encode_RET(ctx.enc);
}
