const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const ct = @import("../../../emit/types.zig");
const encode = @import("aarch64_gen");
const move_imm = @import("../move_imm.zig");
const mir_isel = @import("isel.zig");
const hardening_emit = @import("../hardening.zig");

const R = encode.Regs;

fn addDisp(ctx: anytype, reg: encode.Reg, disp: i64) !void {
    if (disp == 0) return;
    if (disp > 0 and disp <= 4095) {
        try encode.encode_ADD64ri(ctx.enc, reg, reg, @intCast(disp));
        return;
    }
    if (disp < 0 and -disp <= 4095) {
        try encode.encode_SUB64ri(ctx.enc, reg, reg, @intCast(-disp));
        return;
    }
    move_imm.emit(ctx.enc, R.x17, @bitCast(disp)) catch return error.InvalidImmediate;
    try encode.encode_ADD64rr(ctx.enc, reg, reg, R.x17);
}

fn scaleIndex(ctx: anytype, reg: encode.Reg, scale: u8) !void {
    switch (scale) {
        1 => return,
        2 => try encode.encode_ADD64rr(ctx.enc, reg, reg, reg),
        4 => {
            try encode.encode_ADD64rr(ctx.enc, reg, reg, reg);
            try encode.encode_ADD64rr(ctx.enc, reg, reg, reg);
        },
        8 => {
            try encode.encode_ADD64rr(ctx.enc, reg, reg, reg);
            try encode.encode_ADD64rr(ctx.enc, reg, reg, reg);
            try encode.encode_ADD64rr(ctx.enc, reg, reg, reg);
        },
        else => return error.UnsupportedScale,
    }
}

pub fn computeAddress(ctx: anytype, inst: mir.Inst, base_vreg: ?mir.VReg, out_reg: encode.Reg) !void {
    if (inst.addr_alloca) |alloca_vreg| {
        const alloca_disp = try ctx.allocaDisp(alloca_vreg);
        try encode.encode_ADD64ri(ctx.enc, out_reg, ctx.base, 0);
        const disp = @as(i64, alloca_disp) + @as(i64, inst.addr_disp);
        try addDisp(ctx, out_reg, disp);
    } else {
        const base = base_vreg orelse return error.MissingSlot;
        try ctx.loadGprWithScratch(base, out_reg, R.x17);
        try addDisp(ctx, out_reg, @as(i64, inst.addr_disp));
    }

    if (inst.addr_index) |index_vreg| {
        try ctx.loadGprWithScratch(index_vreg, R.x17, R.x8);
        const index_ty = ctx.func.vregs[index_vreg].ty;
        if (index_ty.kind == .int and index_ty.bits < 64) {
            try ctx.signExtend64(R.x17, index_ty.bits);
        }
        try scaleIndex(ctx, R.x17, inst.addr_scale);
        try encode.encode_ADD64rr(ctx.enc, out_reg, out_reg, R.x17);
    }
}

