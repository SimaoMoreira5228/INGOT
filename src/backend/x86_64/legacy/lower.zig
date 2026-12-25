const std = @import("std");
const ir = @import("../../../ir/mod.zig");
const encode = @import("x86_64_gen");
const abi = @import("../abi.zig");
const custom_calls = @import("../custom_calls.zig");

const Value = ir.Value;
const Condition = encode.Condition;

pub const int_arg_regs = [_]encode.Reg{ .rdi, .rsi, .rdx, .rcx, .r8, .r9 };

pub fn lowerScalar(ctx: anytype, v: *Value) !void {
    switch (v.op) {
        .const_int => try lowerConstInt(ctx, v),
        .const_float => try lowerConstFloat(ctx, v),
        .const_null => {
            try encode.encode_MOV64ri(ctx.enc, .rax, 0);
            try ctx.storeRax(v);
        },
        .add,
        .sub,
        .mul,
        .umulh,
        .udiv,
        .sdiv,
        .urem,
        .srem,
        .and_,
        .or_,
        .xor,
        .shl,
        .lshr,
        .ashr,
        => try lowerIntBinary(ctx, v),
        .fadd, .fsub, .fmul, .fdiv => try lowerFloatBinary(ctx, v),
        .fneg, .fabs => try lowerFloatUnary(ctx, v),
        .icmp => try lowerIcmp(ctx, v),
        .fcmp => try lowerFcmp(ctx, v),
        .sext, .zext, .trunc => try lowerIntCast(ctx, v),
        .bitcast => try lowerBitcast(ctx, v),
        .sitofp, .uitofp => try lowerIntToFloat(ctx, v),
        .fptosi, .fptoui => try lowerFloatToInt(ctx, v),
        .fpext, .fptrunc => try lowerFloatCast(ctx, v),
        .select => try lowerSelect(ctx, v),
        .freeze => try lowerFreeze(ctx, v),
        .ptradd, .ref_derive => try lowerPtrAdd(ctx, v),
        .udiv_safe, .sdiv_safe, .urem_safe, .srem_safe => try lowerIntBinary(ctx, v),
        else => return error.Unsupported,
    }
}

fn lowerConstInt(ctx: anytype, v: *Value) !void {
    if (!v.ty.isInt()) return error.Unsupported;
    const bits = v.ty.bits;
    if (bits == 0 or bits > 64) return error.Unsupported;
    const bytes = switch (v.extra) {
        .int_const => |b| b,
        else => return error.Unsupported,
    };
    const raw = ir.intConstToU64(bytes) orelse return error.Unsupported;
    const masked: u64 = if (bits == 64) raw else raw & ((@as(u64, 1) << @intCast(bits)) - 1);
    try encode.encode_MOV64ri(ctx.enc, .rax, masked);
    try ctx.storeRax(v);
}

fn lowerConstFloat(ctx: anytype, v: *Value) !void {
    if (!v.ty.isFloat()) return error.Unsupported;
    const bits = switch (v.extra) {
        .float_const => |raw| raw,
        else => return error.Unsupported,
    };
    const value: u64 = if (v.ty.bits == 32) @as(u32, @truncate(bits)) else bits;
    try encode.encode_MOV64ri(ctx.enc, .rax, value);
    try ctx.storeRax(v);
}

fn minSignedValue(bits: u16) u64 {
    if (bits >= 64) return 0x8000000000000000;
    const raw: u64 = @as(u64, 1) << @intCast(bits - 1);
    const shift: u6 = @intCast(64 - bits);
    return @bitCast(@as(i64, @bitCast(raw << shift)) >> shift);
}

