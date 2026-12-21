const std = @import("std");
const mir = @import("../../mir/mir.zig");
const encode = @import("encode.zig");

const AddrOperand = struct {
    base: encode.Reg,
    index: ?encode.Reg = null,
    scale: u8 = 1,
    disp: i32 = 0,
};

fn resolveAddress(ctx: anytype, inst: mir.Inst, base_vreg: ?mir.VReg) !AddrOperand {
    var base: encode.Reg = undefined;
    var disp: i32 = inst.addr_disp;

    if (inst.addr_alloca) |alloca_vreg| {
        const alloca_disp = try ctx.allocaDisp(alloca_vreg);
        const combined: i64 = @as(i64, alloca_disp) + @as(i64, inst.addr_disp);
        if (combined < std.math.minInt(i32) or combined > std.math.maxInt(i32)) {
            return error.OutputTooLarge;
        }
        disp = @intCast(combined);
        base = .rsp;
    } else {
        const vreg = base_vreg orelse return error.MissingSlot;
        const location = try ctx.locationOf(vreg);
        switch (location) {
            .gpr => |reg| base = reg,
            .slot => {
                try ctx.loadRaw(vreg, .rcx);
                base = .rcx;
            },
            else => return error.Unsupported,
        }
    }

    var index_reg: ?encode.Reg = null;
    if (inst.addr_index) |index_vreg| {
        const location = try ctx.locationOf(index_vreg);
        switch (location) {
            .gpr => |reg| index_reg = reg,
            .slot => {
                const scratch: encode.Reg = if (base == .rcx) .rdx else .rcx;
                try ctx.loadRaw(index_vreg, scratch);
                index_reg = scratch;
            },
            else => return error.Unsupported,
        }
    }

    return .{
        .base = base,
        .index = index_reg,
        .scale = inst.addr_scale,
        .disp = disp,
    };
}

fn emitLoadBits(ctx: anytype, dst: encode.Reg, addr: AddrOperand, ty: mir.MirType) !void {
    const bits: u16 = if (ty.isPointer()) 64 else ty.bits;
    if (addr.index) |idx| {
        switch (bits) {
            1, 8 => {
                try ctx.enc.movzxRM8Sib(dst, addr.base, idx, addr.scale, addr.disp);
                if (bits == 1) try ctx.enc.andRegImm32(dst, 1);
            },
            16 => try ctx.enc.movzxRM16Sib(dst, addr.base, idx, addr.scale, addr.disp),
            32 => try ctx.enc.movRM32Sib(dst, addr.base, idx, addr.scale, addr.disp),
            64 => try ctx.enc.movRM64Sib(dst, addr.base, idx, addr.scale, addr.disp),
            else => return error.Unsupported,
        }
        return;
    }
    switch (bits) {
        1, 8 => {
            try ctx.enc.movzxRM8(dst, addr.base, addr.disp);
            if (bits == 1) try ctx.enc.andRegImm32(dst, 1);
        },
        16 => try ctx.enc.movzxRM16(dst, addr.base, addr.disp),
        32 => try ctx.enc.movRM32(dst, addr.base, addr.disp),
        64 => try ctx.enc.movRM64(dst, addr.base, addr.disp),
        else => return error.Unsupported,
    }
}

fn emitStoreBits(ctx: anytype, addr: AddrOperand, src: encode.Reg, ty: mir.MirType) !void {
    const bits: u16 = if (ty.isPointer()) 64 else ty.bits;
    if (addr.index) |idx| {
        switch (bits) {
            1, 8 => try ctx.enc.movMR8Sib(addr.base, idx, addr.scale, addr.disp, src),
            16 => try ctx.enc.movMR16Sib(addr.base, idx, addr.scale, addr.disp, src),
            32 => try ctx.enc.movMR32Sib(addr.base, idx, addr.scale, addr.disp, src),
            64 => try ctx.enc.movMR64Sib(addr.base, idx, addr.scale, addr.disp, src),
            else => return error.Unsupported,
        }
        return;
    }
    switch (bits) {
        1, 8 => try ctx.enc.movMR8(addr.base, addr.disp, src),
        16 => try ctx.enc.movMR16(addr.base, addr.disp, src),
        32 => try ctx.enc.movMR32(addr.base, addr.disp, src),
        64 => try ctx.enc.movMR64(addr.base, addr.disp, src),
        else => return error.Unsupported,
    }
}

