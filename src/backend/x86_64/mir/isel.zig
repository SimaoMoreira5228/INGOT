const std = @import("std");
const ir = @import("../../../ir/mod.zig");
const mir = @import("../../../mir/mod.zig");
const pattern_table = @import("../../../isel/mod.zig");
const encode = @import("x86_64_gen");

fn irOpFor(op: mir.Op) ?ir.Op {
    return switch (op) {
        .add => .add,
        .sub => .sub,
        .mul => .mul,
        .udiv => .udiv,
        .sdiv => .sdiv,
        .urem => .urem,
        .srem => .srem,
        .and_ => .and_,
        .or_ => .or_,
        .xor => .xor,
        .shl => .shl,
        .lshr => .lshr,
        .ashr => .ashr,
        .udiv_safe => .udiv_safe,
        .sdiv_safe => .sdiv_safe,
        .urem_safe => .urem_safe,
        .srem_safe => .srem_safe,
        .fadd => .fadd,
        .fsub => .fsub,
        .fmul => .fmul,
        .fdiv => .fdiv,
        .fneg => .fneg,
        .fabs => .fabs,
        .icmp => .icmp,
        .fcmp => .fcmp,
        .sext => .sext,
        .zext => .zext,
        .trunc => .trunc,
        .bitcast => .bitcast,
        .sitofp => .sitofp,
        .uitofp => .uitofp,
        .fptosi => .fptosi,
        .fptoui => .fptoui,
        .fpext => .fpext,
        .fptrunc => .fptrunc,
        .select => .select,
        .load => .load,
        .store => .store,
        .global_addr => .global_addr,
        .call => .call,
        .br => .br,
        .brif => .brif,
        .ret => .ret,
        .ptradd => .ptradd,
        .const_int => .const_int,
        else => null,
    };
}

fn contains(matches: []const encode.Match, expected: []const encode.InstId) ?encode.InstId {
    for (expected) |want| {
        for (matches) |match| {
            if (match.inst == want) return want;
        }
    }
    return null;
}

fn expectId(id: encode.InstId, expected: []const encode.InstId) !encode.InstId {
    if (expected.len == 0) return id;
    for (expected) |want| {
        if (want == id) return id;
    }
    return error.Unsupported;
}

pub fn requireInst(id: encode.InstId) !encode.InstId {
    const desc = encode.instDesc(id);
    if (desc.name.len == 0) return error.Unsupported;
    return id;
}

pub fn requireIrPattern(
    op: ir.Op,
    bits: u16,
    pred: ?ir.CmpPred,
    expected: []const encode.InstId,
) !encode.InstId {
    var matches: [32]encode.Match = undefined;
    const found = pattern_table.selectX86(op, bits, pred, &matches);
    if (found.len == 0) return error.Unsupported;
    const id = contains(found, expected) orelse return error.Unsupported;
    return requireInst(id);
}

pub fn requirePattern(
    op: mir.Op,
    bits: u16,
    pred: ?ir.CmpPred,
    expected: []const encode.InstId,
) !encode.InstId {
    const ir_op = irOpFor(op) orelse return error.Unsupported;
    return requireIrPattern(ir_op, bits, pred, expected);
}

pub fn requireOpName(name: []const u8, arity: usize, expected: []const encode.InstId) !encode.InstId {
    var matches: [32]encode.Match = undefined;
    const count = encode.matchOp(&matches, name, arity);
    if (count == 0) return error.Unsupported;
    const id = contains(matches[0..count], expected) orelse return error.Unsupported;
    return requireInst(id);
}

pub fn patternName(buf: []u8, prefix: []const u8, kind: []const u8, bits: u16) ![]const u8 {
    return std.fmt.bufPrint(buf, "{s}.{s}{d}", .{ prefix, kind, bits }) catch return error.OutputTooLarge;
}

pub fn intPatternBits(bits: u16) !u16 {
    return switch (bits) {
        32 => 32,
        1, 8, 16, 64 => 64,
        else => error.Unsupported,
    };
}

pub fn requireIntBinary(op: mir.Op, bits: u16, expected: []const encode.InstId) !encode.InstId {
    const sel_bits = try intPatternBits(bits);
    return requirePattern(op, sel_bits, null, expected);
}

