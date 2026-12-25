const std = @import("std");
const mir_varargs = @import("varargs.zig");
const mir = @import("../../../mir/mod.zig");
const ct = @import("../../../emit/types.zig");
const encode = @import("riscv64_gen");
const mir_isel = @import("isel.zig");
const hardening_emit = @import("../hardening.zig");

const R = encode.Regs;

fn fitsImm12(value: i64) bool {
    return value >= -2048 and value <= 2047;
}

fn addDisp(ctx: anytype, reg: encode.Reg, disp: i64) !void {
    if (disp == 0) return;
    if (fitsImm12(disp)) {
        try encode.encode_ADDI(ctx.enc, reg, reg, @intCast(disp));
        return;
    }
    try ctx.loadImm(R.t1, @bitCast(disp));
    try encode.encode_ADD(ctx.enc, reg, reg, R.t1);
}

fn scaleIndex(ctx: anytype, reg: encode.Reg, scale: u8) !void {
    switch (scale) {
        1 => return,
        2 => try encode.encode_SLLI(ctx.enc, reg, reg, 1),
        4 => try encode.encode_SLLI(ctx.enc, reg, reg, 2),
        8 => try encode.encode_SLLI(ctx.enc, reg, reg, 3),
        else => return error.UnsupportedScale,
    }
}

