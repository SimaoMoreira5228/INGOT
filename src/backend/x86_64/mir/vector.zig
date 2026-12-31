const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const encode = @import("x86_64_gen");
const mir_isel = @import("isel.zig");
const vector_move = @import("vector_move.zig");

fn sized(comptime name: []const u8, ymm: bool, args: anytype) !void {
    if (ymm) return @call(.auto, @field(encode, "encode_" ++ name ++ "_256"), args);
    return @call(.auto, @field(encode, "encode_" ++ name), args);
}

pub fn isYmm(ctx: anytype, vreg: mir.VReg) bool {
    return ctx.func.vregs[vreg].ty.isYmm();
}

fn vectorBytes(ctx: anytype, vreg: mir.VReg) i32 {
    return if (isYmm(ctx, vreg)) 32 else 16;
}

fn scratchAddr(ctx: anytype, offset: i32) !encode.AddrMode {
    const disp = try ctx.scratchDisp(offset);
    return .{ .base = ctx.base, .disp = disp };
}

// NOTE: the register a result is built in, which is its own unless it lives on the stack.
pub fn outputRegister(ctx: anytype, dst: mir.VReg) !u8 {
    return try ctx.xmmLocation(dst) orelse 0;
}

pub fn inputRegister(ctx: anytype, vreg: mir.VReg, scratch: u8) !u8 {
    if (try ctx.xmmLocation(vreg)) |held| return held;
    try ctx.loadVector(vreg, scratch);
    return scratch;
}

// NOTE: a VEX memory operand needs no alignment, so a spilled value can be read where it is.
pub fn memoryOperand(ctx: anytype, vreg: mir.VReg) !?encode.AddrMode {
    if (!ctx.enc.vex or try ctx.locationOf(vreg) != .slot) return null;
    return .{ .base = ctx.base, .disp = try ctx.valueDisp(vreg) };
}

fn storeVectorToScratch(ctx: anytype, vreg: mir.VReg, offset: i32) !void {
    try ctx.loadVector(vreg, 0);
    try vector_move.store(ctx, isYmm(ctx, vreg), try scratchAddr(ctx, offset), 0);
}

fn loadVectorFromScratch(ctx: anytype, dst: mir.VReg, offset: i32) !void {
    try vector_move.load(ctx, isYmm(ctx, dst), 0, try scratchAddr(ctx, offset));
    try ctx.storeVector(dst, 0);
}

fn memLoadScalar(ctx: anytype, bits: u16, addr: encode.AddrMode) !void {
    switch (bits) {
        8 => {
            _ = try mir_isel.requireInst(.MOVZX32m8);
            try encode.encode_MOVZX32m8(ctx.enc, .rax, addr);
        },
        16 => {
            _ = try mir_isel.requireInst(.MOVZX32m16);
            try encode.encode_MOVZX32m16(ctx.enc, .rax, addr);
        },
        32 => {
            _ = try mir_isel.requireInst(.MOV32rm);
            try encode.encode_MOV32rm(ctx.enc, .rax, addr);
        },
        64 => {
            _ = try mir_isel.requireInst(.MOV64rm);
            try encode.encode_MOV64rm(ctx.enc, .rax, addr);
        },
        else => return error.Unsupported,
    }
}

fn memStoreScalar(ctx: anytype, bits: u16, addr: encode.AddrMode) !void {
    switch (bits) {
        8 => {
            _ = try mir_isel.requireInst(.MOV8mr);
            try encode.encode_MOV8mr(ctx.enc, .rax, addr);
        },
        16 => {
            _ = try mir_isel.requireInst(.MOV16mr);
            try encode.encode_MOV16mr(ctx.enc, .rax, addr);
        },
        32 => {
            _ = try mir_isel.requireInst(.MOV32mr);
            try encode.encode_MOV32mr(ctx.enc, .rax, addr);
        },
        64 => {
            _ = try mir_isel.requireInst(.MOV64mr);
            try encode.encode_MOV64mr(ctx.enc, .rax, addr);
        },
        else => return error.Unsupported,
    }
}

pub fn emitMove(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    if (dst == src) return;
    const out = try outputRegister(ctx, dst);
    try ctx.storeVector(dst, try inputRegister(ctx, src, out));
}