pub fn requireDiv(op: mir.Op, bits: u16, expected: []const encode.InstId) !encode.InstId {
    const sel_bits: u16 = switch (bits) {
        32 => 32,
        1, 8, 16, 64 => 64,
        else => return error.Unsupported,
    };
    return requirePattern(op, sel_bits, null, expected);
}

pub fn requireSelect(bits: u16, expected: []const encode.InstId) !encode.InstId {
    const sel_bits: u16 = switch (bits) {
        32 => 32,
        1, 8, 16, 64 => 64,
        else => return error.Unsupported,
    };
    return requirePattern(.select, sel_bits, null, expected);
}

pub fn requireFcmp(bits: u16, pred: ?ir.CmpPred, expected: []const encode.InstId) !encode.InstId {
    return requirePattern(.fcmp, bits, pred, expected);
}

pub fn requireCast(
    op: mir.Op,
    src_bits: u16,
    dst_bits: u16,
    expected: []const encode.InstId,
) !encode.InstId {
    var matches: [32]encode.Match = undefined;
    switch (op) {
        .sext => {
            if (src_bits == 1) {
                const id = try requirePattern(.shl, 64, null, &.{.SHL64ri8});
                _ = try requirePattern(.ashr, 64, null, &.{.SAR64ri8});
                return expectId(id, expected);
            }
            if (src_bits != 8 and src_bits != 16 and src_bits != 32) return error.Unsupported;
            const found = pattern_table.selectX86Cast(.sext, src_bits, 64, &matches);
            if (found.len == 0) return error.Unsupported;
            const id = contains(found, expected) orelse return error.Unsupported;
            return requireInst(id);
        },
        .zext => {
            if (src_bits == 8 or src_bits == 16) {
                const found = pattern_table.selectX86Cast(.zext, src_bits, 32, &matches);
                if (found.len == 0) return error.Unsupported;
                const id = contains(found, expected) orelse return error.Unsupported;
                return requireInst(id);
            }
            if (src_bits == 1) {
                const id = try requirePattern(.and_, 32, null, &.{.AND32ri8});
                return expectId(id, expected);
            }
            if (src_bits == 32) {
                return expectId(try requireInst(.MOV32rr), expected);
            }
            if (src_bits == 64) {
                return expectId(try requireInst(.MOV64rr), expected);
            }
            return error.Unsupported;
        },
        .trunc => {
            switch (dst_bits) {
                1 => {
                    const id = try requirePattern(.and_, 32, null, &.{.AND32ri8});
                    return expectId(id, expected);
                },
                8 => {
                    const found = pattern_table.selectX86Cast(.zext, 8, 32, &matches);
                    if (found.len == 0) return error.Unsupported;
                    const id = contains(found, expected) orelse return error.Unsupported;
                    return requireInst(id);
                },
                16 => {
                    const found = pattern_table.selectX86Cast(.zext, 16, 32, &matches);
                    if (found.len == 0) return error.Unsupported;
                    const id = contains(found, expected) orelse return error.Unsupported;
                    return requireInst(id);
                },
                32 => return expectId(try requireInst(.MOV32rr), expected),
                else => return error.Unsupported,
            }
        },
        else => return error.Unsupported,
    }
}

pub fn requireBitcast(dst_is_float: bool, bits: u16, expected: []const encode.InstId) !encode.InstId {
    var matches: [32]encode.Match = undefined;
    const found = pattern_table.selectX86Bitcast(dst_is_float, bits, &matches);
    if (found.len == 0) return error.Unsupported;
    const id = contains(found, expected) orelse return error.Unsupported;
    return requireInst(id);
}

pub fn requireFloatUnary(op: mir.Op, bits: u16) !encode.InstId {
    if (bits != 32 and bits != 64) return error.Unsupported;
    const src_bitcast: encode.InstId = if (bits == 32) .MOVDXmmGpr32 else .MOVQXmmGpr64;
    const dst_bitcast: encode.InstId = if (bits == 32) .MOVDGprXmm32 else .MOVQGprXmm64;
    const src_expected = [_]encode.InstId{src_bitcast};
    const dst_expected = [_]encode.InstId{dst_bitcast};
    _ = try requireBitcast(false, bits, &src_expected);
    _ = try requireBitcast(true, bits, &dst_expected);
    _ = try requireInst(.MOV64ri);
    return switch (op) {
        .fneg => requirePattern(.xor, 64, null, &.{.XOR64rr}),
        .fabs => requirePattern(.and_, 64, null, &.{.AND64rr}),
        else => error.Unsupported,
    };
}

