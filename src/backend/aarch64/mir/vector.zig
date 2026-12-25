const std = @import("std");
const mir = @import("../../../mir/mod.zig");
const encode = @import("aarch64_gen");
const mir_config = @import("config.zig");
const mir_memory = @import("memory.zig");

const R = encode.Regs;

const max_direct_offset = 65520;
const vector_bytes = 16;

pub fn involvesVector(func: *const mir.Function, inst: mir.Inst) bool {
    if (inst.dst) |dst| {
        if (func.vregs[dst].ty.isVector()) return true;
    }
    for (inst.operands) |operand| {
        if (func.vregs[operand].ty.isVector()) return true;
    }
    return false;
}

pub fn usesVectors(func: *const mir.Function) bool {
    for (func.vregs) |info| {
        if (info.ty.isVector()) return true;
    }
    return false;
}

pub fn move(ctx: anytype, dst: encode.FReg, src: encode.FReg) !void {
    if (dst != src) try encode.encode_VORR16B(ctx.enc, dst, src, src);
}

pub fn loadSlot(ctx: anytype, dst: encode.FReg, disp: i32) !void {
    if (disp >= 0 and disp <= max_direct_offset and @rem(disp, vector_bytes) == 0) {
        try encode.encode_LDRQrt(ctx.enc, dst, R.sp, @intCast(disp));
        return;
    }
    try ctx.emitSpOffset(R.x16, disp);
    try encode.encode_LDRQrt(ctx.enc, dst, R.x16, 0);
}

pub fn storeSlot(ctx: anytype, src: encode.FReg, disp: i32) !void {
    if (disp >= 0 and disp <= max_direct_offset and @rem(disp, vector_bytes) == 0) {
        try encode.encode_STRQrt(ctx.enc, src, R.sp, @intCast(disp));
        return;
    }
    try ctx.emitSpOffset(R.x16, disp);
    try encode.encode_STRQrt(ctx.enc, src, R.x16, 0);
}

// NOTE: the register holding a vector, loading it into `scratch` when it lives in a slot.
fn read(ctx: anytype, vreg: mir.VReg, scratch: encode.FReg) !encode.FReg {
    switch (try ctx.locationOf(vreg)) {
        .fpr => |id| return mir_config.fprFromId(id),
        .slot => {
            try loadSlot(ctx, scratch, try ctx.valueDisp(vreg));
            return scratch;
        },
        .gpr, .unused => return error.MissingSlot,
    }
}

fn destination(ctx: anytype, vreg: mir.VReg, scratch: encode.FReg) !encode.FReg {
    return switch (try ctx.locationOf(vreg)) {
        .fpr => |id| mir_config.fprFromId(id),
        else => scratch,
    };
}

fn write(ctx: anytype, vreg: mir.VReg, src: encode.FReg) !void {
    switch (try ctx.locationOf(vreg)) {
        .fpr => |id| try move(ctx, try mir_config.fprFromId(id), src),
        .slot => try storeSlot(ctx, src, try ctx.valueDisp(vreg)),
        .gpr, .unused => return error.MissingSlot,
    }
}

// NOTE: the integer operations that come in every lane size.
const Sized = enum { add, sub, neg, ushl, sshl };

fn emitSized(enc: anytype, op: Sized, bits: u16, out: encode.FReg, lhs: encode.FReg, rhs: encode.FReg) !void {
    switch (op) {
        .add => switch (bits) {
            8 => try encode.encode_VADD16B(enc, out, lhs, rhs),
            16 => try encode.encode_VADD8H(enc, out, lhs, rhs),
            32 => try encode.encode_VADD4S(enc, out, lhs, rhs),
            64 => try encode.encode_VADD2D(enc, out, lhs, rhs),
            else => return error.Unsupported,
        },
        .sub => switch (bits) {
            8 => try encode.encode_VSUB16B(enc, out, lhs, rhs),
            16 => try encode.encode_VSUB8H(enc, out, lhs, rhs),
            32 => try encode.encode_VSUB4S(enc, out, lhs, rhs),
            64 => try encode.encode_VSUB2D(enc, out, lhs, rhs),
            else => return error.Unsupported,
        },
        .neg => switch (bits) {
            8 => try encode.encode_VNEG16B(enc, out, lhs),
            16 => try encode.encode_VNEG8H(enc, out, lhs),
            32 => try encode.encode_VNEG4S(enc, out, lhs),
            64 => try encode.encode_VNEG2D(enc, out, lhs),
            else => return error.Unsupported,
        },
        .ushl => switch (bits) {
            8 => try encode.encode_VUSHL16B(enc, out, lhs, rhs),
            16 => try encode.encode_VUSHL8H(enc, out, lhs, rhs),
            32 => try encode.encode_VUSHL4S(enc, out, lhs, rhs),
            64 => try encode.encode_VUSHL2D(enc, out, lhs, rhs),
            else => return error.Unsupported,
        },
        .sshl => switch (bits) {
            8 => try encode.encode_VSSHL16B(enc, out, lhs, rhs),
            16 => try encode.encode_VSSHL8H(enc, out, lhs, rhs),
            32 => try encode.encode_VSSHL4S(enc, out, lhs, rhs),
            64 => try encode.encode_VSSHL2D(enc, out, lhs, rhs),
            else => return error.Unsupported,
        },
    }
}