pub fn emitSplat(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const out_xmm = try ctx.xmmLocation(dst) orelse 0;

    try ctx.loadRaw(src, .rax);
    if (ctx.enc.vex) {
        try emitBroadcast(ctx, inst.ty.bits, isYmm(ctx, dst), out_xmm);
    } else if (inst.ty.bits < 32) {
        const narrow = inst.ty.bits == 8;
        try encode.encode_AND32ri32(ctx.enc, .rax, if (narrow) 0xff else 0xffff);
        try encode.encode_IMUL32rri(ctx.enc, .rax, .rax, if (narrow) 0x01010101 else 0x00010001);
        try encode.encode_MOVDGprXmm32(ctx.enc, out_xmm, .rax);
        try encode.encode_PSHUFD(ctx.enc, out_xmm, out_xmm, 0);
    } else if (inst.ty.bits == 32) {
        _ = try mir_isel.requireInst(.MOVDGprXmm32);
        try encode.encode_MOVDGprXmm32(ctx.enc, out_xmm, .rax);
        const id = try mir_isel.requireVectorSplat(inst.ty, &.{.PSHUFD});
        switch (id) {
            .PSHUFD => try encode.encode_PSHUFD(ctx.enc, out_xmm, out_xmm, 0),
            else => return error.Unsupported,
        }
    } else {
        _ = try mir_isel.requireInst(.MOVQGprXmm64);
        try encode.encode_MOVQGprXmm64(ctx.enc, out_xmm, .rax);
        const id = try mir_isel.requireVectorSplat(inst.ty, &.{.PUNPCKLQDQ});
        switch (id) {
            .PUNPCKLQDQ => try encode.encode_PUNPCKLQDQ(ctx.enc, out_xmm, out_xmm),
            else => return error.Unsupported,
        }
    }

    if (try ctx.xmmLocation(dst) == null) {
        try ctx.storeVector(dst, out_xmm);
    }
}

fn emitBroadcast(ctx: anytype, bits: u16, ymm: bool, out_xmm: u8) !void {
    if (bits == 64) {
        try encode.encode_MOVQGprXmm64(ctx.enc, out_xmm, .rax);
    } else {
        try encode.encode_MOVDGprXmm32(ctx.enc, out_xmm, .rax);
    }
    switch (bits) {
        8 => try sized("VPBROADCASTB", ymm, .{ ctx.enc, out_xmm, out_xmm }),
        16 => try sized("VPBROADCASTW", ymm, .{ ctx.enc, out_xmm, out_xmm }),
        32 => try sized("VPBROADCASTD", ymm, .{ ctx.enc, out_xmm, out_xmm }),
        64 => try sized("VPBROADCASTQ", ymm, .{ ctx.enc, out_xmm, out_xmm }),
        else => return error.Unsupported,
    }
}