fn lowerIntBinary(ctx: anytype, v: *Value) !void {
    const bits = v.ty.bits;
    const lhs = v.operands[0];
    const rhs = v.operands[1];
    try ctx.loadValueToReg(lhs, .rax);

    switch (v.op) {
        .add, .sub, .mul, .and_, .or_, .xor => {
            try ctx.loadValueToReg(rhs, .rcx);
            switch (v.op) {
                .add => try encode.encode_ADD64rr(ctx.enc, .rax, .rcx),
                .sub => try encode.encode_SUB64rr(ctx.enc, .rax, .rcx),
                .mul => try encode.encode_IMUL64rr(ctx.enc, .rax, .rcx),
                .and_ => try encode.encode_AND64rr(ctx.enc, .rax, .rcx),
                .or_ => try encode.encode_OR64rr(ctx.enc, .rax, .rcx),
                .xor => try encode.encode_XOR64rr(ctx.enc, .rax, .rcx),
                else => return error.Unsupported,
            }
            try ctx.canonicalizeRax(bits);
        },
        .shl, .lshr, .ashr => {
            if (v.op == .ashr) try ctx.signExtend64(.rax, bits);
            try ctx.loadValueToReg(rhs, .rcx);
            switch (v.op) {
                .shl => try encode.encode_SHL64rCL(ctx.enc, .rax, .rcx),
                .lshr => try encode.encode_SHR64rCL(ctx.enc, .rax, .rcx),
                .ashr => try encode.encode_SAR64rCL(ctx.enc, .rax, .rcx),
                else => return error.Unsupported,
            }
            try ctx.canonicalizeRax(bits);
        },
        .umulh => {
            try ctx.loadValueToReg(rhs, .rcx);
            try encode.encode_MUL64r(ctx.enc, .rax, .rcx);
            try encode.encode_MOV64rr(ctx.enc, .rax, .rdx);
        },
        .udiv, .urem => {
            try ctx.loadValueToReg(rhs, .rcx);
            try encode.encode_XOR32rr(ctx.enc, .rdx, .rdx);
            try encode.encode_DIV64r(ctx.enc, .rax, .rcx);
            if (v.op == .urem) try encode.encode_MOV64rr(ctx.enc, .rax, .rdx);
            try ctx.canonicalizeRax(bits);
        },
        .sdiv, .srem => {
            try ctx.signExtend64(.rax, bits);
            try ctx.loadValueToReg(rhs, .rcx);
            try ctx.signExtend64(.rcx, bits);
            try encode.encode_CQO(ctx.enc);
            try encode.encode_IDIV64r(ctx.enc, .rax, .rcx);
            if (v.op == .srem) try encode.encode_MOV64rr(ctx.enc, .rax, .rdx);
            try ctx.canonicalizeRax(bits);
        },
        .udiv_safe, .urem_safe => {
            try ctx.loadValueToReg(rhs, .rcx);
            const do_div = try ctx.newLabel();
            const done = try ctx.newLabel();
            try encode.encode_TEST64rr(ctx.enc, .rcx, .rcx);
            try ctx.emitJcc(.ne, do_div);
            try encode.encode_XOR32rr(ctx.enc, .rax, .rax);
            try ctx.emitJmp(done);
            try ctx.bindLabel(do_div);
            try encode.encode_XOR32rr(ctx.enc, .rdx, .rdx);
            try encode.encode_DIV64r(ctx.enc, .rax, .rcx);
            if (v.op == .urem_safe) try encode.encode_MOV64rr(ctx.enc, .rax, .rdx);
            try ctx.canonicalizeRax(bits);
            try ctx.bindLabel(done);
        },
        .sdiv_safe, .srem_safe => {
            try ctx.loadValueToReg(rhs, .rcx);
            const do_div = try ctx.newLabel();
            const real_div = try ctx.newLabel();
            const done = try ctx.newLabel();
            try encode.encode_TEST64rr(ctx.enc, .rcx, .rcx);
            try ctx.emitJcc(.ne, do_div);
            try encode.encode_XOR32rr(ctx.enc, .rax, .rax);
            try ctx.emitJmp(done);
            try ctx.bindLabel(do_div);
            try ctx.signExtend64(.rax, bits);
            try ctx.signExtend64(.rcx, bits);
            const min_value = minSignedValue(bits);
            try encode.encode_MOV64ri(ctx.enc, .rdx, min_value);
            try encode.encode_CMP64rr(ctx.enc, .rax, .rdx);
            try ctx.emitJcc(.ne, real_div);
            try encode.encode_MOV64ri(ctx.enc, .rdx, std.math.maxInt(u64));
            try encode.encode_CMP64rr(ctx.enc, .rcx, .rdx);
            try ctx.emitJcc(.ne, real_div);
            try encode.encode_XOR32rr(ctx.enc, .rax, .rax);
            try ctx.emitJmp(done);
            try ctx.bindLabel(real_div);
            try encode.encode_CQO(ctx.enc);
            try encode.encode_IDIV64r(ctx.enc, .rax, .rcx);
            if (v.op == .srem_safe) try encode.encode_MOV64rr(ctx.enc, .rax, .rdx);
            try ctx.canonicalizeRax(bits);
            try ctx.bindLabel(done);
        },
        else => return error.Unsupported,
    }

    try ctx.storeRax(v);
}