pub fn aluImmId(op: mir.Op, value: i32, bits: u16) !encode.InstId {
    const short = value >= -128 and value <= 127;
    if (bits == 32) {
        const expected: []const encode.InstId = switch (op) {
            .add => if (short) &.{.ADD32ri8} else &.{.ADD32ri32},
            .sub => if (short) &.{.SUB32ri8} else &.{.SUB32ri32},
            .and_ => if (short) &.{.AND32ri8} else &.{.AND32ri32},
            .or_ => if (short) &.{.OR32ri8} else &.{.OR32ri32},
            .xor => if (short) &.{.XOR32ri8} else &.{.XOR32ri32},
            else => return error.Unsupported,
        };
        return requirePattern(op, 32, null, expected);
    }
    const expected: []const encode.InstId = switch (op) {
        .add => &.{.ADD64ri32},
        .sub => &.{.SUB64ri32},
        .and_ => &.{.AND64ri32},
        .or_ => &.{.OR64ri32},
        .xor => &.{.XOR64ri32},
        else => return error.Unsupported,
    };
    return requirePattern(op, 64, null, expected);
}

pub fn shiftImmId(op: mir.Op, bits: u16) !encode.InstId {
    if (bits == 32) {
        const expected: []const encode.InstId = switch (op) {
            .shl => &.{.SHL32ri8},
            .lshr => &.{.SHR32ri8},
            .ashr => &.{.SAR32ri8},
            else => return error.Unsupported,
        };
        return requirePattern(op, 32, null, expected);
    }
    const expected: []const encode.InstId = switch (op) {
        .shl => &.{.SHL64ri8},
        .lshr => &.{.SHR64ri8},
        .ashr => &.{.SAR64ri8},
        else => return error.Unsupported,
    };
    return requirePattern(op, 64, null, expected);
}

pub fn regBinId(op: mir.Op, bits: u16) !encode.InstId {
    if (bits == 32) {
        const expected: []const encode.InstId = switch (op) {
            .add => &.{.ADD32rr},
            .sub => &.{.SUB32rr},
            .mul => &.{.IMUL32rr},
            .and_ => &.{.AND32rr},
            .or_ => &.{.OR32rr},
            .xor => &.{.XOR32rr},
            else => return error.Unsupported,
        };
        return requirePattern(op, 32, null, expected);
    }
    const expected: []const encode.InstId = switch (op) {
        .add => &.{.ADD64rr},
        .sub => &.{.SUB64rr},
        .mul => &.{.IMUL64rr},
        .and_ => &.{.AND64rr},
        .or_ => &.{.OR64rr},
        .xor => &.{.XOR64rr},
        else => return error.Unsupported,
    };
    return requirePattern(op, 64, null, expected);
}

pub fn shiftRegId(op: mir.Op, bits: u16) !encode.InstId {
    if (bits == 32) {
        const expected: []const encode.InstId = switch (op) {
            .shl => &.{.SHL32rCL},
            .lshr => &.{.SHR32rCL},
            .ashr => &.{.SAR32rCL},
            else => return error.Unsupported,
        };
        return requirePattern(op, 32, null, expected);
    }
    const expected: []const encode.InstId = switch (op) {
        .shl => &.{.SHL64rCL},
        .lshr => &.{.SHR64rCL},
        .ashr => &.{.SAR64rCL},
        else => return error.Unsupported,
    };
    return requirePattern(op, 64, null, expected);
}

pub fn leaId(bits: u16) !encode.InstId {
    const sel_bits: u16 = if (bits == 32) 32 else 64;
    const expected: []const encode.InstId = if (sel_bits == 32) &.{.LEA32rm} else &.{.LEA64rm};
    return requirePattern(.ptradd, sel_bits, null, expected);
}