pub fn emitExtract(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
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

pub fn emitShuffle(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const lhs = inst.operands[0];
    const rhs = inst.operands[1];
    const mask = switch (inst.extra) {
        .shuffle => |indices| indices,
        else => return error.Unsupported,
    };
    const src_lanes = ctx.func.vregs[lhs].ty.lanes;
    const lane_bytes: i32 = inst.ty.bits / 8;
    const stride = vectorBytes(ctx, lhs);
    const whole = ctx.func.vregs[lhs].ty.totalBits() >= 128 and ctx.func.vregs[dst].ty.totalBits() >= 128;
    if (whole and stride == vectorBytes(ctx, dst) and try emitSingleShuffle(ctx, inst, @intCast(lane_bytes))) return;
    if (ctx.enc.vex and whole) return emitShuffleBytes(ctx, inst);

    try storeVectorToScratch(ctx, lhs, 0);
    try storeVectorToScratch(ctx, rhs, stride);

    for (mask, 0..) |lane, i| {
        const dst_offset = 2 * stride + @as(i32, @intCast(i * @as(u32, @intCast(lane_bytes))));
        if (lane < src_lanes) {
            const src_offset = @as(i32, @intCast(lane * @as(u32, @intCast(lane_bytes))));
            try memLoadScalar(ctx, inst.ty.bits, try scratchAddr(ctx, src_offset));
        } else {
            const src_offset = stride + @as(i32, @intCast((lane - src_lanes) * @as(u32, @intCast(lane_bytes))));
            try memLoadScalar(ctx, inst.ty.bits, try scratchAddr(ctx, src_offset));
        }
        try memStoreScalar(ctx, inst.ty.bits, try scratchAddr(ctx, dst_offset));
    }

    try loadVectorFromScratch(ctx, dst, 2 * stride);
}

// NOTE: `vpshufb` picks only within a 128-bit half, so bytes from the other half are taken from a swapped copy.
fn emitShuffleBytes(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const indices = inst.extra.shuffle;
    const source_size: usize = @intCast(vectorBytes(ctx, inst.operands[0]));
    const result_size: usize = @intCast(vectorBytes(ctx, dst));
    const size = @max(source_size, result_size);
    const ymm = size == 32;
    const lane_bytes: usize = inst.ty.bits / 8;
    var filled = false;

    for ([_]mir.VReg{ inst.operands[0], inst.operands[1] }, 0..) |operand, source| {
        for ([_]bool{ false, true }) |crossed| {
            var picks: [32]u8 = @splat(0x80);
            var used = false;
            var whole = true;
            for (0..result_size) |byte| {
                const from = indices[byte / lane_bytes] * lane_bytes + byte % lane_bytes;
                const offset = from % source_size;
                if (from / source_size == source and (offset / 16 != byte / 16) == crossed) {
                    picks[byte] = @intCast(offset % 16);
                    used = true;
                }
                whole = whole and picks[byte] == byte % 16;
            }
            if (!used) continue;

            if (!whole) try storeTable(ctx, picks[0..size]);
            const target: u8 = if (filled) 1 else 0;
            var held = try inputRegister(ctx, operand, target);
            if (crossed) {
                try encode.encode_VPERMQ_256(ctx.enc, target, held, 0x4e);
                held = target;
            }
            if (!whole) {
                try shuffleByTable(ctx, ymm, target, held);
            } else if (held != target) {
                try vector_move.register(ctx, ymm, target, held);
            }
            if (filled) try sized("POR", ymm, .{ ctx.enc, 0, 1 });
            filled = true;
        }
    }

    try ctx.storeVector(dst, 0);
}

// NOTE: a byte of the result, as its offset into the two sources laid end to end.
fn shuffledByte(indices: []const u32, lane_bytes: usize, byte: usize) usize {
    return indices[byte / lane_bytes] * lane_bytes + byte % lane_bytes;
}

// NOTE: the order `pshufd` gives, when every dword comes whole from the same half of one source.
fn dwordOrder(indices: []const u32, lane_bytes: usize, size: usize, source: usize) ?u8 {
    var order: u8 = 0;
    for (0..size / 4) |dword| {
        const start = shuffledByte(indices, lane_bytes, dword * 4);
        if (start % 4 != 0 or start / size != source) return null;
        for (1..4) |byte| {
            if (shuffledByte(indices, lane_bytes, dword * 4 + byte) != start + byte) return null;
        }

        const from = start % size / 4;
        if (from / 4 != dword / 4) return null;
        const shift: u3 = @intCast(dword % 4 * 2);
        const pick: u8 = @intCast(from % 4);
        if (dword < 4) {
            order |= pick << shift;
        } else if (order >> shift & 3 != pick) {
            return null;
        }
    }
    return order;
}

fn emitSingleShuffle(ctx: anytype, inst: mir.Inst, lane_bytes: usize) !bool {
    const dst = inst.dst orelse return error.MissingSlot;
    const indices = inst.extra.shuffle;
    const size: usize = @intCast(vectorBytes(ctx, dst));
    if (size == 32 and !ctx.enc.vex) return false;

    for (0..2) |source| {
        const order = dwordOrder(indices, lane_bytes, size, source) orelse continue;
        const out = try outputRegister(ctx, dst);
        const held = try inputRegister(ctx, inst.operands[source], out);
        try sized("PSHUFD", size == 32, .{ ctx.enc, out, held, order });
        try ctx.storeVector(dst, out);
        return true;
    }

    for ([_]usize{ 1, 2, 4, 8 }) |width| {
        for ([_]usize{ 0, 1 }) |first| {
            for ([_]usize{ 0, 8 }) |half| {
                const matches = for (0..size) |byte| {
                    const group = byte % 16 / width;
                    const source = first ^ (group & 1);
                    const expected = source * size + byte / 16 * 16 + half + group / 2 * width + byte % width;
                    if (shuffledByte(indices, lane_bytes, byte) != expected) break false;
                } else true;
                if (!matches) continue;

                const out = try outputRegister(ctx, dst);
                const held = try sources(ctx, inst.operands[first], inst.operands[first ^ 1], out, false);
                try emitUnpack(ctx, width, half != 0, size == 32, out, held);
                try ctx.storeVector(dst, out);
                return true;
            }
        }
    }

    if (size != 32) return false;
    var selector: u8 = 0;
    for (0..2) |half| {
        const start = shuffledByte(indices, lane_bytes, half * 16);
        if (start % 16 != 0) return false;
        for (1..16) |byte| {
            if (shuffledByte(indices, lane_bytes, half * 16 + byte) != start + byte) return false;
        }
        selector |= @as(u8, @intCast(start / 16)) << @intCast(half * 4);
    }
    const out = try outputRegister(ctx, dst);
    const low = try inputRegister(ctx, inst.operands[0], 0);
    const high = try inputRegister(ctx, inst.operands[1], 1);
    try encode.encode_VPERM2I128_256(ctx.enc, out, low, high, selector);
    try ctx.storeVector(dst, out);
    return true;
}

fn emitUnpack(ctx: anytype, width: usize, high: bool, ymm: bool, out: u8, held: Sources) !void {
    const first = held.first;
    const second = held.second;
    switch (width) {
        1 => try if (high) binary(ctx, "PUNPCKHBW", ymm, out, first, second) else binary(ctx, "PUNPCKLBW", ymm, out, first, second),
        2 => try if (high) binary(ctx, "PUNPCKHWD", ymm, out, first, second) else binary(ctx, "PUNPCKLWD", ymm, out, first, second),
        4 => try if (high) binary(ctx, "PUNPCKHDQ", ymm, out, first, second) else binary(ctx, "PUNPCKLDQ", ymm, out, first, second),
        else => try if (high) binary(ctx, "PUNPCKHQDQ", ymm, out, first, second) else binary(ctx, "PUNPCKLQDQ", ymm, out, first, second),
    }
}

// NOTE: the table is stored whole where it can be, since a wide load stalls behind narrower stores.
fn storeTable(ctx: anytype, picks: []const u8) !void {
    const table = try scratchAddr(ctx, 0);
    if (picks.len == 16 or std.mem.eql(u8, picks[0..16], picks[16..32])) {
        try encode.encode_MOV64ri(ctx.enc, .rax, std.mem.readInt(u64, picks[0..8], .little));
        try encode.encode_MOVQGprXmm64(ctx.enc, 1, .rax);
        try encode.encode_MOV64ri(ctx.enc, .rax, std.mem.readInt(u64, picks[8..16], .little));
        try encode.encode_VPINSRQ(ctx.enc, 1, 1, .rax, 1);
        if (picks.len == 32) try encode.encode_VINSERTI128_256(ctx.enc, 1, 1, 1, 1);
        return vector_move.store(ctx, picks.len == 32, table, 1);
    }

    var offset: usize = 0;
    while (offset < picks.len) : (offset += 8) {
        const word = std.mem.readInt(u64, picks[offset..][0..8], .little);
        try encode.encode_MOV64ri(ctx.enc, .rax, word);
        try encode.encode_MOV64mr(ctx.enc, .rax, try scratchAddr(ctx, @intCast(offset)));
    }
}

fn shuffleByTable(ctx: anytype, ymm: bool, dst: u8, src: u8) !void {
    const table = try scratchAddr(ctx, 0);
    if (ymm) return encode.encode_VPSHUFBrm_256(ctx.enc, dst, src, table);
    try encode.encode_VPSHUFBrm(ctx.enc, dst, src, table);
}

fn emitIntMul64(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const lhs = inst.operands[0];
    const rhs = inst.operands[1];
    const lanes: usize = inst.ty.lanes;
    const stride = vectorBytes(ctx, dst);

    try storeVectorToScratch(ctx, lhs, 0);
    try storeVectorToScratch(ctx, rhs, stride);

    for (0..lanes) |i| {
        const offset: i32 = @intCast(i * 8);
        _ = try mir_isel.requireInst(.MOV64rm);
        try encode.encode_MOV64rm(ctx.enc, .rax, try scratchAddr(ctx, offset));
        _ = try mir_isel.requireInst(.MOV64rm);
        try encode.encode_MOV64rm(ctx.enc, .rcx, try scratchAddr(ctx, stride + offset));
        _ = try mir_isel.requireInst(.IMUL64rr);
        try encode.encode_IMUL64rr(ctx.enc, .rax, .rcx);
        _ = try mir_isel.requireInst(.MOV64mr);
        try encode.encode_MOV64mr(ctx.enc, .rax, try scratchAddr(ctx, 2 * stride + offset));
    }

    try loadVectorFromScratch(ctx, dst, 2 * stride);
}

// NOTE: lowered code may write a register more than once, so only a lone write counts.
// NOTE: coalescing may make a register a parameter as well, which is a definition with no instruction.
fn soleDefinition(ctx: anytype, vreg: mir.VReg) ?mir.Inst {
    if (std.mem.findScalar(mir.VReg, ctx.func.params, vreg) != null) return null;

    var found: ?mir.Inst = null;
    for (ctx.func.blocks) |block| {
        if (std.mem.findScalar(mir.VReg, block.params, vreg) != null) return null;
        for (block.insts) |def| {
            if (def.dst != vreg) continue;
            if (found != null) return null;
            found = def;
        }
    }
    return found;
}

pub fn constantOf(ctx: anytype, vreg: mir.VReg) ?u64 {
    const scalar = soleDefinition(ctx, vreg) orelse return null;
    return if (scalar.op == .const_int) scalar.imm else null;
}

fn constSplatAmount(ctx: anytype, vreg: mir.VReg) ?u8 {
    const splat = soleDefinition(ctx, vreg) orelse return null;
    if (splat.op != .splat or splat.operands.len != 1) return null;
    const scalar = soleDefinition(ctx, splat.operands[0]) orelse return null;
    if (scalar.op != .const_int or scalar.imm > std.math.maxInt(u8)) return null;
    return @intCast(scalar.imm);
}

fn emitShiftImm(ctx: anytype, inst: mir.Inst, amount: u8) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const lhs = inst.operands[0];
    const out_xmm = try ctx.xmmLocation(dst) orelse 0;
    const expected: []const encode.InstId = switch (inst.op) {
        .shl => if (inst.ty.bits == 32) &.{.PSLLDimm} else &.{.PSLLQimm},
        .lshr => if (inst.ty.bits == 32) &.{.PSRLDimm} else &.{.PSRLQimm},
        .ashr => if (inst.ty.bits == 32) &.{.PSRADimm} else return error.Unsupported,
        else => return error.Unsupported,
    };
    const id = try mir_isel.requireVectorShift(inst.op, inst.ty, expected);

    const first = try firstSource(ctx, lhs, out_xmm);
    switch (id) {
        inline .PSLLDimm, .PSRLDimm, .PSRADimm, .PSLLQimm, .PSRLQimm => |tag| {
            try binary(ctx, @tagName(tag), isYmm(ctx, dst), out_xmm, first, amount);
        },
        else => return error.Unsupported,
    }
    if (try ctx.xmmLocation(dst) == null) {
        try ctx.storeVector(dst, out_xmm);
    }
}