fn lowerFloatBinary(ctx: anytype, v: *Value) !void {
    const lhs = v.operands[0];
    const rhs = v.operands[1];
    const is_f32 = v.ty.bits == 32;
    try ctx.loadFloatToXmm(lhs, 0);
    try ctx.loadFloatToXmm(rhs, 1);
    if (is_f32) {
        switch (v.op) {
            .fadd => try encode.encode_ADDSSrr(ctx.enc, 0, 1),
            .fsub => try encode.encode_SUBSSrr(ctx.enc, 0, 1),
            .fmul => try encode.encode_MULSSrr(ctx.enc, 0, 1),
            .fdiv => try encode.encode_DIVSSrr(ctx.enc, 0, 1),
            else => return error.Unsupported,
        }
    } else {
        switch (v.op) {
            .fadd => try encode.encode_ADDSDrr(ctx.enc, 0, 1),
            .fsub => try encode.encode_SUBSDrr(ctx.enc, 0, 1),
            .fmul => try encode.encode_MULSDrr(ctx.enc, 0, 1),
            .fdiv => try encode.encode_DIVSDrr(ctx.enc, 0, 1),
            else => return error.Unsupported,
        }
    }
    try ctx.storeXmm0To(v);
}

fn lowerFloatUnary(ctx: anytype, v: *Value) !void {
    if (!v.ty.isFloat()) return error.Unsupported;
    const src = v.operands[0];
    const src_disp = try ctx.dispOf(src);
    const dst_disp = try ctx.dispOf(v);
    if (v.ty.bits == 32) {
        try encode.encode_MOV32rm(ctx.enc, .rax, .{ .base = .rbp, .disp = src_disp });
        const mask: u64 = if (v.op == .fneg) 0x80000000 else 0x7FFFFFFF;
        try encode.encode_MOV64ri(ctx.enc, .rcx, mask);
        if (v.op == .fneg) {
            try encode.encode_XOR64rr(ctx.enc, .rax, .rcx);
        } else {
            try encode.encode_AND64rr(ctx.enc, .rax, .rcx);
        }
    } else {
        try encode.encode_MOV64rm(ctx.enc, .rax, .{ .base = .rbp, .disp = src_disp });
        const mask: u64 = if (v.op == .fneg) 0x8000000000000000 else 0x7FFFFFFFFFFFFFFF;
        try encode.encode_MOV64ri(ctx.enc, .rcx, mask);
        if (v.op == .fneg) {
            try encode.encode_XOR64rr(ctx.enc, .rax, .rcx);
        } else {
            try encode.encode_AND64rr(ctx.enc, .rax, .rcx);
        }
    }
    try encode.encode_MOV64mr(ctx.enc, .rax, .{ .base = .rbp, .disp = dst_disp });
}

