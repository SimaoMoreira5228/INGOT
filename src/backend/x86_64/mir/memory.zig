const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const ct = @import("../../../emit/types.zig");
const encode = @import("x86_64_gen");
const mir_x87 = @import("x87.zig");
const mir_config = @import("config.zig");
const mir_isel = @import("isel.zig");
const immediates = @import("immediates.zig");
const frame_emit = @import("frame_emit.zig");
const hardening = @import("../hardening.zig");

const AddrOperand = encode.AddrMode;

// NOTE: must use no scratch register but `rax`.
pub fn resolveAddress(ctx: anytype, inst: mir.Inst, base_vreg: ?mir.VReg) !AddrOperand {
    var base: ?encode.Reg = null;
    var base_slot: ?mir.VReg = null;
    var disp: i32 = inst.addr_disp;

    // NOTE: the offset goes into the relocation, which `relocateAddress` adds once the field exists.
    if (inst.extra == .symbol) return .{ .base = .rbp, .rip = true };

    if (inst.addr_alloca) |alloca_vreg| {
        const alloca_disp = try ctx.allocaDisp(alloca_vreg);
        const combined: i64 = @as(i64, alloca_disp) + @as(i64, inst.addr_disp);
        if (combined < std.math.minInt(i32) or combined > std.math.maxInt(i32)) {
            return error.OutputTooLarge;
        }
        disp = @intCast(combined);
        base = ctx.base;
    } else {
        const vreg = base_vreg orelse return error.MissingSlot;
        switch (try ctx.locationOf(vreg)) {
            .gpr => |id| base = try mir_config.regFromId(id),
            .slot => base_slot = vreg,
            else => return error.Unsupported,
        }
    }

    var index_reg: ?encode.Reg = null;
    if (inst.addr_index) |index_vreg| {
        switch (try ctx.locationOf(index_vreg)) {
            .gpr => |id| index_reg = try mir_config.regFromId(id),
            .slot => {
                try ctx.loadRaw(index_vreg, .rax);
                index_reg = .rax;
                if (base_slot) |vreg| {
                    if (inst.addr_scale != 1) try encode.encode_SHL64ri8(ctx.enc, .rax, std.math.log2_int(u8, inst.addr_scale));
                    try encode.encode_ADD64rm(ctx.enc, .rax, .{ .base = ctx.base, .disp = try ctx.valueDisp(vreg) });
                    return .{ .base = .rax, .index = null, .scale = 1, .disp = disp };
                }
            },
            else => return error.Unsupported,
        }
    }
    if (base_slot) |vreg| {
        try ctx.loadRaw(vreg, .rax);
        base = .rax;
    }

    return .{
        .base = base.?,
        .index = index_reg,
        .scale = inst.addr_scale,
        .disp = disp,
    };
}

// NOTE: `trailing` is the size of the immediate that follows the displacement.
pub fn relocateAddress(ctx: anytype, inst: mir.Inst, trailing: u8) !void {
    const symbol = switch (inst.extra) {
        .symbol => |s| s,
        else => return,
    };
    try ctx.relocs.append(ctx.gpa, .{
        .offset = std.math.cast(u32, ctx.enc.len() - 4 - trailing) orelse return error.OutputTooLarge,
        .symbol = symbol,
        .kind = .pc32,
        .addend = @as(i64, inst.addr_disp) - 4 - trailing,
    });
}

fn usesRax(addr: AddrOperand) bool {
    return addr.base == .rax or (addr.index != null and addr.index.? == .rax);
}

fn emitStoreBorrowing(ctx: anytype, addr: AddrOperand, value: mir.VReg, ty: mir.MirType) !void {
    const save = mir_config.park_fpr;
    const borrowed: encode.Reg = for ([_]encode.Reg{ .rdx, .rcx, .r8 }) |reg| {
        if (reg != addr.base and (addr.index == null or reg != addr.index.?)) break reg;
    } else unreachable;
    try encode.encode_LEA64rm(ctx.enc, .rax, addr);
    try encode.encode_MOVQGprXmm64(ctx.enc, save, borrowed);
    try ctx.loadRaw(value, borrowed);
    try emitStoreBits(ctx, .{ .base = .rax, .index = null, .scale = 1, .disp = 0 }, borrowed, ty);
    try encode.encode_MOVQXmmGpr64(ctx.enc, borrowed, save);
}