fn computeAddress(ctx: anytype, inst: mir.Inst, base_vreg: ?mir.VReg, out_reg: encode.Reg) !void {
    if (inst.addr_alloca) |alloca_vreg| {
        const alloca_disp = try ctx.allocaDisp(alloca_vreg);
        const disp = @as(i64, alloca_disp) + @as(i64, inst.addr_disp);
        if (fitsImm12(disp)) {
            try encode.encode_ADDI(ctx.enc, out_reg, ctx.base, @intCast(disp));
        } else {
            try ctx.loadImm(R.t1, @bitCast(disp));
            try encode.encode_ADD(ctx.enc, out_reg, ctx.base, R.t1);
        }
    } else {
        const base = base_vreg orelse return error.MissingSlot;
        try ctx.loadGprWithScratch(base, out_reg, R.t1);
        try addDisp(ctx, out_reg, @as(i64, inst.addr_disp));
    }

    if (inst.addr_index) |index_vreg| {
        try ctx.loadGprWithScratch(index_vreg, R.t1, R.t2);
        const index_ty = ctx.func.vregs[index_vreg].ty;
        if (index_ty.kind == .int and index_ty.bits < 64) {
            try ctx.signExtend64(R.t1, index_ty.bits);
        }
        try scaleIndex(ctx, R.t1, inst.addr_scale);
        try encode.encode_ADD(ctx.enc, out_reg, out_reg, R.t1);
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

pub fn emitVaArea(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    // NOTE: the save area is rounded to 16 bytes, so its first register may sit above the rounding.
    const offset: u64 = ctx.total_frame + ctx.va_save_bytes - mir_varargs.unnamedBytes(ctx.func);
    try ctx.loadImm(R.t0, offset);
    try encode.encode_ADD(ctx.enc, R.t0, ctx.base, R.t0);
    try ctx.storeRaw(dst, R.t0);
}

pub fn emitAlloca(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const disp = try ctx.allocaDisp(dst);
    const out_reg: encode.Reg = (try ctx.gprLocation(dst)) orelse R.t0;
    if (fitsImm12(disp)) {
        try encode.encode_ADDI(ctx.enc, out_reg, ctx.base, @intCast(disp));
    } else {
        try ctx.loadImm(out_reg, @bitCast(@as(i64, disp)));
        try encode.encode_ADD(ctx.enc, out_reg, ctx.base, out_reg);
    }
    if (try ctx.gprLocation(dst) == null) {
        try ctx.storeRaw(dst, out_reg);
    }
    if (ctx.hardening.init_locals_zero) {
        const size = switch (inst.extra) {
            .alloca => |a| a.bytes,
            else => return error.Unsupported,
        };
        if (size > std.math.maxInt(u32)) return error.OutputTooLarge;
        try hardening_emit.emitZeroMemory(ctx, out_reg, @intCast(size));
    }
}

pub fn emitLoad(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const ty = ctx.func.vregs[dst].ty;
    const bits = bitsFor(ty);
    const base_vreg: ?mir.VReg = if (inst.addr_alloca != null) null else inst.operands[0];
    try computeAddress(ctx, inst, base_vreg, R.t0);

    var name_buf: [32]u8 = undefined;
    if (ty.isFloat()) {
        if (bits != 32 and bits != 64) return error.Unsupported;
        const name = try loadName(&name_buf, ty, bits);
        const expected: []const encode.InstId = if (bits == 32) &.{.FLW} else &.{.FLD};
        const id = try mir_isel.requireOpName(name, 1, expected);
        if (try ctx.fprLocation(dst)) |dreg| {
            switch (id) {
                .FLW => try encode.encode_FLW(ctx.enc, dreg, R.t0, 0),
                .FLD => try encode.encode_FLD(ctx.enc, dreg, R.t0, 0),
                else => return error.Unsupported,
            }
            return;
        }
        switch (id) {
            .FLW => try encode.encode_FLW(ctx.enc, 0, R.t0, 0),
            .FLD => try encode.encode_FLD(ctx.enc, 0, R.t0, 0),
            else => return error.Unsupported,
        }
        try ctx.storeFloat(dst, 0);
        return;
    }

    const name = try loadName(&name_buf, ty, bits);
    const expected: []const encode.InstId = switch (bits) {
        1, 8 => &.{.LBU},
        16 => &.{.LHU},
        32 => &.{.LWU},
        64 => &.{.LD},
        else => return error.Unsupported,
    };
    const id = try mir_isel.requireOpName(name, 1, expected);
    const out_reg: encode.Reg = (try ctx.gprLocation(dst)) orelse R.t1;
    switch (id) {
        .LBU => try encode.encode_LBU(ctx.enc, out_reg, R.t0, 0),
        .LHU => try encode.encode_LHU(ctx.enc, out_reg, R.t0, 0),
        .LWU => try encode.encode_LWU(ctx.enc, out_reg, R.t0, 0),
        .LD => try encode.encode_LD(ctx.enc, out_reg, R.t0, 0),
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
    try computeAddress(ctx, inst, base_vreg, R.t0);

    var name_buf: [32]u8 = undefined;
    if (ty.isFloat()) {
        if (bits != 32 and bits != 64) return error.Unsupported;
        const name = try storeName(&name_buf, ty, bits);
        const expected: []const encode.InstId = if (bits == 32) &.{.FSW} else &.{.FSD};
        const id = try mir_isel.requireOpName(name, 2, expected);
        const value_reg: encode.FReg = if (try ctx.fprLocation(value)) |reg| reg else blk: {
            const disp = try ctx.valueDisp(value);
            try ctx.loadSlotFprUsing(0, disp, bits, R.t1);
            break :blk 0;
        };
        switch (id) {
            .FSW => try encode.encode_FSW(ctx.enc, value_reg, R.t0, 0),
            .FSD => try encode.encode_FSD(ctx.enc, value_reg, R.t0, 0),
            else => return error.Unsupported,
        }
        return;
    }

    const name = try storeName(&name_buf, ty, bits);
    const expected: []const encode.InstId = switch (bits) {
        1, 8 => &.{.SB},
        16 => &.{.SH},
        32 => &.{.SW},
        64 => &.{.SD},
        else => return error.Unsupported,
    };
    const id = try mir_isel.requireOpName(name, 2, expected);
    const value_reg: encode.Reg = if (try ctx.gprLocation(value)) |reg| reg else blk: {
        const location = try ctx.locationOf(value);
        switch (location) {
            .slot => try ctx.loadSlotGprUsing(R.t1, try ctx.valueDisp(value), R.t2),
            else => return error.Unsupported,
        }
        break :blk R.t1;
    };
    switch (id) {
        .SB => try encode.encode_SB(ctx.enc, value_reg, R.t0, 0),
        .SH => try encode.encode_SH(ctx.enc, value_reg, R.t0, 0),
        .SW => try encode.encode_SW(ctx.enc, value_reg, R.t0, 0),
        .SD => try encode.encode_SD(ctx.enc, value_reg, R.t0, 0),
        else => return error.Unsupported,
    }
}

fn emitThreadLocalAddr(ctx: anytype, dst: mir.VReg, symbol: []const u8) !void {
    const location = try ctx.gprLocation(dst);
    const target: encode.Reg = location orelse R.t0;
    const high = std.math.cast(u32, ctx.enc.len()) orelse return error.OutputTooLarge;
    try encode.encode_AUIPC(ctx.enc, R.t1, 0);
    try ctx.relocs.append(ctx.gpa, .{ .offset = high, .symbol = symbol, .kind = .riscv_tls_got_hi20, .addend = 0 });
    const low = std.math.cast(u32, ctx.enc.len()) orelse return error.OutputTooLarge;
    try encode.encode_LD(ctx.enc, R.t1, R.t1, 0);
    try ctx.relocs.append(ctx.gpa, .{
        .offset = low,
        .symbol = symbol,
        .kind = .riscv_pcrel_lo12_i,
        .addend = 0,
        .anchor = high,
    });
    try encode.encode_ADD(ctx.enc, target, R.t1, R.tp);
    if (location == null) try ctx.storeRaw(dst, target);
}

pub fn emitGotLoad(ctx: anytype, reg: encode.Reg, symbol: []const u8) !void {
    const high = std.math.cast(u32, ctx.enc.len()) orelse return error.OutputTooLarge;
    try ctx.relocs.append(ctx.gpa, .{ .offset = high, .symbol = symbol, .kind = .riscv_got_hi20, .addend = 0 });
    try encode.encode_AUIPC(ctx.enc, reg, 0);
    const low = std.math.cast(u32, ctx.enc.len()) orelse return error.OutputTooLarge;
    try ctx.relocs.append(ctx.gpa, .{
        .offset = low,
        .symbol = symbol,
        .kind = .riscv_pcrel_lo12_i,
        .addend = 0,
        .anchor = high,
    });
    try encode.encode_LD(ctx.enc, reg, reg, 0);
}

pub fn emitGlobalAddr(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    if (inst.extra == .tls_symbol) return emitThreadLocalAddr(ctx, dst, inst.extra.tls_symbol);
    // NOTE: RISC-V descriptors are too new to rely on, so shared code keeps initial-exec here.
    if (inst.extra == .tls_descriptor) return emitThreadLocalAddr(ctx, dst, inst.extra.tls_descriptor);
    if (inst.extra == .got_symbol) {
        const reg: encode.Reg = (try ctx.gprLocation(dst)) orelse R.t0;
        try emitGotLoad(ctx, reg, inst.extra.got_symbol);
        if (try ctx.gprLocation(dst) == null) try ctx.storeRaw(dst, reg);
        return;
    }
    const symbol = switch (inst.extra) {
        .symbol => |s| s,
        else => return error.Unsupported,
    };
    _ = try mir_isel.requireOpName("global_addr", 1, &.{.AUIPC});
    const dst_gpr = try ctx.gprLocation(dst);
    const target_reg: encode.Reg = dst_gpr orelse R.t0;

    const auipc_offset = ctx.enc.len();
    if (auipc_offset > std.math.maxInt(u32)) return error.OutputTooLarge;
    try encode.encode_AUIPC(ctx.enc, target_reg, 0);
    try ctx.relocs.append(ctx.gpa, .{
        .offset = @intCast(auipc_offset),
        .symbol = symbol,
        .kind = .riscv_pcrel_hi20,
        .addend = 0,
    });

    const add_offset = ctx.enc.len();
    if (add_offset > std.math.maxInt(u32)) return error.OutputTooLarge;
    try encode.encode_ADDI(ctx.enc, target_reg, target_reg, 0);
    try ctx.relocs.append(ctx.gpa, .{
        .offset = @intCast(add_offset),
        .symbol = symbol,
        .kind = .riscv_pcrel_lo12_i,
        .addend = 0,
        .anchor = @intCast(auipc_offset),
    });

    if (dst_gpr == null) {
        try ctx.storeRaw(dst, target_reg);
    }
}

// NOTE: the size in bytes, rounded up to a multiple of 16, which keeps `sp` aligned.
fn emitDynamicSize(ctx: anytype, inst: mir.Inst, element: u64) !void {
    try ctx.loadRaw(inst.operands[0], R.t0);
    if (element != 1) {
        try ctx.loadImm(R.t1, element);
        try encode.encode_MUL(ctx.enc, R.t0, R.t0, R.t1);
    }
    try encode.encode_ADDI(ctx.enc, R.t0, R.t0, 15);
    try encode.encode_ANDI(ctx.enc, R.t0, R.t0, -16);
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
    try ctx.loadImm(R.t1, 4096);
    const loop = try ctx.newLabel();
    const final = try ctx.newLabel();
    try ctx.bindLabel(loop);
    try ctx.emitBranch(.geu, R.t1, R.t0, final);
    try encode.encode_SUB(ctx.enc, R.sp, R.sp, R.t1);
    try encode.encode_LD(ctx.enc, R.zero, R.sp, 0);
    try encode.encode_SUB(ctx.enc, R.t0, R.t0, R.t1);
    try ctx.emitJmp(loop);
    try ctx.bindLabel(final);
    try encode.encode_SUB(ctx.enc, R.sp, R.sp, R.t0);
    try encode.encode_LD(ctx.enc, R.zero, R.sp, 0);

    const outgoing: u64 = ctx.frame.outgoing;
    if (ctx.hardening.init_locals_zero) {
        const zero = try ctx.newLabel();
        const done = try ctx.newLabel();
        try emitDynamicSize(ctx, inst, info.bytes);
        try ctx.emitBranch(.eq, R.t0, R.zero, done);
        try ctx.bindLabel(zero);
        try encode.encode_ADDI(ctx.enc, R.t0, R.t0, -8);
        try ctx.loadImm(R.t1, outgoing);
        try encode.encode_ADD(ctx.enc, R.t1, R.t1, R.t0);
        try encode.encode_ADD(ctx.enc, R.t1, R.t1, R.sp);
        try encode.encode_SD(ctx.enc, R.zero, R.t1, 0);
        try ctx.emitBranch(.ne, R.t0, R.zero, zero);
        try ctx.bindLabel(done);
    }
    try ctx.loadImm(R.t0, outgoing);
    try encode.encode_ADD(ctx.enc, R.t0, R.sp, R.t0);
    try ctx.storeRaw(dst, R.t0);
}