fn lowerIcmp(ctx: anytype, v: *Value) !void {
    const pred = switch (v.extra) {
        .cmp => |p| p,
        else => return error.Unsupported,
    };
    const lhs = v.operands[0];
    const rhs = v.operands[1];
    try ctx.loadValueToReg(lhs, .rax);
    try ctx.loadValueToReg(rhs, .rcx);

    const signed = pred == .slt or pred == .sle or pred == .sgt or pred == .sge;
    if (signed and lhs.ty.isInt()) {
        try ctx.signExtend64(.rax, lhs.ty.bits);
        try ctx.signExtend64(.rcx, rhs.ty.bits);
    }

    try encode.encode_CMP64rr(ctx.enc, .rax, .rcx);
    const cond: Condition = switch (pred) {
        .eq => .e,
        .ne => .ne,
        .ult => .b,
        .ule => .be,
        .ugt => .a,
        .uge => .ae,
        .slt => .l,
        .sle => .le,
        .sgt => .g,
        .sge => .ge,
        else => return error.Unsupported,
    };
    try encode.encode_SETccReg(ctx.enc, cond, .rax);
    try encode.encode_MOVZX32r8(ctx.enc, .rax, .rax);
    try ctx.storeRax(v);
}

fn lowerFcmp(ctx: anytype, v: *Value) !void {
    const pred = switch (v.extra) {
        .cmp => |p| p,
        else => return error.Unsupported,
    };
    const lhs = v.operands[0];
    const rhs = v.operands[1];
    const is_f32 = lhs.ty.bits == 32;
    try ctx.loadFloatToXmm(lhs, 0);
    try ctx.loadFloatToXmm(rhs, 1);
    if (is_f32) {
        try encode.encode_UCOMISSrr(ctx.enc, 0, 1);
    } else {
        try encode.encode_UCOMISDrr(ctx.enc, 0, 1);
    }

    switch (pred) {
        .eq, .oeq => {
            try encode.encode_SETccReg(ctx.enc, .e, .rax);
            try encode.encode_MOVZX32r8(ctx.enc, .rax, .rax);
            try encode.encode_SETccReg(ctx.enc, .np, .rcx);
            try encode.encode_MOVZX32r8(ctx.enc, .rcx, .rcx);
            try encode.encode_AND64rr(ctx.enc, .rax, .rcx);
        },
        .one => {
            try encode.encode_SETccReg(ctx.enc, .ne, .rax);
            try encode.encode_MOVZX32r8(ctx.enc, .rax, .rax);
        },
        .ne => {
            try encode.encode_SETccReg(ctx.enc, .ne, .rax);
            try encode.encode_MOVZX32r8(ctx.enc, .rax, .rax);
            try encode.encode_SETccReg(ctx.enc, .p, .rcx);
            try encode.encode_MOVZX32r8(ctx.enc, .rcx, .rcx);
            try encode.encode_OR64rr(ctx.enc, .rax, .rcx);
        },
        .olt => {
            try encode.encode_SETccReg(ctx.enc, .b, .rax);
            try encode.encode_MOVZX32r8(ctx.enc, .rax, .rax);
            try encode.encode_SETccReg(ctx.enc, .np, .rcx);
            try encode.encode_MOVZX32r8(ctx.enc, .rcx, .rcx);
            try encode.encode_AND64rr(ctx.enc, .rax, .rcx);
        },
        .ole => {
            try encode.encode_SETccReg(ctx.enc, .be, .rax);
            try encode.encode_MOVZX32r8(ctx.enc, .rax, .rax);
            try encode.encode_SETccReg(ctx.enc, .np, .rcx);
            try encode.encode_MOVZX32r8(ctx.enc, .rcx, .rcx);
            try encode.encode_AND64rr(ctx.enc, .rax, .rcx);
        },
        .ogt => {
            try encode.encode_SETccReg(ctx.enc, .a, .rax);
            try encode.encode_MOVZX32r8(ctx.enc, .rax, .rax);
        },
        .oge => {
            try encode.encode_SETccReg(ctx.enc, .ae, .rax);
            try encode.encode_MOVZX32r8(ctx.enc, .rax, .rax);
        },
        .ord => {
            try encode.encode_SETccReg(ctx.enc, .np, .rax);
            try encode.encode_MOVZX32r8(ctx.enc, .rax, .rax);
        },
        .uno => {
            try encode.encode_SETccReg(ctx.enc, .p, .rax);
            try encode.encode_MOVZX32r8(ctx.enc, .rax, .rax);
        },
        else => return error.Unsupported,
    }

    try ctx.storeRax(v);
}

