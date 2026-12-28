const encode = @import("x86_64_gen");
const mir_isel = @import("isel.zig");

pub fn register(ctx: anytype, ymm: bool, dst: u8, src: u8) !void {
    if (ymm) return encode.encode_MOVDQUrr_256(ctx.enc, dst, src);
    _ = try mir_isel.requireInst(.MOVDQUrr);
    try encode.encode_MOVDQUrr(ctx.enc, dst, src);
}

pub fn load(ctx: anytype, ymm: bool, dst: u8, address: encode.AddrMode) !void {
    if (ymm) return encode.encode_MOVDQUrm_256(ctx.enc, dst, address);
    _ = try mir_isel.requireInst(.MOVDQUrm);
    try encode.encode_MOVDQUrm(ctx.enc, dst, address);
}

pub fn store(ctx: anytype, ymm: bool, address: encode.AddrMode, src: u8) !void {
    if (ymm) return encode.encode_MOVDQUmr_256(ctx.enc, src, address);
    _ = try mir_isel.requireInst(.MOVDQUmr);
    try encode.encode_MOVDQUmr(ctx.enc, src, address);
}