fn emitBinary(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const bits = inst.ty.bits;
    const wide = bits == 64;
    const lhs = try read(ctx, inst.operands[0], 0);
    var rhs = try read(ctx, inst.operands[1], 1);
    const out = try destination(ctx, dst, 2);
    const enc = ctx.enc;

    // NOTE: NEON shifts left by a signed count, so a right shift negates it first.
    if (inst.op == .lshr or inst.op == .ashr) {
        try emitSized(enc, .neg, bits, 1, rhs, rhs);
        rhs = 1;
    }

    switch (inst.op) {
        .add => try emitSized(enc, .add, bits, out, lhs, rhs),
        .sub => try emitSized(enc, .sub, bits, out, lhs, rhs),
        .and_ => try encode.encode_VAND16B(enc, out, lhs, rhs),
        .or_ => try encode.encode_VORR16B(enc, out, lhs, rhs),
        .xor => try encode.encode_VEOR16B(enc, out, lhs, rhs),
        .shl, .lshr => try emitSized(enc, .ushl, bits, out, lhs, rhs),
        .ashr => try emitSized(enc, .sshl, bits, out, lhs, rhs),
        .mul => if (bits == 8) {
            try encode.encode_VMUL16B(enc, out, lhs, rhs);
        } else if (bits == 16) {
            try encode.encode_VMUL8H(enc, out, lhs, rhs);
        } else if (wide) {
            // NOTE: NEON has no 64 bit lane multiply.
            for (0..2) |index| {
                try encode.encode_UMOVXD(enc, R.x16, lhs, @intCast(index));
                try encode.encode_UMOVXD(enc, R.x17, rhs, @intCast(index));
                try encode.encode_MUL64rr(enc, R.x16, R.x16, R.x17);
                try encode.encode_VINSXD(enc, out, R.x16, @intCast(index));
            }
        } else {
            try encode.encode_VMUL4S(enc, out, lhs, rhs);
        },
        .fadd => if (wide) try encode.encode_VFADD2D(enc, out, lhs, rhs) else try encode.encode_VFADD4S(enc, out, lhs, rhs),
        .fsub => if (wide) try encode.encode_VFSUB2D(enc, out, lhs, rhs) else try encode.encode_VFSUB4S(enc, out, lhs, rhs),
        .fmul => if (wide) try encode.encode_VFMUL2D(enc, out, lhs, rhs) else try encode.encode_VFMUL4S(enc, out, lhs, rhs),
        .fdiv => if (wide) try encode.encode_VFDIV2D(enc, out, lhs, rhs) else try encode.encode_VFDIV4S(enc, out, lhs, rhs),
        else => return error.Unsupported,
    }
    try write(ctx, dst, out);
}

fn emitUnary(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const wide = inst.ty.bits == 64;
    const src = try read(ctx, inst.operands[0], 0);
    const out = try destination(ctx, dst, 2);
    const enc = ctx.enc;
    switch (inst.op) {
        .fneg => if (wide) try encode.encode_VFNEG2D(enc, out, src) else try encode.encode_VFNEG4S(enc, out, src),
        .fabs => if (wide) try encode.encode_VFABS2D(enc, out, src) else try encode.encode_VFABS4S(enc, out, src),
        else => return error.Unsupported,
    }
    try write(ctx, dst, out);
}

fn emitSplat(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const scalar = inst.operands[0];
    const out = try destination(ctx, dst, 2);
    if (ctx.func.vregs[scalar].ty.isFloat()) {
        try ctx.loadFloat(scalar, 1);
        if (inst.ty.bits == 64) try encode.encode_VDUPD(ctx.enc, out, 1, 0) else try encode.encode_VDUPS(ctx.enc, out, 1, 0);
    } else {
        try ctx.loadRaw(scalar, R.x16);
        switch (inst.ty.bits) {
            8 => try encode.encode_VDUP16B(ctx.enc, out, R.x16),
            16 => try encode.encode_VDUP8H(ctx.enc, out, R.x16),
            32 => try encode.encode_VDUP4S(ctx.enc, out, R.x16),
            64 => try encode.encode_VDUP2D(ctx.enc, out, R.x16),
            else => return error.Unsupported,
        }
    }
    try write(ctx, dst, out);
}