fn validateFallbackLoad(ty: *const ir.Type) !void {
    if (ty.isFloat()) {
        if (ty.bits == 32) {
            _ = try requireOpName("load.i32", 1, &.{.MOV32rm});
            return;
        }
        if (ty.bits == 64) {
            _ = try requireOpName("load.i64", 1, &.{.MOV64rm});
            return;
        }
        return error.Unsupported;
    }
    if (ty.isPointer()) {
        _ = try requireOpName("load.i64", 1, &.{.MOV64rm});
        return;
    }
    if (!ty.isInt()) return error.Unsupported;
    const expected: []const encode.InstId = switch (ty.bits) {
        1, 8 => &.{.MOVZX32m8},
        16 => &.{.MOVZX32m16},
        32 => &.{.MOV32rm},
        64 => &.{.MOV64rm},
        else => return error.Unsupported,
    };
    var buf: [32]u8 = undefined;
    const bits: u16 = if (ty.bits == 1) 8 else ty.bits;
    const name = try patternName(&buf, "load", "i", bits);
    _ = try requireOpName(name, 1, expected);
}

fn validateFallbackStore(ty: *const ir.Type) !void {
    if (ty.isFloat()) {
        if (ty.bits == 32) {
            _ = try requireOpName("store.i32", 2, &.{.MOV32mr});
            return;
        }
        if (ty.bits == 64) {
            _ = try requireOpName("store.i64", 2, &.{.MOV64mr});
            return;
        }
        return error.Unsupported;
    }
    if (ty.isPointer()) {
        _ = try requireOpName("store.i64", 2, &.{.MOV64mr});
        return;
    }
    if (!ty.isInt()) return error.Unsupported;
    const expected: []const encode.InstId = switch (ty.bits) {
        1, 8 => &.{.MOV8mr},
        16 => &.{.MOV16mr},
        32 => &.{.MOV32mr},
        64 => &.{.MOV64mr},
        else => return error.Unsupported,
    };
    var buf: [32]u8 = undefined;
    const bits: u16 = if (ty.bits == 1) 8 else ty.bits;
    const name = try patternName(&buf, "store", "i", bits);
    _ = try requireOpName(name, 2, expected);
}