fn emitLoadBits(ctx: anytype, dst: encode.Reg, addr: AddrOperand, ty: mir.MirType) !void {
    const bits: u16 = if (ty.isPointer()) 64 else ty.bits;
    if (addr.index) |idx| {
        switch (bits) {
            1, 8 => try encode.encode_MOVZX32m8(ctx.enc, dst, .{ .base = addr.base, .index = idx, .scale = addr.scale, .disp = addr.disp }),
            16 => try encode.encode_MOVZX32m16(ctx.enc, dst, .{ .base = addr.base, .index = idx, .scale = addr.scale, .disp = addr.disp }),
            32 => try encode.encode_MOV32rm(ctx.enc, dst, .{ .base = addr.base, .index = idx, .scale = addr.scale, .disp = addr.disp }),
            64 => try encode.encode_MOV64rm(ctx.enc, dst, .{ .base = addr.base, .index = idx, .scale = addr.scale, .disp = addr.disp }),
            else => return error.Unsupported,
        }
        return;
    }
    switch (bits) {
        1, 8 => try encode.encode_MOVZX32m8(ctx.enc, dst, addr),
        16 => try encode.encode_MOVZX32m16(ctx.enc, dst, addr),
        32 => try encode.encode_MOV32rm(ctx.enc, dst, addr),
        64 => try encode.encode_MOV64rm(ctx.enc, dst, addr),
        else => return error.Unsupported,
    }
}

fn emitStoreBits(ctx: anytype, addr: AddrOperand, src: encode.Reg, ty: mir.MirType) !void {
    const bits: u16 = if (ty.isPointer()) 64 else ty.bits;
    if (addr.index) |idx| {
        switch (bits) {
            1, 8 => try encode.encode_MOV8mr(ctx.enc, src, .{ .base = addr.base, .index = idx, .scale = addr.scale, .disp = addr.disp }),
            16 => try encode.encode_MOV16mr(ctx.enc, src, .{ .base = addr.base, .index = idx, .scale = addr.scale, .disp = addr.disp }),
            32 => try encode.encode_MOV32mr(ctx.enc, src, .{ .base = addr.base, .index = idx, .scale = addr.scale, .disp = addr.disp }),
            64 => try encode.encode_MOV64mr(ctx.enc, src, .{ .base = addr.base, .index = idx, .scale = addr.scale, .disp = addr.disp }),
            else => return error.Unsupported,
        }
        return;
    }
    switch (bits) {
        1, 8 => try encode.encode_MOV8mr(ctx.enc, src, addr),
        16 => try encode.encode_MOV16mr(ctx.enc, src, addr),
        32 => try encode.encode_MOV32mr(ctx.enc, src, addr),
        64 => try encode.encode_MOV64mr(ctx.enc, src, addr),
        else => return error.Unsupported,
    }
}

fn emitLoadFloat(ctx: anytype, xmm: u8, addr: AddrOperand, ty: mir.MirType) !void {
    if (addr.index) |idx| {
        switch (ty.bits) {
            32 => try encode.encode_MOVSSrm(ctx.enc, xmm, .{ .base = addr.base, .index = idx, .scale = addr.scale, .disp = addr.disp }),
            64 => try encode.encode_MOVSDrm(ctx.enc, xmm, .{ .base = addr.base, .index = idx, .scale = addr.scale, .disp = addr.disp }),
            else => return error.Unsupported,
        }
        return;
    }
    switch (ty.bits) {
        32 => try encode.encode_MOVSSrm(ctx.enc, xmm, addr),
        64 => try encode.encode_MOVSDrm(ctx.enc, xmm, addr),
        else => return error.Unsupported,
    }
}

fn emitStoreFloat(ctx: anytype, addr: AddrOperand, xmm: u8, ty: mir.MirType) !void {
    if (addr.index) |idx| {
        switch (ty.bits) {
            32 => try encode.encode_MOVSSmr(ctx.enc, xmm, .{ .base = addr.base, .index = idx, .scale = addr.scale, .disp = addr.disp }),
            64 => try encode.encode_MOVSDmr(ctx.enc, xmm, .{ .base = addr.base, .index = idx, .scale = addr.scale, .disp = addr.disp }),
            else => return error.Unsupported,
        }
        return;
    }
    switch (ty.bits) {
        32 => try encode.encode_MOVSSmr(ctx.enc, xmm, addr),
        64 => try encode.encode_MOVSDmr(ctx.enc, xmm, addr),
        else => return error.Unsupported,
    }
}