fn emitShiftLanes(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const lhs = inst.operands[0];
    const rhs = inst.operands[1];
    const lanes: usize = inst.ty.lanes;
    const byte_width: i32 = inst.ty.bits / 8;
    const stride = vectorBytes(ctx, dst);

    try storeVectorToScratch(ctx, lhs, 0);
    try storeVectorToScratch(ctx, rhs, stride);

    for (0..lanes) |i| {
        const offset: i32 = @intCast(i * @as(usize, @intCast(byte_width)));
        if (inst.ty.bits == 32) {
            _ = try mir_isel.requireInst(.MOV32rm);
            try encode.encode_MOV32rm(ctx.enc, .rax, try scratchAddr(ctx, offset));
            try encode.encode_MOV32rm(ctx.enc, .rcx, try scratchAddr(ctx, stride + offset));
        } else {
            _ = try mir_isel.requireInst(.MOV64rm);
            try encode.encode_MOV64rm(ctx.enc, .rax, try scratchAddr(ctx, offset));
            try encode.encode_MOV64rm(ctx.enc, .rcx, try scratchAddr(ctx, stride + offset));
        }

        const shift_id = try mir_isel.shiftRegId(inst.op, inst.ty.bits);
        switch (shift_id) {
            .SHL32rCL => try encode.encode_SHL32rCL(ctx.enc, .rax, .rcx),
            .SHR32rCL => try encode.encode_SHR32rCL(ctx.enc, .rax, .rcx),
            .SAR32rCL => try encode.encode_SAR32rCL(ctx.enc, .rax, .rcx),
            .SHL64rCL => try encode.encode_SHL64rCL(ctx.enc, .rax, .rcx),
            .SHR64rCL => try encode.encode_SHR64rCL(ctx.enc, .rax, .rcx),
            .SAR64rCL => try encode.encode_SAR64rCL(ctx.enc, .rax, .rcx),
            else => return error.Unsupported,
        }

        try memStoreScalar(ctx, inst.ty.bits, try scratchAddr(ctx, 2 * stride + offset));
    }

    try loadVectorFromScratch(ctx, dst, 2 * stride);
}