pub fn validateFallbackValue(v: *const ir.Value) !void {
    switch (v.op) {
        .const_int, .const_float, .const_null => {
            _ = try requireInst(.MOV64ri);
        },
        .add, .sub, .mul, .and_, .or_, .xor => {
            const expected: []const encode.InstId = switch (v.op) {
                .add => &.{.ADD64rr},
                .sub => &.{.SUB64rr},
                .mul => &.{.IMUL64rr},
                .and_ => &.{.AND64rr},
                .or_ => &.{.OR64rr},
                .xor => &.{.XOR64rr},
                else => unreachable,
            };
            _ = try requireIrPattern(v.op, 64, null, expected);
        },
        .shl, .lshr, .ashr => {
            const expected: []const encode.InstId = switch (v.op) {
                .shl => &.{.SHL64rCL},
                .lshr => &.{.SHR64rCL},
                .ashr => &.{.SAR64rCL},
                else => unreachable,
            };
            _ = try requireIrPattern(v.op, 64, null, expected);
        },
        .udiv, .urem, .udiv_safe, .urem_safe => {
            _ = try requireIrPattern(v.op, 64, null, &.{.DIV64r});
        },
        .sdiv, .srem, .sdiv_safe, .srem_safe => {
            _ = try requireIrPattern(v.op, 64, null, &.{.IDIV64r});
        },
        .fadd, .fsub, .fmul, .fdiv => {
            const bits = v.ty.bits;
            const expected: []const encode.InstId = switch (v.op) {
                .fadd => if (bits == 32) &.{.ADDSSrr} else &.{.ADDSDrr},
                .fsub => if (bits == 32) &.{.SUBSSrr} else &.{.SUBSDrr},
                .fmul => if (bits == 32) &.{.MULSSrr} else &.{.MULSDrr},
                .fdiv => if (bits == 32) &.{.DIVSSrr} else &.{.DIVSDrr},
                else => unreachable,
            };
            _ = try requireIrPattern(v.op, bits, null, expected);
        },
        .fneg, .fabs => {
            _ = try requireInst(.MOV64ri);
            if (v.op == .fneg) {
                _ = try requireIrPattern(.xor, 64, null, &.{.XOR64rr});
            } else {
                _ = try requireIrPattern(.and_, 64, null, &.{.AND64rr});
            }
            if (v.ty.bits == 32) {
                _ = try requireInst(.MOV32rm);
            } else {
                _ = try requireInst(.MOV64rm);
            }
            _ = try requireInst(.MOV64mr);
        },
        .icmp => {
            const pred = switch (v.extra) {
                .cmp => |p| p,
                else => return error.Unsupported,
            };
            _ = try requireIrPattern(.icmp, 64, pred, &.{.CMP64rr});
            _ = try requireInst(.SETccReg);
            _ = try requireCast(.zext, 8, 32, &.{.MOVZX32r8});
        },
        .fcmp => {
            const bits = v.operands[0].ty.bits;
            const expected: []const encode.InstId = if (bits == 32) &.{.UCOMISSrr} else &.{.UCOMISDrr};
            _ = try requireIrPattern(.fcmp, bits, null, expected);
            _ = try requireInst(.SETccReg);
            _ = try requireCast(.zext, 8, 32, &.{.MOVZX32r8});
            _ = try requireIrPattern(.and_, 64, null, &.{.AND64rr});
            _ = try requireIrPattern(.or_, 64, null, &.{.OR64rr});
        },
        .sext, .zext, .trunc => {
            const src_bits = v.operands[0].ty.bits;
            const dst_bits = v.ty.bits;
            const expected: []const encode.InstId = switch (v.op) {
                .sext => switch (src_bits) {
                    1 => &.{.SHL64ri8},
                    8 => &.{.MOVSX64r8},
                    16 => &.{.MOVSX64r16},
                    32 => &.{.MOVSXD64},
                    else => return error.Unsupported,
                },
                .zext => switch (src_bits) {
                    1 => &.{.AND32ri8},
                    8 => &.{.MOVZX32r8},
                    16 => &.{.MOVZX32r16},
                    32 => &.{.MOV32rr},
                    64 => &.{.MOV64rr},
                    else => return error.Unsupported,
                },
                .trunc => switch (dst_bits) {
                    1 => &.{.AND32ri8},
                    8 => &.{.MOVZX32r8},
                    16 => &.{.MOVZX32r16},
                    32 => &.{.MOV32rr},
                    else => return error.Unsupported,
                },
                else => unreachable,
            };
            const mop: mir.Op = switch (v.op) {
                .sext => .sext,
                .zext => .zext,
                .trunc => .trunc,
                else => unreachable,
            };
            _ = try requireCast(mop, src_bits, dst_bits, expected);
        },
        .bitcast => {
            const bits = v.ty.totalBits();
            if (bits == 32) {
                _ = try requireInst(.MOV32rm);
            } else {
                _ = try requireInst(.MOV64rm);
            }
            _ = try requireInst(.MOV64mr);
        },
        .sitofp, .uitofp => {
            const bits = v.ty.bits;
            const expected: []const encode.InstId = if (bits == 32) &.{.CVTSI2SS64} else &.{.CVTSI2SD64};
            _ = try requireIrPattern(v.op, bits, null, expected);
            if (v.op == .uitofp and v.operands[0].ty.bits == 64) {
                _ = try requireInst(.MOV64ri);
                const bc_expected: []const encode.InstId = if (bits == 32) &.{.MOVDGprXmm32} else &.{.MOVQGprXmm64};
                _ = try requireBitcast(true, bits, bc_expected);
                const add_expected: []const encode.InstId = if (bits == 32) &.{.ADDSSrr} else &.{.ADDSDrr};
                _ = try requireIrPattern(.fadd, bits, null, add_expected);
            }
        },
        .fptosi, .fptoui => {
            const src_bits = v.operands[0].ty.bits;
            const expected: []const encode.InstId = if (src_bits == 32) &.{.CVTTSS2SI64} else &.{.CVTTSD2SI64};
            _ = try requireIrPattern(v.op, src_bits, null, expected);
            if (v.op == .fptoui and v.ty.bits == 64) {
                _ = try requireInst(.MOV64ri);
                const bc_expected: []const encode.InstId = if (src_bits == 32) &.{.MOVDGprXmm32} else &.{.MOVQGprXmm64};
                _ = try requireBitcast(true, src_bits, bc_expected);
                const cmp_expected: []const encode.InstId = if (src_bits == 32) &.{.UCOMISSrr} else &.{.UCOMISDrr};
                _ = try requireIrPattern(.fcmp, src_bits, null, cmp_expected);
                const sub_expected: []const encode.InstId = if (src_bits == 32) &.{.SUBSSrr} else &.{.SUBSDrr};
                _ = try requireIrPattern(.fsub, src_bits, null, sub_expected);
                _ = try requireInst(.ADD64rr);
            }
        },
        .fpext, .fptrunc => {
            const src_bits = v.operands[0].ty.bits;
            const expected: []const encode.InstId = switch (v.op) {
                .fpext => &.{.CVTSS2SDrr},
                .fptrunc => &.{.CVTSD2SSrr},
                else => unreachable,
            };
            _ = try requireIrPattern(v.op, src_bits, null, expected);
        },
        .select => {
            _ = try requireIrPattern(.select, 64, null, &.{.CMOV64rr});
            _ = try requireInst(.TEST64rr);
        },
        .ptradd => {
            _ = try requireIrPattern(.add, 64, null, &.{.ADD64rr});
        },
        .alloca => {
            _ = try requireInst(.LEA64rm);
        },
        .load => try validateFallbackLoad(v.ty),
        .store => try validateFallbackStore(v.operands[1].ty),
        .global_addr => {
            _ = try requireOpName("global_addr", 1, &.{.LEA64rip});
        },
        .call => {
            const info = switch (v.extra) {
                .call => |c| c,
                else => return error.Unsupported,
            };
            _ = try requireInst(.MOV32ri);
            switch (info.callee) {
                .symbol, .function => {
                    if (info.tail) {
                        _ = try requireOpName("br", 1, &.{.JMPrel32});
                    } else {
                        _ = try requireOpName("call", 1, &.{.CALLrel32});
                    }
                },
                .indirect => {
                    if (info.tail) {
                        _ = try requireOpName("br", 1, &.{.JMP64r});
                    } else {
                        _ = try requireOpName("call", 1, &.{.CALL64r});
                    }
                },
            }
        },
        .br => {
            _ = try requireOpName("br", 1, &.{.JMPrel32});
        },
        .brif => {
            _ = try requireOpName("brif", 2, &.{.JCCrel32});
            _ = try requireInst(.TEST64rr);
        },
        .ret => {
            _ = try requireOpName("ret", 0, &.{.RET64});
        },
        .unreachable_, .trap => {
            _ = try requireInst(.UD2);
        },
        .check_null => {
            _ = try requireInst(.TEST64rr);
            _ = try requireInst(.UD2);
        },
        .check_bounds => {
            _ = try requireInst(.CMP64rr);
            _ = try requireInst(.UD2);
        },
        else => {},
    }
}