fn loadName(buf: []u8, ty: mir.MirType, bits: u16) ![]const u8 {
    const kind: []const u8 = if (ty.isFloat()) "f" else "i";
    const name_bits: u16 = if (!ty.isFloat() and bits == 1) 8 else bits;
    return mir_isel.patternName(buf, "load", kind, name_bits);
}

fn storeName(buf: []u8, ty: mir.MirType, bits: u16) ![]const u8 {
    const kind: []const u8 = if (ty.isFloat()) "f" else "i";
    const name_bits: u16 = if (!ty.isFloat() and bits == 1) 8 else bits;
    return mir_isel.patternName(buf, "store", kind, name_bits);
}

fn validateLoad(ty: mir.MirType, bits: u16) !void {
    var name_buf: [32]u8 = undefined;
    const name = try loadName(&name_buf, ty, bits);
    if (ty.isFloat()) {
        if (bits != 32 and bits != 64) return error.Unsupported;
        const expected: []const encode.InstId = if (bits == 32) &.{.MOVSSrm} else &.{.MOVSDrm};
        _ = try mir_isel.requireOpName(name, 1, expected);
        return;
    }
    const expected: []const encode.InstId = switch (bits) {
        1, 8 => &.{.MOVZX32m8},
        16 => &.{.MOVZX32m16},
        32 => &.{.MOV32rm},
        64 => &.{.MOV64rm},
        else => return error.Unsupported,
    };
    _ = try mir_isel.requireOpName(name, 1, expected);
}

fn validateStore(ty: mir.MirType, bits: u16) !void {
    var name_buf: [32]u8 = undefined;
    const name = try storeName(&name_buf, ty, bits);
    if (ty.isFloat()) {
        if (bits != 32 and bits != 64) return error.Unsupported;
        const expected: []const encode.InstId = if (bits == 32) &.{.MOVSSmr} else &.{.MOVSDmr};
        _ = try mir_isel.requireOpName(name, 2, expected);
        return;
    }
    const expected: []const encode.InstId = switch (bits) {
        1, 8 => &.{.MOV8mr},
        16 => &.{.MOV16mr},
        32 => &.{.MOV32mr},
        64 => &.{.MOV64mr},
        else => return error.Unsupported,
    };
    _ = try mir_isel.requireOpName(name, 2, expected);
}

pub fn emitVaArea(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    try encode.encode_LEA64rm(ctx.enc, .rax, try frame_emit.incomingAddress(ctx, 0));
    try ctx.storeRaw(dst, .rax);
}

pub fn emitAlloca(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    // NOTE: loads and stores of the slot address it themselves and are not counted as uses.
    if (ctx.use_counts[dst] == 0 and !ctx.hardening.init_locals_zero and ctx.func.gc_strategy == null) return;

    _ = try mir_isel.requirePattern(.ptradd, 64, null, &.{.LEA64rm});
    const disp = try ctx.allocaDisp(dst);
    const size = switch (inst.extra) {
        .alloca => |a| a.bytes,
        else => return error.Unsupported,
    };
    if (size > std.math.maxInt(u32)) return error.OutputTooLarge;
    const bytes: u32 = @intCast(size);
    if (try ctx.gprLocation(dst)) |dreg| {
        try encode.encode_LEA64rm(ctx.enc, dreg, .{ .base = ctx.base, .disp = disp });
        if (ctx.hardening.init_locals_zero) {
            try hardening.emitZeroMemoryPreserve(ctx, dreg, bytes);
        }
        return;
    }
    try encode.encode_LEA64rm(ctx.enc, .rax, .{ .base = ctx.base, .disp = disp });
    try ctx.storeRaw(dst, .rax);
    if (ctx.hardening.init_locals_zero) {
        try hardening.emitZeroMemoryFromRax(ctx, bytes);
    }
}