fn hasVariableShift(op: mir.Op, bits: u16) bool {
    return bits == 32 or (bits == 64 and op != .ashr);
}

// NOTE: AVX2 shifts past the lane width give zero or the sign, where IR shifts wrap the amount.
fn emitShiftVariable(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const lhs = inst.operands[0];
    const rhs = inst.operands[1];
    const ymm = isYmm(ctx, dst);
    const out_xmm = try ctx.xmmLocation(dst) orelse 0;
    const amounts = try ctx.xmmLocation(rhs) orelse 0;

    try sized("PCMPEQD", ymm, .{ ctx.enc, 1, 1 });
    if (inst.ty.bits == 32) {
        try sized("PSRLDimm", ymm, .{ ctx.enc, 1, 27 });
    } else {
        try sized("PSRLQimm", ymm, .{ ctx.enc, 1, 58 });
    }
    try ctx.loadVector(rhs, amounts);
    try sized("PAND", ymm, .{ ctx.enc, 1, amounts });
    try ctx.loadVector(lhs, out_xmm);

    const wide = inst.ty.bits == 64;
    switch (inst.op) {
        .shl => if (wide) {
            try sized("VPSLLVQ", ymm, .{ ctx.enc, out_xmm, out_xmm, 1 });
        } else {
            try sized("VPSLLVD", ymm, .{ ctx.enc, out_xmm, out_xmm, 1 });
        },
        .lshr => if (wide) {
            try sized("VPSRLVQ", ymm, .{ ctx.enc, out_xmm, out_xmm, 1 });
        } else {
            try sized("VPSRLVD", ymm, .{ ctx.enc, out_xmm, out_xmm, 1 });
        },
        .ashr => try sized("VPSRAVD", ymm, .{ ctx.enc, out_xmm, out_xmm, 1 }),
        else => return error.Unsupported,
    }
    if (try ctx.xmmLocation(dst) == null) {
        try ctx.storeVector(dst, out_xmm);
    }
}