fn emitExtract(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const index: u32 = @intCast(inst.imm);
    const wide = inst.ty.bits == 64;
    const src = try read(ctx, inst.operands[0], 0);
    if (inst.ty.isFloat()) {
        // NOTE: a scalar float is the lowest lane of its register.
        if (wide) try encode.encode_VDUPD(ctx.enc, 1, src, index) else try encode.encode_VDUPS(ctx.enc, 1, src, index);
        try ctx.storeXmm(dst, 1);
        return;
    }
    switch (inst.ty.bits) {
        8 => try encode.encode_UMOVWB(ctx.enc, R.x16, src, index),
        16 => try encode.encode_UMOVWH(ctx.enc, R.x16, src, index),
        32 => try encode.encode_UMOVWS(ctx.enc, R.x16, src, index),
        64 => try encode.encode_UMOVXD(ctx.enc, R.x16, src, index),
        else => return error.Unsupported,
    }
    try ctx.storeRaw(dst, R.x16);
}

fn emitInsert(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const scalar = inst.operands[1];
    const index: u32 = @intCast(inst.imm);
    const wide = inst.ty.bits == 64;
    const floating = ctx.func.vregs[scalar].ty.isFloat();
    // NOTE: the scalar is read first, since the result may reuse its register.
    if (floating) try ctx.loadFloat(scalar, 1) else try ctx.loadRaw(scalar, R.x16);

    const out = try destination(ctx, dst, 2);
    try move(ctx, out, try read(ctx, inst.operands[0], 0));
    if (floating) {
        if (wide) try encode.encode_VINSD(ctx.enc, out, 1, index, 0) else try encode.encode_VINSS(ctx.enc, out, 1, index, 0);
    } else switch (inst.ty.bits) {
        8 => try encode.encode_VINSWB(ctx.enc, out, R.x16, index),
        16 => try encode.encode_VINSWH(ctx.enc, out, R.x16, index),
        32 => try encode.encode_VINSWS(ctx.enc, out, R.x16, index),
        64 => try encode.encode_VINSXD(ctx.enc, out, R.x16, index),
        else => return error.Unsupported,
    }
    try write(ctx, dst, out);
}

fn emitShuffle(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const mask = switch (inst.extra) {
        .shuffle => |indices| indices,
        else => return error.Unsupported,
    };
    const lanes = ctx.func.vregs[inst.operands[0]].ty.lanes;
    const lhs = try read(ctx, inst.operands[0], 1);
    const rhs = try read(ctx, inst.operands[1], 2);
    // NOTE: the result is assembled apart from both sources, so it may share a register with either.
    const out: encode.FReg = 3;
    for (mask, 0..) |selected, position| {
        const source = if (selected < lanes) lhs else rhs;
        const from: u32 = @intCast(selected % lanes);
        const index: u32 = @intCast(position);
        switch (inst.ty.bits) {
            8 => try encode.encode_VINSB(ctx.enc, out, source, index, from),
            16 => try encode.encode_VINSH(ctx.enc, out, source, index, from),
            32 => try encode.encode_VINSS(ctx.enc, out, source, index, from),
            64 => try encode.encode_VINSD(ctx.enc, out, source, index, from),
            else => return error.Unsupported,
        }
    }
    try write(ctx, dst, out);
}

fn emitLoad(ctx: anytype, inst: mir.Inst) !void {
    const dst = inst.dst orelse return error.MissingSlot;
    const out = try destination(ctx, dst, 0);
    const base: ?mir.VReg = if (inst.addr_alloca != null) null else inst.operands[0];
    try mir_memory.computeAddress(ctx, inst, base, R.x16);
    try encode.encode_LDRQrt(ctx.enc, out, R.x16, 0);
    try write(ctx, dst, out);
}

fn emitStore(ctx: anytype, inst: mir.Inst) !void {
    const folded = inst.addr_alloca != null;
    const value = try read(ctx, inst.operands[if (folded) 0 else 1], 0);
    const base: ?mir.VReg = if (folded) null else inst.operands[0];
    try mir_memory.computeAddress(ctx, inst, base, R.x16);
    try encode.encode_STRQrt(ctx.enc, value, R.x16, 0);
}

pub fn emitInst(ctx: anytype, inst: mir.Inst) !void {
    switch (inst.op) {
        .mov, .freeze => {
            const dst = inst.dst orelse return error.MissingSlot;
            try write(ctx, dst, try read(ctx, inst.operands[0], 0));
        },
        .add, .sub, .mul, .and_, .or_, .xor, .shl, .lshr, .ashr => try emitBinary(ctx, inst),
        .fadd, .fsub, .fmul, .fdiv => try emitBinary(ctx, inst),
        .fneg, .fabs => try emitUnary(ctx, inst),
        .splat => try emitSplat(ctx, inst),
        .extract => try emitExtract(ctx, inst),
        .insert => try emitInsert(ctx, inst),
        .shuffle => try emitShuffle(ctx, inst),
        .load => try emitLoad(ctx, inst),
        .store => try emitStore(ctx, inst),
        else => return error.Unsupported,
    }
}