fn lowerIntCast(ctx: anytype, v: *Value) !void {
    const src = v.operands[0];
    try ctx.loadValueToReg(src, .rax);
    switch (v.op) {
        .sext => try ctx.signExtend64(.rax, src.ty.bits),
        .zext => {},
        .trunc => {},
        else => return error.Unsupported,
    }
    try ctx.canonicalizeRax(v.ty.bits);
    try ctx.storeRax(v);
}

fn lowerBitcast(ctx: anytype, v: *Value) !void {
    const src = v.operands[0];
    const total_bits = v.ty.totalBits();
    if (src.ty.totalBits() != total_bits) return error.Unsupported;
    const src_disp = try ctx.dispOf(src);
    if (total_bits == 32) {
        try encode.encode_MOV32rm(ctx.enc, .rax, .{ .base = .rbp, .disp = src_disp });
    } else {
        try encode.encode_MOV64rm(ctx.enc, .rax, .{ .base = .rbp, .disp = src_disp });
    }
    try ctx.storeRax(v);
}

fn lowerIntToFloat(ctx: anytype, v: *Value) !void {
    if (!v.ty.isFloat()) return error.Unsupported;
    const src = v.operands[0];
    if (!src.ty.isInt()) return error.Unsupported;
    const dest_f32 = v.ty.bits == 32;
    try ctx.loadValueToReg(src, .rax);

    switch (v.op) {
        .sitofp => {
            try ctx.signExtend64(.rax, src.ty.bits);
            if (dest_f32) {
                try encode.encode_CVTSI2SS64(ctx.enc, 0, .rax);
            } else {
                try encode.encode_CVTSI2SD64(ctx.enc, 0, .rax);
            }
        },
        .uitofp => {
            if (src.ty.bits == 64) {
                const big = try ctx.newLabel();
                const done = try ctx.newLabel();
                try encode.encode_TEST64rr(ctx.enc, .rax, .rax);
                try ctx.emitJcc(.s, big);
                if (dest_f32) {
                    try encode.encode_CVTSI2SS64(ctx.enc, 0, .rax);
                } else {
                    try encode.encode_CVTSI2SD64(ctx.enc, 0, .rax);
                }
                try ctx.emitJmp(done);
                try ctx.bindLabel(big);
                try encode.encode_MOV64rr(ctx.enc, .rcx, .rax);
                try encode.encode_SHR64ri8(ctx.enc, .rax, 1);
                try encode.encode_AND32ri8(ctx.enc, .rcx, 1);
                try encode.encode_OR64rr(ctx.enc, .rax, .rcx);
                if (dest_f32) {
                    try encode.encode_CVTSI2SS64(ctx.enc, 0, .rax);
                    try encode.encode_ADDSSrr(ctx.enc, 0, 0);
                } else {
                    try encode.encode_CVTSI2SD64(ctx.enc, 0, .rax);
                    try encode.encode_ADDSDrr(ctx.enc, 0, 0);
                }
                try ctx.bindLabel(done);
            } else {
                if (dest_f32) {
                    try encode.encode_CVTSI2SS64(ctx.enc, 0, .rax);
                } else {
                    try encode.encode_CVTSI2SD64(ctx.enc, 0, .rax);
                }
            }
        },
        else => return error.Unsupported,
    }

    try ctx.storeXmm0To(v);
}