pub const Sources = struct {
    first: u8,
    second: u8,
};

// NOTE: VEX reads both operands where they are, the legacy form overwrites the first, which is `out`.
pub fn sources(ctx: anytype, lhs: mir.VReg, rhs: mir.VReg, out: u8, commutative: bool) !Sources {
    if (!ctx.enc.vex) return .{ .first = out, .second = try prepareOperands(ctx, lhs, rhs, out, commutative) };
    if (try ctx.xmmLocation(lhs)) |left| return .{ .first = left, .second = try inputRegister(ctx, rhs, 1) };
    if (try ctx.xmmLocation(rhs)) |right| {
        return .{ .first = try inputRegister(ctx, lhs, if (right == out) 1 else out), .second = right };
    }
    const second = try inputRegister(ctx, rhs, 1);
    return .{ .first = try inputRegister(ctx, lhs, out), .second = second };
}

// NOTE: where the first operand of a VEX instruction is, else `out` once it is loaded there.
pub fn firstSource(ctx: anytype, lhs: mir.VReg, out: u8) !u8 {
    if (ctx.enc.vex) return inputRegister(ctx, lhs, out);
    try ctx.loadVector(lhs, out);
    return out;
}

// NOTE: `name` is a two operand instruction with a `_from` form.
fn binary(ctx: anytype, comptime name: []const u8, ymm: bool, out: u8, first: u8, second: anytype) !void {
    if (ctx.enc.vex) return sized(name ++ "_from", ymm, .{ ctx.enc, out, first, second });
    return sized(name, ymm, .{ ctx.enc, out, second });
}

// NOTE: the returned register must not be `out`.
pub fn prepareOperands(ctx: anytype, lhs: mir.VReg, rhs: mir.VReg, out: u8, commutative: bool) !u8 {
    if (try ctx.xmmLocation(rhs)) |right| {
        if (right != out) {
            try ctx.loadVector(lhs, out);
            return right;
        }
        if (commutative) {
            if (try ctx.xmmLocation(lhs)) |left| {
                if (left != out) return left;
            }
        }
    }

    try ctx.loadVector(rhs, 1);
    try ctx.loadVector(lhs, out);
    return 1;
}