fn bitsFor(ty: mir.MirType) u16 {
    if (ty.isPointer()) return 64;
    return ty.bits;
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

// NOTE: in a register add, number 31 names the zero register, so the stack pointer is copied out first.
fn emitStackAddress(ctx: anytype, dst: encode.Reg, offset: u64) !void {
    if (offset <= 4095) {
        try encode.encode_ADD64ri(ctx.enc, dst, ctx.base, @intCast(offset));
        return;
    }
    const scratch = if (dst == R.x17) R.x16 else R.x17;
    try encode.encode_ADD64ri(ctx.enc, dst, ctx.base, 0);
    move_imm.emit(ctx.enc, scratch, offset) catch return error.InvalidImmediate;
    try encode.encode_ADD64rr(ctx.enc, dst, dst, scratch);
}

pub fn emitVaArea(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    try emitStackAddress(ctx, R.x16, ctx.total_frame + 16);
    try ctx.storeRaw(dst, R.x16);
}

pub fn emitAlloca(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const disp = try ctx.allocaDisp(dst);
    const size = switch (inst.extra) {
        .alloca => |a| a.bytes,
        else => return error.Unsupported,
    };
    if (size > std.math.maxInt(u32) or disp < 0) return error.OutputTooLarge;
    const bytes: u32 = @intCast(size);
    const location = try ctx.gprLocation(dst);
    const address = location orelse R.x16;
    try emitStackAddress(ctx, address, @intCast(disp));
    if (location == null) try ctx.storeRaw(dst, address);
    if (ctx.hardening.init_locals_zero) {
        try hardening_emit.emitZeroMemory(ctx, address, bytes);
    }
}

pub fn emitLoad(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const ty = ctx.func.vregs[dst].ty;
    const bits = bitsFor(ty);
    const base_vreg: ?mir.VReg = if (inst.addr_alloca != null) null else inst.operands[0];
    try computeAddress(ctx, inst, base_vreg, R.x16);

    var name_buf: [32]u8 = undefined;
    if (ty.isFloat()) {
        if (bits != 32 and bits != 64) return error.Unsupported;
        const name = try loadName(&name_buf, ty, bits);
        const expected: []const encode.InstId = if (bits == 32) &.{.LDRSrt} else &.{.LDRDrt};
        const id = try mir_isel.requireOpName(name, 1, expected);
        if (try ctx.fprLocation(dst)) |dreg| {
            switch (id) {
                .LDRSrt => try encode.encode_LDRSrt(ctx.enc, dreg, R.x16, 0),
                .LDRDrt => try encode.encode_LDRDrt(ctx.enc, dreg, R.x16, 0),
                else => return error.Unsupported,
            }
            return;
        }
        switch (id) {
            .LDRSrt => try encode.encode_LDRSrt(ctx.enc, 0, R.x16, 0),
            .LDRDrt => try encode.encode_LDRDrt(ctx.enc, 0, R.x16, 0),
            else => return error.Unsupported,
        }
        try ctx.storeXmm(dst, 0);
        return;
    }

    const name = try loadName(&name_buf, ty, bits);
    const expected: []const encode.InstId = switch (bits) {
        1, 8 => &.{.LDR8rt},
        16 => &.{.LDR16rt},
        32 => &.{.LDR32rt},
        64 => &.{.LDR64rt},
        else => return error.Unsupported,
    };
    const id = try mir_isel.requireOpName(name, 1, expected);
    const out_reg: encode.Reg = (try ctx.gprLocation(dst)) orelse R.x17;
    switch (id) {
        .LDR8rt => try encode.encode_LDR8rt(ctx.enc, out_reg, R.x16, 0),
        .LDR16rt => try encode.encode_LDR16rt(ctx.enc, out_reg, R.x16, 0),
        .LDR32rt => try encode.encode_LDR32rt(ctx.enc, out_reg, R.x16, 0),
        .LDR64rt => try encode.encode_LDR64rt(ctx.enc, out_reg, R.x16, 0),
        else => return error.Unsupported,
    }
    if (bits == 1) {
        try ctx.canonicalizeReg(out_reg, 1);
    }
    if (try ctx.gprLocation(dst) == null) {
        try ctx.storeRaw(dst, out_reg);
    }
}

pub fn emitStore(ctx: anytype, inst: mir.Inst) !void {
    const value = if (inst.addr_alloca != null) inst.operands[0] else inst.operands[1];
    const ty = ctx.func.vregs[value].ty;
    const bits = bitsFor(ty);
    const base_vreg: ?mir.VReg = if (inst.addr_alloca != null) null else inst.operands[0];
    try computeAddress(ctx, inst, base_vreg, R.x16);

    var name_buf: [32]u8 = undefined;
    if (ty.isFloat()) {
        if (bits != 32 and bits != 64) return error.Unsupported;
        const name = try storeName(&name_buf, ty, bits);
        const expected: []const encode.InstId = if (bits == 32) &.{.STRSrt} else &.{.STRDrt};
        const id = try mir_isel.requireOpName(name, 2, expected);
        const value_reg: encode.FReg = if (try ctx.fprLocation(value)) |reg| reg else blk: {
            try ctx.loadSlotFprUsing(0, try ctx.valueDisp(value), bits, R.x8);
            break :blk 0;
        };
        switch (id) {
            .STRSrt => try encode.encode_STRSrt(ctx.enc, value_reg, R.x16, 0),
            .STRDrt => try encode.encode_STRDrt(ctx.enc, value_reg, R.x16, 0),
            else => return error.Unsupported,
        }
        return;
    }

    const name = try storeName(&name_buf, ty, bits);
    const expected: []const encode.InstId = switch (bits) {
        1, 8 => &.{.STR8rt},
        16 => &.{.STR16rt},
        32 => &.{.STR32rt},
        64 => &.{.STR64rt},
        else => return error.Unsupported,
    };
    const id = try mir_isel.requireOpName(name, 2, expected);
    const value_reg: encode.Reg = if (try ctx.gprLocation(value)) |reg| reg else blk: {
        const location = try ctx.locationOf(value);
        switch (location) {
            .slot => try ctx.loadSlotGprUsing(R.x17, try ctx.valueDisp(value), R.x8),
            else => return error.Unsupported,
        }
        break :blk R.x17;
    };
    switch (id) {
        .STR8rt => try encode.encode_STR8rt(ctx.enc, value_reg, R.x16, 0),
        .STR16rt => try encode.encode_STR16rt(ctx.enc, value_reg, R.x16, 0),
        .STR32rt => try encode.encode_STR32rt(ctx.enc, value_reg, R.x16, 0),
        .STR64rt => try encode.encode_STR64rt(ctx.enc, value_reg, R.x16, 0),
        else => return error.Unsupported,
    }
}

fn emitThreadLocalAddr(ctx: anytype, dst: mir.VReg, symbol: []const u8) !void {
    const location = try ctx.gprLocation(dst);
    const target: encode.Reg = location orelse R.x16;
    const page = std.math.cast(u32, ctx.enc.len()) orelse return error.OutputTooLarge;
    try encode.encode_ADRP(ctx.enc, R.x17, 0, 0);
    try ctx.relocs.append(ctx.gpa, .{ .offset = page, .symbol = symbol, .kind = .aarch64_tlsie_page21, .addend = 0 });
    const low = std.math.cast(u32, ctx.enc.len()) orelse return error.OutputTooLarge;
    try encode.encode_LDR64rt(ctx.enc, R.x17, R.x17, 0);
    try ctx.relocs.append(ctx.gpa, .{ .offset = low, .symbol = symbol, .kind = .aarch64_tlsie_lo12, .addend = 0 });
    try encode.encode_MRS_TPIDR(ctx.enc, target);
    try encode.encode_ADD64rr(ctx.enc, target, target, R.x17);
    if (location == null) try ctx.storeRaw(dst, target);
}

fn relocateNext(ctx: anytype, symbol: []const u8, kind: ct.RelocKind) !void {
    const offset = std.math.cast(u32, ctx.enc.len()) orelse return error.OutputTooLarge;
    try ctx.relocs.append(ctx.gpa, .{ .offset = offset, .symbol = symbol, .kind = kind, .addend = 0 });
}

pub fn emitGotLoad(ctx: anytype, reg: encode.Reg, symbol: []const u8) !void {
    try relocateNext(ctx, symbol, .aarch64_got_page);
    try encode.encode_ADRP(ctx.enc, reg, 0, 0);
    try relocateNext(ctx, symbol, .aarch64_got_lo12);
    try encode.encode_LDR64rt(ctx.enc, reg, reg, 0);
}

// NOTE: the descriptor sequence must use `x0` and `x1` and calls a resolver, so `x0`, `x1` and `x30` are
// saved around it instead of being modelled as clobbered.
fn emitDescribedThreadLocalAddr(ctx: anytype, dst: mir.VReg, symbol: []const u8) !void {
    try encode.encode_SUB64ri(ctx.enc, R.sp, R.sp, 32);
    try encode.encode_STR64rt(ctx.enc, R.x0, R.sp, 0);
    try encode.encode_STR64rt(ctx.enc, R.x1, R.sp, 8);
    try encode.encode_STR64rt(ctx.enc, R.x30, R.sp, 16);

    try relocateNext(ctx, symbol, .aarch64_tlsdesc_page);
    try encode.encode_ADRP(ctx.enc, R.x0, 0, 0);
    try relocateNext(ctx, symbol, .aarch64_tlsdesc_load);
    try encode.encode_LDR64rt(ctx.enc, R.x1, R.x0, 0);
    try relocateNext(ctx, symbol, .aarch64_tlsdesc_add);
    try encode.encode_ADD64ri(ctx.enc, R.x0, R.x0, 0);
    try relocateNext(ctx, symbol, .aarch64_tlsdesc_call);
    try encode.encode_BLR(ctx.enc, R.x1);
    try encode.encode_MRS_TPIDR(ctx.enc, R.x16);
    try encode.encode_ADD64rr(ctx.enc, R.x16, R.x16, R.x0);

    try encode.encode_LDR64rt(ctx.enc, R.x0, R.sp, 0);
    try encode.encode_LDR64rt(ctx.enc, R.x1, R.sp, 8);
    try encode.encode_LDR64rt(ctx.enc, R.x30, R.sp, 16);
    try encode.encode_ADD64ri(ctx.enc, R.sp, R.sp, 32);
    try ctx.storeRaw(dst, R.x16);
}

pub fn emitGlobalAddr(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    if (inst.extra == .tls_symbol) return emitThreadLocalAddr(ctx, dst, inst.extra.tls_symbol);
    if (inst.extra == .tls_descriptor) return emitDescribedThreadLocalAddr(ctx, dst, inst.extra.tls_descriptor);
    if (inst.extra == .got_symbol) {
        const reg: encode.Reg = (try ctx.gprLocation(dst)) orelse R.x16;
        try emitGotLoad(ctx, reg, inst.extra.got_symbol);
        if (try ctx.gprLocation(dst) == null) try ctx.storeRaw(dst, reg);
        return;
    }
    const symbol = switch (inst.extra) {
        .symbol => |s| s,
        else => return error.Unsupported,
    };
    _ = try mir_isel.requireOpName("global_addr", 1, &.{.ADRP});
    const dst_gpr = try ctx.gprLocation(dst);
    const target_reg: encode.Reg = dst_gpr orelse R.x16;

    const adrp_offset = ctx.enc.len();
    try encode.encode_ADRP(ctx.enc, target_reg, 0, 0);
    if (adrp_offset > std.math.maxInt(u32)) return error.OutputTooLarge;
    try ctx.relocs.append(ctx.gpa, .{
        .offset = @intCast(adrp_offset),
        .symbol = symbol,
        .kind = .adr_prel_pg_hi21,
        .addend = 0,
    });

    const add_offset = ctx.enc.len();
    try encode.encode_ADD64ri(ctx.enc, target_reg, target_reg, 0);
    if (add_offset > std.math.maxInt(u32)) return error.OutputTooLarge;
    try ctx.relocs.append(ctx.gpa, .{
        .offset = @intCast(add_offset),
        .symbol = symbol,
        .kind = .add_abs_lo12_nc,
        .addend = 0,
    });

    if (dst_gpr == null) {
        try ctx.storeRaw(dst, target_reg);
    }
}

// NOTE: the size in bytes, rounded up to a multiple of 16, which keeps `sp` aligned.
fn emitDynamicSize(ctx: anytype, inst: mir.Inst, element: u64) !void {
    try ctx.loadRaw(inst.operands[0], R.x16);
    if (element != 1) {
        move_imm.emit(ctx.enc, R.x17, element) catch return error.InvalidImmediate;
        try encode.encode_MUL64rr(ctx.enc, R.x16, R.x16, R.x17);
    }
    try encode.encode_ADD64ri(ctx.enc, R.x16, R.x16, 15);
    move_imm.emit(ctx.enc, R.x17, ~@as(u64, 15)) catch return error.InvalidImmediate;
    try encode.encode_AND64rr(ctx.enc, R.x16, R.x16, R.x17);
}

// NOTE: the new block starts above the room for outgoing arguments, which moves down with `sp`. Each page is
// touched on the way, so that the guard page cannot be jumped over.
pub fn emitDynamicAlloca(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const info = switch (inst.extra) {
        .alloca => |a| a,
        else => return error.Unsupported,
    };
    try emitDynamicSize(ctx, inst, info.bytes);

    const loop = try ctx.newLabel();
    const tail = try ctx.newLabel();
    move_imm.emit(ctx.enc, R.x17, 12) catch return error.InvalidImmediate;
    try encode.encode_LSR64rr(ctx.enc, R.x17, R.x16, R.x17);
    try ctx.emitCbz(R.x17, tail);
    try ctx.bindLabel(loop);
    try encode.encode_SUB64riLsl12(ctx.enc, R.sp, R.sp, 1);
    try encode.encode_LDR64rt(ctx.enc, R.xzr, R.sp, 0);
    try encode.encode_SUB64ri(ctx.enc, R.x17, R.x17, 1);
    try ctx.emitCbnz(R.x17, loop);
    try ctx.bindLabel(tail);
    move_imm.emit(ctx.enc, R.x17, 4095) catch return error.InvalidImmediate;
    try encode.encode_AND64rr(ctx.enc, R.x16, R.x16, R.x17);
    try encode.encode_ADD64ri(ctx.enc, R.x17, R.sp, 0);
    try encode.encode_SUB64rr(ctx.enc, R.x17, R.x17, R.x16);
    try encode.encode_ADD64ri(ctx.enc, R.sp, R.x17, 0);
    try encode.encode_LDR64rt(ctx.enc, R.x17, R.sp, 0);

    const outgoing: u64 = ctx.frame.outgoing;
    try emitBlockAddress(ctx, R.x17, outgoing);
    if (ctx.hardening.init_locals_zero) {
        const zero = try ctx.newLabel();
        const done = try ctx.newLabel();
        try emitDynamicSize(ctx, inst, info.bytes);
        try ctx.emitCbz(R.x16, done);
        try emitBlockAddress(ctx, R.x17, outgoing);
        try ctx.bindLabel(zero);
        try encode.encode_SUB64ri(ctx.enc, R.x16, R.x16, 8);
        try encode.encode_ADD64rr(ctx.enc, R.x17, R.x17, R.x16);
        try encode.encode_STR64rt(ctx.enc, R.xzr, R.x17, 0);
        try encode.encode_SUB64rr(ctx.enc, R.x17, R.x17, R.x16);
        try ctx.emitCbnz(R.x16, zero);
        try ctx.bindLabel(done);
        try emitBlockAddress(ctx, R.x17, outgoing);
    }
    try ctx.storeRaw(dst, R.x17);
}

fn emitBlockAddress(ctx: anytype, dst: encode.Reg, outgoing: u64) !void {
    try encode.encode_ADD64ri(ctx.enc, dst, R.sp, 0);
    try ctx.emitAddConstant(dst, outgoing);
}