fn lowerFloatToInt(ctx: anytype, v: *Value) !void {
    if (!v.ty.isInt()) return error.Unsupported;
    const src = v.operands[0];
    if (!src.ty.isFloat()) return error.Unsupported;
    const src_f32 = src.ty.bits == 32;
    const dst_bits = v.ty.bits;
    try ctx.loadFloatToXmm(src, 0);

    switch (v.op) {
        .fptosi => {
            if (src_f32) {
                try encode.encode_CVTTSS2SI64(ctx.enc, .rax, 0);
            } else {
                try encode.encode_CVTTSD2SI64(ctx.enc, .rax, 0);
            }
            try ctx.canonicalizeRax(dst_bits);
        },
        .fptoui => {
            if (dst_bits == 64) {
                const below = try ctx.newLabel();
                const done = try ctx.newLabel();
                if (src_f32) {
                    try encode.encode_MOV64ri(ctx.enc, .rax, 0x5F000000);
                    try encode.encode_MOVDGprXmm32(ctx.enc, 1, .rax);
                } else {
                    try encode.encode_MOV64ri(ctx.enc, .rax, 0x43E0000000000000);
                    try encode.encode_MOVQGprXmm64(ctx.enc, 1, .rax);
                }
                if (src_f32) {
                    try encode.encode_UCOMISSrr(ctx.enc, 0, 1);
                } else {
                    try encode.encode_UCOMISDrr(ctx.enc, 0, 1);
                }
                try ctx.emitJcc(.b, below);
                if (src_f32) {
                    try encode.encode_SUBSSrr(ctx.enc, 0, 1);
                    try encode.encode_CVTTSS2SI64(ctx.enc, .rax, 0);
                } else {
                    try encode.encode_SUBSDrr(ctx.enc, 0, 1);
                    try encode.encode_CVTTSD2SI64(ctx.enc, .rax, 0);
                }
                try encode.encode_MOV64ri(ctx.enc, .rcx, 0x8000000000000000);
                try encode.encode_ADD64rr(ctx.enc, .rax, .rcx);
                try ctx.emitJmp(done);
                try ctx.bindLabel(below);
                if (src_f32) {
                    try encode.encode_CVTTSS2SI64(ctx.enc, .rax, 0);
                } else {
                    try encode.encode_CVTTSD2SI64(ctx.enc, .rax, 0);
                }
                try ctx.bindLabel(done);
            } else {
                if (src_f32) {
                    try encode.encode_CVTTSS2SI64(ctx.enc, .rax, 0);
                } else {
                    try encode.encode_CVTTSD2SI64(ctx.enc, .rax, 0);
                }
                try ctx.canonicalizeRax(dst_bits);
            }
        },
        else => return error.Unsupported,
    }

    try ctx.storeRax(v);
}

fn lowerFloatCast(ctx: anytype, v: *Value) !void {
    const src = v.operands[0];
    if (!src.ty.isFloat() or !v.ty.isFloat()) return error.Unsupported;
    const src_f32 = src.ty.bits == 32;
    const dst_f32 = v.ty.bits == 32;
    if (src_f32 == dst_f32) return error.Unsupported;
    try ctx.loadFloatToXmm(src, 0);
    if (!dst_f32) {
        try encode.encode_CVTSS2SDrr(ctx.enc, 0, 0);
    } else {
        try encode.encode_CVTSD2SSrr(ctx.enc, 0, 0);
    }
    try ctx.storeXmm0To(v);
}

fn lowerSelect(ctx: anytype, v: *Value) !void {
    if (v.ty.isVoid()) return error.Unsupported;
    const cond = v.operands[0];
    const if_true = v.operands[1];
    const if_false = v.operands[2];
    try ctx.loadValueToReg(if_false, .rax);
    try ctx.loadValueToReg(if_true, .rcx);
    try ctx.loadValueToReg(cond, .rdx);
    try encode.encode_TEST64rr(ctx.enc, .rdx, .rdx);
    try encode.encode_CMOV64rr(ctx.enc, .ne, .rax, .rcx);
    try ctx.storeRax(v);
}