fn emitLoadFloat(ctx: anytype, xmm: u8, addr: AddrOperand, ty: mir.MirType) !void {
    if (addr.index) |idx| {
        switch (ty.bits) {
            32 => try ctx.enc.movssLoadSib(xmm, addr.base, idx, addr.scale, addr.disp),
            64 => try ctx.enc.movsdLoadSib(xmm, addr.base, idx, addr.scale, addr.disp),
            else => return error.Unsupported,
        }
        return;
    }
    switch (ty.bits) {
        32 => try ctx.enc.movssLoad(xmm, addr.base, addr.disp),
        64 => try ctx.enc.movsdLoad(xmm, addr.base, addr.disp),
        else => return error.Unsupported,
    }
}

fn emitStoreFloat(ctx: anytype, addr: AddrOperand, xmm: u8, ty: mir.MirType) !void {
    if (addr.index) |idx| {
        switch (ty.bits) {
            32 => try ctx.enc.movssStoreSib(xmm, addr.base, idx, addr.scale, addr.disp),
            64 => try ctx.enc.movsdStoreSib(xmm, addr.base, idx, addr.scale, addr.disp),
            else => return error.Unsupported,
        }
        return;
    }
    switch (ty.bits) {
        32 => try ctx.enc.movssStore(xmm, addr.base, addr.disp),
        64 => try ctx.enc.movsdStore(xmm, addr.base, addr.disp),
        else => return error.Unsupported,
    }
}

pub fn emitAlloca(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const disp = try ctx.allocaDisp(dst);
    if (try ctx.gprLocation(dst)) |dreg| {
        try ctx.enc.leaRM64(dreg, .rsp, disp);
        return;
    }
    try ctx.enc.leaRM64(.rax, .rsp, disp);
    try ctx.storeRaw(dst, .rax);
}

pub fn emitLoad(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const ty = ctx.func.vregs[dst].ty;
    const base_vreg: ?mir.VReg = if (inst.addr_alloca != null) null else inst.operands[0];
    const addr = try resolveAddress(ctx, inst, base_vreg);

    if (ty.isFloat()) {
        if (try ctx.xmmLocation(dst)) |xdst| {
            try emitLoadFloat(ctx, xdst, addr, ty);
            return;
        }
        try emitLoadFloat(ctx, 0, addr, ty);
        try ctx.storeXmm(dst, 0);
        return;
    }

    if (try ctx.gprLocation(dst)) |dreg| {
        try emitLoadBits(ctx, dreg, addr, ty);
        return;
    }
    try emitLoadBits(ctx, .rax, addr, ty);
    try ctx.storeRaw(dst, .rax);
}

pub fn emitStore(ctx: anytype, inst: mir.Inst) !void {
    const value = if (inst.addr_alloca != null) inst.operands[0] else inst.operands[1];
    const ty = ctx.func.vregs[value].ty;
    const base_vreg: ?mir.VReg = if (inst.addr_alloca != null) null else inst.operands[0];
    const addr = try resolveAddress(ctx, inst, base_vreg);

    const value_location = try ctx.locationOf(value);
    switch (value_location) {
        .gpr => |reg| {
            try emitStoreBits(ctx, addr, reg, ty);
            return;
        },
        .xmm => |xmm| {
            if (ty.kind != .float) return error.Unsupported;
            try emitStoreFloat(ctx, addr, xmm, ty);
            return;
        },
        .slot => {},
        .unused => return error.MissingSlot,
    }

    try ctx.loadRaw(value, .rax);
    try emitStoreBits(ctx, addr, .rax, ty);
}

pub fn emitGlobalAddr(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const symbol = switch (inst.extra) {
        .symbol => |s| s,
        else => return error.Unsupported,
    };
    const dst_gpr = try ctx.gprLocation(dst);
    const target_reg: encode.Reg = dst_gpr orelse .rax;
    const field = try ctx.enc.leaRipRel32Placeholder(target_reg);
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