pub fn requireRawGprMove() !void {
    _ = try requireInst(.MOV64rr);
}

pub fn requireRawFprMove(is_load: bool, bits: u16) !void {
    if (is_load) {
        const expected: []const encode.InstId = if (bits == 32) &.{.MOVDXmmGpr32} else &.{.MOVQXmmGpr64};
        _ = try requireBitcast(false, bits, expected);
        return;
    }
    const expected: []const encode.InstId = if (bits == 32) &.{.MOVDGprXmm32} else &.{.MOVQGprXmm64};
    _ = try requireBitcast(true, bits, expected);
}

pub fn requireSlotRawLoad(float32: bool) !void {
    if (float32) {
        _ = try requireOpName("load.i32", 1, &.{.MOV32rm});
        return;
    }
    _ = try requireOpName("load.i64", 1, &.{.MOV64rm});
}

pub fn requireSlotRawStore() !void {
    _ = try requireOpName("store.i64", 2, &.{.MOV64mr});
}

pub fn requireFloatMove(is_load: bool, from_slot: bool, bits: u16) !void {
    if (from_slot) {
        var buf: [32]u8 = undefined;
        const prefix: []const u8 = if (is_load) "load" else "store";
        const name = try patternName(&buf, prefix, "f", bits);
        if (is_load) {
            const expected: []const encode.InstId = if (bits == 32) &.{.MOVSSrm} else &.{.MOVSDrm};
            _ = try requireOpName(name, 1, expected);
        } else {
            const expected: []const encode.InstId = if (bits == 32) &.{.MOVSSmr} else &.{.MOVSDmr};
            _ = try requireOpName(name, 2, expected);
        }
        return;
    }
    if (bits == 32) {
        _ = try requireInst(.MOVSSrr);
        return;
    }
    _ = try requireInst(.MOVSDrr);
}