fn lowerFreeze(ctx: anytype, v: *Value) !void {
    if (v.ty.isVoid()) return error.Unsupported;
    try ctx.loadValueToReg(v.operands[0], .rax);
    try ctx.storeRax(v);
}

fn lowerPtrAdd(ctx: anytype, v: *Value) !void {
    const base = v.operands[0];
    const offset = v.operands[1];
    if (!offset.ty.isInt()) return error.Unsupported;
    try ctx.loadValueToReg(base, .rax);
    try ctx.loadValueToReg(offset, .rcx);
    try ctx.signExtend64(.rcx, offset.ty.bits);
    try encode.encode_ADD64rr(ctx.enc, .rax, .rcx);
    try ctx.storeRax(v);
}

pub fn lowerCheckNull(ctx: anytype, v: *Value) !void {
    const ok = try ctx.newLabel();
    try ctx.loadValueToReg(v.operands[0], .rax);
    try encode.encode_TEST64rr(ctx.enc, .rax, .rax);
    try ctx.emitJcc(.ne, ok);
    try ctx.emitTrap(v.trap_code);
    try ctx.bindLabel(ok);
}

pub fn lowerCheckBounds(ctx: anytype, v: *Value) !void {
    const ok = try ctx.newLabel();
    try ctx.loadValueToReg(v.operands[0], .rax);
    try ctx.loadValueToReg(v.operands[1], .rcx);
    try encode.encode_CMP64rr(ctx.enc, .rax, .rcx);
    try ctx.emitJcc(.b, ok);
    try ctx.emitTrap(v.trap_code);
    try ctx.bindLabel(ok);
}

const CallArgCounts = struct {
    int_count: usize,
    float_count: usize,
};

fn countCallArgs(arg_values: []*Value) !CallArgCounts {
    var int_count: usize = 0;
    var float_count: usize = 0;
    for (arg_values) |arg| {
        switch (arg.ty.kind) {
            .float => {
                float_count += 1;
                if (float_count > 8) return error.Unsupported;
            },
            .int, .ptr, .ref => {
                int_count += 1;
                if (int_count > 6) return error.Unsupported;
            },
            else => return error.Unsupported,
        }
    }
    return .{ .int_count = int_count, .float_count = float_count };
}

fn loadCallArgs(ctx: anytype, arg_values: []*Value) !void {
    var int_i: usize = 0;
    var float_i: usize = 0;
    for (arg_values) |arg| {
        const disp = try ctx.dispOf(arg);
        switch (arg.ty.kind) {
            .float => {
                const xmm: u8 = @intCast(float_i);
                float_i += 1;
                if (arg.ty.bits == 32) {
                    try encode.encode_MOVSSrm(ctx.enc, xmm, .{ .base = .rbp, .disp = disp });
                } else {
                    try encode.encode_MOVSDrm(ctx.enc, xmm, .{ .base = .rbp, .disp = disp });
                }
            },
            .int, .ptr, .ref => {
                const reg = int_arg_regs[int_i];
                int_i += 1;
                try encode.encode_MOV64rm(ctx.enc, reg, .{ .base = .rbp, .disp = disp });
            },
            else => return error.Unsupported,
        }
    }
}

fn validateCTailPreserved(ctx: anytype, info: ir.CallInfo, arg_values: []*Value) !void {
    if (custom_calls.preservedHasGpr(ctx.preserved, .rax)) return error.Unsupported;
    if (info.callee == .indirect and custom_calls.preservedHasGpr(ctx.preserved, .r11)) {
        return error.Unsupported;
    }
    var int_i: usize = 0;
    var float_i: usize = 0;
    for (arg_values) |arg| {
        switch (arg.ty.kind) {
            .float => {
                const xmm: u8 = @intCast(float_i);
                float_i += 1;
                if (custom_calls.preservedHasXmm(ctx.preserved, xmm)) return error.Unsupported;
            },
            .int, .ptr, .ref => {
                const reg = int_arg_regs[int_i];
                int_i += 1;
                if (custom_calls.preservedHasGpr(ctx.preserved, reg)) return error.Unsupported;
            },
            else => return error.Unsupported,
        }
    }
}