fn emitIntBinaryDirect(ctx: anytype, inst: mir.Inst, expected: []const encode.InstId) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const lhs = inst.operands[0];
    const rhs = inst.operands[1];
    const out_xmm = try ctx.xmmLocation(dst) orelse 0;
    const id = try mir_isel.requireVectorBinary(inst.op, inst.ty, expected);

    const commutative = inst.op != .sub;
    var first = lhs;
    var second = rhs;
    if (commutative and try memoryOperand(ctx, second) == null and try memoryOperand(ctx, first) != null) {
        first = rhs;
        second = lhs;
    }
    const spilled = try memoryOperand(ctx, second);
    const held: Sources = if (spilled == null)
        try sources(ctx, first, second, out_xmm, commutative)
    else
        .{ .first = try firstSource(ctx, first, out_xmm), .second = 0 };

    switch (id) {
        inline .PADDB, .PADDW, .PSUBB, .PSUBW, .PMULLW, .PADDD, .PADDQ, .PSUBD, .PSUBQ, .PAND, .POR, .PXOR, .PMULLD => |tag| {
            if (spilled) |address| {
                try binary(ctx, @tagName(tag) ++ "rm", isYmm(ctx, dst), out_xmm, held.first, address);
            } else {
                try binary(ctx, @tagName(tag), isYmm(ctx, dst), out_xmm, held.first, held.second);
            }
        },
        else => return error.Unsupported,
    }
    try ctx.storeVector(dst, out_xmm);
}

pub fn emitCompare(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const pred = switch (inst.extra) {
        .cmp => |p| p,
        else => return error.Unsupported,
    };
    const out_xmm = try ctx.xmmLocation(dst) orelse 0;
    const other = try prepareOperands(ctx, inst.operands[0], inst.operands[1], out_xmm, pred == .eq);
    const ymm = isYmm(ctx, inst.operands[0]);
    switch (pred) {
        .eq => switch (inst.ty.bits) {
            8 => try sized("PCMPEQB", ymm, .{ ctx.enc, out_xmm, other }),
            16 => try sized("PCMPEQW", ymm, .{ ctx.enc, out_xmm, other }),
            32 => try sized("PCMPEQD", ymm, .{ ctx.enc, out_xmm, other }),
            64 => try sized("VPCMPEQQ", ymm, .{ ctx.enc, out_xmm, out_xmm, other }),
            else => return error.Unsupported,
        },
        .sgt => switch (inst.ty.bits) {
            8 => try sized("PCMPGTB", ymm, .{ ctx.enc, out_xmm, other }),
            16 => try sized("PCMPGTW", ymm, .{ ctx.enc, out_xmm, other }),
            32 => try sized("PCMPGTD", ymm, .{ ctx.enc, out_xmm, other }),
            64 => try sized("VPCMPGTQ", ymm, .{ ctx.enc, out_xmm, out_xmm, other }),
            else => return error.Unsupported,
        },
        else => return error.Unsupported,
    }
    if (try ctx.xmmLocation(dst) == null) {
        try ctx.storeVector(dst, out_xmm);
    }
}

pub fn emitGather(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const out = (try ctx.gprLocation(dst)) orelse .rax;
    const ymm = isYmm(ctx, src);
    try ctx.loadVector(src, 0);
    switch (ctx.func.vregs[src].ty.bits) {
        8 => try sized("PMOVMSKB", ymm, .{ ctx.enc, out, 0 }),
        16 => if (ymm) {
            // NOTE: the 256-bit pack interleaves the halves, so the high one is packed from a register.
            try encode.encode_VEXTRACTI128_256(ctx.enc, 0, 1, 1);
            try encode.encode_PACKSSWB(ctx.enc, 0, 1);
            try encode.encode_PMOVMSKB(ctx.enc, out, 0);
        } else {
            try encode.encode_PACKSSWB(ctx.enc, 0, 0);
            try encode.encode_PMOVMSKB(ctx.enc, out, 0);
            try encode.encode_AND32ri32(ctx.enc, out, 0xff);
        },
        32 => try sized("MOVMSKPS", ymm, .{ ctx.enc, out, 0 }),
        64 => try sized("MOVMSKPD", ymm, .{ ctx.enc, out, 0 }),
        else => return error.Unsupported,
    }
    if (try ctx.gprLocation(dst) == null) try ctx.storeRaw(dst, out);
}