fn vectorOpBase(op: mir.Op) ![]const u8 {
    return switch (op) {
        .add => "add",
        .sub => "sub",
        .mul => "mul",
        .and_ => "and",
        .or_ => "or",
        .xor => "xor",
        .shl => "shl",
        .lshr => "lshr",
        .ashr => "ashr",
        .fadd => "fadd",
        .fsub => "fsub",
        .fmul => "fmul",
        .fdiv => "fdiv",
        .fneg => "fneg",
        .fabs => "fabs",
        else => error.Unsupported,
    };
}

pub fn requireVectorBinary(
    op: mir.Op,
    ty: mir.MirType,
    expected: []const encode.InstId,
) !encode.InstId {
    if (!ty.isVector()) return error.Unsupported;
    var name_buf: [64]u8 = undefined;
    const base = try vectorOpBase(op);
    const name = switch (op) {
        .and_, .or_, .xor => std.fmt.bufPrint(&name_buf, "{s}.vec", .{base}) catch return error.OutputTooLarge,
        .fadd, .fsub, .fmul, .fdiv => std.fmt.bufPrint(&name_buf, "{s}.vec.f{d}", .{ base, ty.bits }) catch return error.OutputTooLarge,
        else => blk: {
            const kind: []const u8 = if (ty.elem_kind == .float) "f" else "i";
            break :blk std.fmt.bufPrint(&name_buf, "{s}.vec.{s}{d}", .{ base, kind, ty.bits }) catch return error.OutputTooLarge;
        },
    };
    return requireOpName(name, 2, expected);
}

pub fn requireVectorUnary(
    op: mir.Op,
    ty: mir.MirType,
    expected: []const encode.InstId,
) !encode.InstId {
    if (!ty.isVector()) return error.Unsupported;
    var name_buf: [64]u8 = undefined;
    const base = try vectorOpBase(op);
    const name = std.fmt.bufPrint(&name_buf, "{s}.vec", .{base}) catch return error.OutputTooLarge;
    return requireOpName(name, 1, expected);
}

pub fn requireVectorSplat(ty: mir.MirType, expected: []const encode.InstId) !encode.InstId {
    if (!ty.isVector()) return error.Unsupported;
    var name_buf: [32]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "splat.vec{d}", .{ty.bits}) catch return error.OutputTooLarge;
    return requireOpName(name, 1, expected);
}

pub fn requireVectorShift(
    op: mir.Op,
    ty: mir.MirType,
    expected: []const encode.InstId,
) !encode.InstId {
    if (!ty.isVector() or ty.elem_kind != .int) return error.Unsupported;
    var name_buf: [64]u8 = undefined;
    const base = try vectorOpBase(op);
    const name = std.fmt.bufPrint(&name_buf, "{s}.vec.i{d}", .{ base, ty.bits }) catch return error.OutputTooLarge;
    return requireOpName(name, 2, expected);
}

pub fn requireVectorLoad(ty: mir.MirType, expected: []const encode.InstId) !encode.InstId {
    if (!ty.isVector()) return error.Unsupported;
    var name_buf: [32]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "load.vec{d}", .{ty.totalBits()}) catch return error.OutputTooLarge;
    return requireOpName(name, 1, expected);
}

pub fn requireVectorStore(ty: mir.MirType, expected: []const encode.InstId) !encode.InstId {
    if (!ty.isVector()) return error.Unsupported;
    var name_buf: [32]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "store.vec{d}", .{ty.totalBits()}) catch return error.OutputTooLarge;
    return requireOpName(name, 2, expected);
}