fn lowerTailCall(ctx: anytype, v: *Value, info: ir.CallInfo) !void {
    if (!v.ty.isVoid()) {
        const supported = switch (v.ty.kind) {
            .int => v.ty.bits == 1 or v.ty.bits == 8 or v.ty.bits == 16 or v.ty.bits == 32 or v.ty.bits == 64,
            .float => v.ty.bits == 32 or v.ty.bits == 64,
            .ptr, .ref => true,
            else => false,
        };
        if (!supported) return error.Unsupported;
    }
    const callee_loc = try custom_calls.cReturnLocation(v.ty);
    try custom_calls.validateTailReturn(ctx, callee_loc);

    const arg_values: []*Value = if (info.callee == .indirect) v.operands[1..] else v.operands;
    const counts = try countCallArgs(arg_values);
    try validateCTailPreserved(ctx, info, arg_values);
    try ctx.restorePreserved();
    try loadCallArgs(ctx, arg_values);
    try encode.encode_MOV32ri(ctx.enc, .rax, @intCast(counts.float_count));

    switch (info.callee) {
        .function => |callee| {
            try custom_calls.leaveFrame(ctx);
            try custom_calls.emitJumpSymbol(ctx, callee.name);
        },
        .symbol => |name| {
            if (name.len == 0) return error.Unsupported;
            try custom_calls.leaveFrame(ctx);
            try custom_calls.emitJumpSymbol(ctx, name);
        },
        .indirect => {
            const callee = v.operands[0];
            try ctx.loadValueToReg(callee, .r11);
            try custom_calls.leaveFrame(ctx);
            try encode.encode_JMP64r(ctx.enc, .r11);
        },
    }
}

pub fn lowerCall(ctx: anytype, v: *Value) !void {
    const info = switch (v.extra) {
        .call => |c| c,
        else => return error.Unsupported,
    };
    // NOTE: non-C built-in conventions stay verifier-valid until callee-popped argument areas exist.
    switch (info.cc) {
        .custom => {
            const conv = try abi.resolve(ctx.arena, ctx.func.module, info.cc);
            try custom_calls.lowerCustomCall(ctx, v, info, conv);
            return;
        },
        .c => {},
        else => return error.Unsupported,
    }

    if (info.tail) {
        try lowerTailCall(ctx, v, info);
        return;
    }

    const arg_values: []*Value = if (info.callee == .indirect) v.operands[1..] else v.operands;
    const counts = try countCallArgs(arg_values);
    try loadCallArgs(ctx, arg_values);
    try encode.encode_MOV32ri(ctx.enc, .rax, @intCast(counts.float_count));

    switch (info.callee) {
        .function => |callee| try custom_calls.emitCallSymbol(ctx, callee.name),
        .symbol => |name| {
            if (name.len == 0) return error.Unsupported;
            try custom_calls.emitCallSymbol(ctx, name);
        },
        .indirect => {
            const callee = v.operands[0];
            try ctx.loadValueToReg(callee, .r11);
            try encode.encode_CALL64r(ctx.enc, .r11);
        },
    }

    if (v.ty.isVoid()) return;
    switch (v.ty.kind) {
        .float => {
            if (v.ty.bits == 32) {
                try encode.encode_MOVDXmmGpr32(ctx.enc, .rax, 0);
            } else {
                try encode.encode_MOVQXmmGpr64(ctx.enc, .rax, 0);
            }
            try ctx.storeRax(v);
        },
        .int => {
            try ctx.canonicalizeRax(v.ty.bits);
            try ctx.storeRax(v);
        },
        .ptr, .ref => try ctx.storeRax(v),
        else => return error.Unsupported,
    }
}