pub fn emitIntBinary(ctx: anytype, inst: mir.Inst) !void {
    switch (inst.op) {
        .add => {
            const expected: []const encode.InstId = switch (inst.ty.bits) {
                8 => &.{.PADDB},
                16 => &.{.PADDW},
                32 => &.{.PADDD},
                else => &.{.PADDQ},
            };
            try emitIntBinaryDirect(ctx, inst, expected);
        },
        .sub => {
            const expected: []const encode.InstId = switch (inst.ty.bits) {
                8 => &.{.PSUBB},
                16 => &.{.PSUBW},
                32 => &.{.PSUBD},
                else => &.{.PSUBQ},
            };
            try emitIntBinaryDirect(ctx, inst, expected);
        },
        .and_ => try emitIntBinaryDirect(ctx, inst, &.{.PAND}),
        .or_ => try emitIntBinaryDirect(ctx, inst, &.{.POR}),
        .xor => try emitIntBinaryDirect(ctx, inst, &.{.PXOR}),
        .mul => {
            if (inst.ty.bits == 16) {
                try emitIntBinaryDirect(ctx, inst, &.{.PMULLW});
            } else if (inst.ty.bits == 32) {
                try emitIntBinaryDirect(ctx, inst, &.{.PMULLD});
            } else {
                try emitIntMul64(ctx, inst);
            }
        },
        .shl, .lshr, .ashr => {
            const rhs = inst.operands[1];
            if (constSplatAmount(ctx, rhs)) |amount| {
                if (amount < inst.ty.bits and (inst.op != .ashr or inst.ty.bits == 32)) {
                    try emitShiftImm(ctx, inst, amount);
                    return;
                }
            }
            if (ctx.enc.vex and hasVariableShift(inst.op, inst.ty.bits)) return emitShiftVariable(ctx, inst);
            try emitShiftLanes(ctx, inst);
        },
        else => return error.Unsupported,
    }
}

pub fn emitFloatBinary(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const lhs = inst.operands[0];
    const rhs = inst.operands[1];
    const out_xmm = try ctx.xmmLocation(dst) orelse 0;
    const expected: []const encode.InstId = switch (inst.op) {
        .fadd => if (inst.ty.bits == 32) &.{.ADDPSrr} else &.{.ADDPDrr},
        .fsub => if (inst.ty.bits == 32) &.{.SUBPSrr} else &.{.SUBPDrr},
        .fmul => if (inst.ty.bits == 32) &.{.MULPSrr} else &.{.MULPDrr},
        .fdiv => if (inst.ty.bits == 32) &.{.DIVPSrr} else &.{.DIVPDrr},
        else => return error.Unsupported,
    };
    const id = try mir_isel.requireVectorBinary(inst.op, inst.ty, expected);

    // NOTE: never swap float operands, since that changes which NaN payload survives.
    const held = try sources(ctx, lhs, rhs, out_xmm, false);
    switch (id) {
        inline .ADDPSrr, .ADDPDrr, .SUBPSrr, .SUBPDrr, .MULPSrr, .MULPDrr, .DIVPSrr, .DIVPDrr => |tag| {
            try binary(ctx, @tagName(tag), isYmm(ctx, dst), out_xmm, held.first, held.second);
        },
        else => return error.Unsupported,
    }
    if (try ctx.xmmLocation(dst) == null) {
        try ctx.storeVector(dst, out_xmm);
    }
}

pub fn emitFloatUnary(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const src = inst.operands[0];
    const out_xmm = try ctx.xmmLocation(dst) orelse 0;
    const mask: u64 = if (inst.op == .fneg)
        if (inst.ty.bits == 32) 0x8000000080000000 else 0x8000000000000000
    else if (inst.ty.bits == 32) 0x7FFFFFFF7FFFFFFF else 0x7FFFFFFFFFFFFFFF;
    const expected: []const encode.InstId = switch (inst.op) {
        .fneg => &.{.XORPSrr},
        .fabs => &.{.ANDPDrr},
        else => return error.Unsupported,
    };
    const id = try mir_isel.requireVectorUnary(inst.op, inst.ty, expected);

    _ = try mir_isel.requireInst(.MOV64ri);
    try encode.encode_MOV64ri(ctx.enc, .rax, mask);
    _ = try mir_isel.requireInst(.MOV64mr);
    const ymm = isYmm(ctx, dst);
    var offset: i32 = 0;
    while (offset < vectorBytes(ctx, dst)) : (offset += 8) {
        try encode.encode_MOV64mr(ctx.enc, .rax, try scratchAddr(ctx, offset));
    }
    try vector_move.load(ctx, ymm, 1, try scratchAddr(ctx, 0));

    try ctx.loadVector(src, out_xmm);
    switch (id) {
        inline .XORPSrr, .ANDPDrr => |tag| try sized(@tagName(tag), ymm, .{ ctx.enc, out_xmm, 1 }),
        else => return error.Unsupported,
    }
    if (try ctx.xmmLocation(dst) == null) {
        try ctx.storeVector(dst, out_xmm);
    }
}

pub fn emitInst(ctx: anytype, inst: mir.Inst) !void {
    switch (inst.op) {
        .splat => try emitSplat(ctx, inst),
        .extract => try emitExtract(ctx, inst),
        .insert => try emitInsert(ctx, inst),
        .shuffle => try emitShuffle(ctx, inst),
        else => return error.Unsupported,
    }
}