fn emitVectorLoadMemory(ctx: anytype, dst_xmm: u8, addr: AddrOperand, ty: mir.MirType) !void {
    if (ty.isYmm()) return encode.encode_MOVDQUrm_256(ctx.enc, dst_xmm, addr);
    const expected: []const encode.InstId = if (ty.totalBits() == 128) &.{.MOVDQUrm} else &.{.MOVQrm};
    const id = try mir_isel.requireVectorLoad(ty, expected);
    switch (id) {
        .MOVDQUrm => try encode.encode_MOVDQUrm(ctx.enc, dst_xmm, addr),
        .MOVQrm => try encode.encode_MOVQrm(ctx.enc, dst_xmm, addr),
        else => return error.Unsupported,
    }
}

fn emitVectorStoreMemory(ctx: anytype, addr: AddrOperand, src_xmm: u8, ty: mir.MirType) !void {
    if (ty.isYmm()) return encode.encode_MOVDQUmr_256(ctx.enc, src_xmm, addr);
    const expected: []const encode.InstId = if (ty.totalBits() == 128) &.{.MOVDQUmr} else &.{.MOVQmr};
    const id = try mir_isel.requireVectorStore(ty, expected);
    switch (id) {
        .MOVDQUmr => try encode.encode_MOVDQUmr(ctx.enc, src_xmm, addr),
        .MOVQmr => try encode.encode_MOVQmr(ctx.enc, src_xmm, addr),
        else => return error.Unsupported,
    }
}

fn emitLoadInteger(ctx: anytype, inst: mir.Inst, dst: encode.Reg, addr: AddrOperand, ty: mir.MirType) !void {
    try emitLoadBits(ctx, dst, addr, ty);
    try relocateAddress(ctx, inst, 0);
    if (!ty.isPointer() and ty.bits == 1) try encode.encode_AND32ri8(ctx.enc, dst, 1);
}

// NOTE: returns the size of the immediate, which the relocation of a symbol has to step back over.
fn emitStoreImmediate(ctx: anytype, addr: AddrOperand, value: u64, ty: mir.MirType) !u8 {
    const bits: u16 = if (ty.isPointer()) 64 else ty.bits;
    const imm: i32 = @bitCast(@as(u32, @truncate(value)));
    switch (bits) {
        1, 8 => {
            try encode.encode_MOV8mi(ctx.enc, addr, @truncate(imm));
            return 1;
        },
        16 => {
            try encode.encode_MOV16mi(ctx.enc, addr, @truncate(imm));
            return 2;
        },
        32 => try encode.encode_MOV32mi(ctx.enc, addr, imm),
        64 => try encode.encode_MOV64mi(ctx.enc, addr, imm),
        else => return error.Unsupported,
    }
    return 4;
}

pub fn emitLoad(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const ty = ctx.func.vregs[dst].ty;
    const addr = try resolveAddress(ctx, inst, inst.baseOperand());

    if (ty.isX87()) {
        try encode.encode_MOVDQUrm(ctx.enc, 0, addr);
        try ctx.storeVector(dst, 0);
        return;
    }

    if (ty.isVector()) {
        if (try ctx.xmmLocation(dst)) |xdst| {
            try emitVectorLoadMemory(ctx, xdst, addr, ty);
            try relocateAddress(ctx, inst, 0);
            return;
        }
        try emitVectorLoadMemory(ctx, 0, addr, ty);
        try relocateAddress(ctx, inst, 0);
        try ctx.storeVector(dst, 0);
        return;
    }

    const bits: u16 = if (ty.isPointer()) 64 else ty.bits;
    try validateLoad(ty, bits);

    if (ty.isFloat()) {
        if (try ctx.xmmLocation(dst)) |xdst| {
            try emitLoadFloat(ctx, xdst, addr, ty);
            try relocateAddress(ctx, inst, 0);
            return;
        }
        try emitLoadFloat(ctx, 0, addr, ty);
        try relocateAddress(ctx, inst, 0);
        try ctx.storeXmm(dst, 0);
        return;
    }

    if (try ctx.gprLocation(dst)) |dreg| {
        try emitLoadInteger(ctx, inst, dreg, addr, ty);
        return;
    }
    try emitLoadInteger(ctx, inst, .rax, addr, ty);
    try ctx.storeRaw(dst, .rax);
}

pub fn emitStore(ctx: anytype, inst: mir.Inst) !void {
    const value = inst.storedValue();
    const ty = ctx.func.vregs[value].ty;
    const addr = try resolveAddress(ctx, inst, inst.baseOperand());

    if (ty.isX87()) return mir_x87.emitStore(ctx, value, addr);

    if (ty.isVector()) {
        switch (try ctx.locationOf(value)) {
            .fpr => |xmm| {
                try emitVectorStoreMemory(ctx, addr, xmm, ty);
                try relocateAddress(ctx, inst, 0);
                return;
            },
            .slot => {
                try ctx.loadVector(value, 0);
                try emitVectorStoreMemory(ctx, addr, 0, ty);
                try relocateAddress(ctx, inst, 0);
                return;
            },
            .gpr => return error.Unsupported,
            .unused => return error.MissingSlot,
        }
    }

    const bits: u16 = if (ty.isPointer()) 64 else ty.bits;
    try validateStore(ty, bits);

    if (immediates.stored(ctx, inst)) |imm| {
        const trailing = try emitStoreImmediate(ctx, addr, imm, ty);
        try relocateAddress(ctx, inst, trailing);
        return;
    }

    const value_location = try ctx.locationOf(value);
    switch (value_location) {
        .gpr => |id| {
            if (ty.kind == .float) return error.Unsupported;
            const reg = try mir_config.regFromId(id);
            try emitStoreBits(ctx, addr, reg, ty);
            try relocateAddress(ctx, inst, 0);
            return;
        },
        .fpr => |xmm| {
            if (ty.kind != .float) return error.Unsupported;
            try emitStoreFloat(ctx, addr, xmm, ty);
            try relocateAddress(ctx, inst, 0);
            return;
        },
        .slot => {
            if (ty.kind == .float) {
                try ctx.loadFloat(value, 0);
                try emitStoreFloat(ctx, addr, 0, ty);
                try relocateAddress(ctx, inst, 0);
                return;
            }
        },
        .unused => return error.MissingSlot,
    }

    if (usesRax(addr)) return emitStoreBorrowing(ctx, addr, value, ty);
    try ctx.loadRaw(value, .rax);
    try emitStoreBits(ctx, addr, .rax, ty);
    try relocateAddress(ctx, inst, 0);
}

// NOTE: initial-exec TLS; the linker may relax this exact sequence.
fn emitThreadLocalAddr(ctx: anytype, dst: mir.VReg, symbol: []const u8) !void {
    const location = try ctx.gprLocation(dst);
    const target: encode.Reg = location orelse .rax;
    try encode.encode_XOR32rr(ctx.enc, target, target);
    try encode.encode_MOV64rm_fs(ctx.enc, target, .{ .base = target, .disp = 0 });
    try encode.encode_ADD64rip(ctx.enc, target, 0);
    try ctx.relocs.append(ctx.gpa, .{
        .offset = std.math.cast(u32, ctx.enc.len() - 4) orelse return error.OutputTooLarge,
        .symbol = symbol,
        .kind = .x86_gottpoff,
        .addend = -4,
    });
    if (location == null) try ctx.storeRaw(dst, target);
}

fn relocateLast(ctx: anytype, symbol: []const u8, kind: ct.RelocKind) !void {
    try ctx.relocs.append(ctx.gpa, .{
        .offset = std.math.cast(u32, ctx.enc.len() - 4) orelse return error.OutputTooLarge,
        .symbol = symbol,
        .kind = kind,
        .addend = -4,
    });
}

pub fn emitGotLoad(ctx: anytype, reg: encode.Reg, symbol: []const u8) !void {
    try encode.encode_MOV64rip(ctx.enc, reg, 0);
    try relocateLast(ctx, symbol, .x86_gotpcrel);
}

// NOTE: a TLS descriptor resolver preserves every register but `rax` and the flags.
fn emitDescribedThreadLocalAddr(ctx: anytype, dst: mir.VReg, symbol: []const u8) !void {
    try encode.encode_LEA64rip(ctx.enc, .rax, 0);
    try relocateLast(ctx, symbol, .x86_tlsdesc);
    try ctx.relocs.append(ctx.gpa, .{
        .offset = std.math.cast(u32, ctx.enc.len()) orelse return error.OutputTooLarge,
        .symbol = symbol,
        .kind = .x86_tlsdesc_call,
        .addend = 0,
    });
    try encode.encode_CALL64m(ctx.enc, .{ .base = .rax, .disp = 0 });
    try encode.encode_XOR32rr(ctx.enc, .rcx, .rcx);
    try encode.encode_MOV64rm_fs(ctx.enc, .rcx, .{ .base = .rcx, .disp = 0 });
    try encode.encode_ADD64rr(ctx.enc, .rax, .rcx);
    try ctx.storeRaw(dst, .rax);
}

pub fn emitGlobalAddr(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    if (inst.extra == .tls_symbol) return emitThreadLocalAddr(ctx, dst, inst.extra.tls_symbol);
    if (inst.extra == .tls_descriptor) return emitDescribedThreadLocalAddr(ctx, dst, inst.extra.tls_descriptor);
    if (inst.extra == .got_symbol) {
        const reg: encode.Reg = (try ctx.gprLocation(dst)) orelse .rax;
        try emitGotLoad(ctx, reg, inst.extra.got_symbol);
        if (try ctx.gprLocation(dst) == null) try ctx.storeRaw(dst, reg);
        return;
    }
    const symbol = switch (inst.extra) {
        .symbol => |s| s,
        else => return error.Unsupported,
    };
    _ = try mir_isel.requireOpName("global_addr", 1, &.{.LEA64rip});
    const dst_gpr = try ctx.gprLocation(dst);
    const target_reg: encode.Reg = dst_gpr orelse .rax;
    try encode.encode_LEA64rip(ctx.enc, target_reg, 0);
    const field = ctx.enc.len() - 4;
    if (field > std.math.maxInt(u32)) return error.OutputTooLarge;
    try ctx.relocs.append(ctx.gpa, .{
        .offset = @intCast(field),
        .symbol = symbol,
        .kind = .pc32,
        .addend = -4,
    });
    if (dst_gpr == null) {
        try ctx.storeRaw(dst, .rax);
    }
}

fn emitDynamicSize(ctx: anytype, inst: mir.Inst, element: u64, dst: encode.Reg) !void {
    try ctx.loadRaw(inst.operands[0], dst);
    if (element != 1) {
        const factor = std.math.cast(i32, element) orelse return error.OutputTooLarge;
        try encode.encode_IMUL64rri(ctx.enc, dst, dst, factor);
    }
    try encode.encode_ADD64ri32(ctx.enc, dst, 15);
    try encode.encode_AND64ri32(ctx.enc, dst, -16);
}

// SECURITY: each page is touched on the way, so that the guard page cannot be jumped over.
pub fn emitDynamicAlloca(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const info = switch (inst.extra) {
        .alloca => |a| a,
        else => return error.Unsupported,
    };
    try emitDynamicSize(ctx, inst, info.bytes, .rdx);

    const loop = try ctx.newLabel();
    const final = try ctx.newLabel();
    try ctx.bindLabel(loop);
    try encode.encode_CMP64ri32(ctx.enc, .rdx, 4096);
    try ctx.emitJcc(.be, final);
    try encode.encode_SUB64ri32(ctx.enc, .rsp, 4096);
    try encode.encode_MOV64rm(ctx.enc, .rax, .{ .base = .rsp, .disp = 0 });
    try encode.encode_SUB64ri32(ctx.enc, .rdx, 4096);
    try ctx.emitJmp(loop);
    try ctx.bindLabel(final);
    try encode.encode_SUB64rr(ctx.enc, .rsp, .rdx);
    try encode.encode_MOV64rm(ctx.enc, .rax, .{ .base = .rsp, .disp = 0 });

    const outgoing: i32 = @intCast(ctx.frame.outgoing);
    if (ctx.hardening.init_locals_zero) {
        const zero = try ctx.newLabel();
        const done = try ctx.newLabel();
        try emitDynamicSize(ctx, inst, info.bytes, .rdx);
        try encode.encode_TEST64rr(ctx.enc, .rdx, .rdx);
        try ctx.emitJcc(.e, done);
        try encode.encode_XOR32rr(ctx.enc, .rax, .rax);
        try ctx.bindLabel(zero);
        const at = encode.AddrMode{ .base = .rsp, .index = .rdx, .scale = 1, .disp = outgoing - 8 };
        try encode.encode_MOV64mr(ctx.enc, .rax, at);
        try encode.encode_SUB64ri32(ctx.enc, .rdx, 8);
        try ctx.emitJcc(.ne, zero);
        try ctx.bindLabel(done);
    }
    try encode.encode_LEA64rm(ctx.enc, .rax, .{ .base = .rsp, .disp = outgoing });
    try ctx.storeRaw(dst, .rax);
}
