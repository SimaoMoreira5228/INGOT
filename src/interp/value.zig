const std = @import("std");
const ir = @import("../ir/mod.zig");
const types = @import("../ir/types.zig");
const wide_float = @import("wide_float.zig");

const Type = types.Type;

pub const Error = error{
    OutOfMemory,
    MissingEntry,
    MissingTerminator,
    ArgumentCountMismatch,
    ArgumentTypeMismatch,
    UndefinedValue,
    UndefinedBehavior,
    Unreachable,
    UnsupportedType,
    UnsupportedExternalCall,
    UnsupportedIndirectCall,
    UnsupportedGlobal,
    LongDoubleUnsupported,
    StackOverflow,
    InvalidMemoryAccess,
    InvalidAllocation,
    InvalidEdge,
    InvalidOperand,
    InvalidPredicate,
    InvalidReturn,
    TypeMismatch,
    Trapped,
};

pub const Result = struct {
    ty: *const Type,
    bits: u128 = 0,
    wide: ?[]const u64 = null,
    poison: bool = false,
    elements: []const Result = &.{},

    pub fn fromInt(ty: *const Type, value: i128) Result {
        return makeResult(ty, @bitCast(value), false);
    }

    pub fn fromFloat(ty: *const Type, bits: u64) Result {
        return makeResult(ty, bits, false);
    }

    pub fn fromPtr(ty: *const Type, address: u64) Result {
        return makeResult(ty, address, false);
    }

    pub fn fromTuple(ty: *const Type, elements: []const Result) Result {
        return .{ .ty = ty, .elements = elements };
    }

    pub fn fromVector(ty: *const Type, elements: []const Result) Result {
        return .{ .ty = ty, .elements = elements };
    }

    pub fn deinit(self: Result, gpa: std.mem.Allocator) void {
        if (self.elements.len > 0) {
            for (self.elements) |element| element.deinit(gpa);
            gpa.free(@constCast(self.elements));
        }
        if (self.wide) |limbs| gpa.free(@constCast(limbs));
    }
};

pub fn cloneResult(self: Result, gpa: std.mem.Allocator) Error!Result {
    if (self.elements.len > 0) {
        const elements = try gpa.alloc(Result, self.elements.len);
        var built: usize = 0;
        errdefer {
            for (elements[0..built]) |element| element.deinit(gpa);
            gpa.free(elements);
        }
        for (self.elements, 0..) |element, i| {
            elements[i] = try cloneResult(element, gpa);
            built += 1;
        }
        return .{
            .ty = self.ty,
            .poison = self.poison,
            .elements = elements,
        };
    }
    if (self.wide) |limbs| {
        const owned = try gpa.alloc(u64, limbs.len);
        @memcpy(owned, limbs);
        return .{
            .ty = self.ty,
            .bits = self.bits,
            .wide = owned,
            .poison = self.poison,
        };
    }
    return self;
}

pub fn getResult(results: []const ?Result, v: *ir.Value) Error!Result {
    const id: usize = @intCast(v.id);
    if (id >= results.len) return error.UndefinedValue;
    return results[id] orelse error.UndefinedValue;
}

pub fn evalConst(v: *ir.Value) Error!Result {
    return switch (v.op) {
        .const_int => {
            if (!v.ty.isInt() or v.ty.bits == 0 or v.ty.bits > 128) return error.UnsupportedType;
            const bytes = switch (v.extra) {
                .int_const => |b| b,
                else => return error.InvalidOperand,
            };
            if (bytes.len != v.ty.sizeBytes()) return error.InvalidOperand;
            var raw: u128 = 0;
            for (bytes, 0..) |byte, i| {
                const shift: u7 = @intCast(i * 8);
                raw |= @as(u128, byte) << shift;
            }
            return makeResult(v.ty, raw, false);
        },
        .const_float => {
            if (!v.ty.isFloat()) return error.TypeMismatch;
            _ = try floatWidth(v.ty);
            const bits = switch (v.extra) {
                .float_const => |value| value,
                else => return error.InvalidOperand,
            };
            return makeResult(v.ty, bits, false);
        },
        .const_null => {
            if (!v.ty.isPointer()) return error.TypeMismatch;
            return makeResult(v.ty, 0, false);
        },
        else => return error.InvalidOperand,
    };
}

pub fn evalIntBinary(results: []?Result, v: *ir.Value) Error!Result {
    if (!v.ty.isInt()) return error.TypeMismatch;
    if (v.ty.bits == 0 or v.ty.bits > 128) return error.UnsupportedType;
    const width = v.ty.bits;

    const lhs = try getResult(results, v.operands[0]);
    const rhs = try getResult(results, v.operands[1]);
    if (lhs.poison or rhs.poison) return poisonResult(v.ty);

    const a = maskToBits(lhs.bits, width);
    const b = maskToBits(rhs.bits, width);
    const raw: u128 = switch (v.op) {
        .add => a +% b,
        .sub => a -% b,
        .mul => a *% b,
        .and_ => a & b,
        .or_ => a | b,
        .xor => a ^ b,
        else => return error.InvalidOperand,
    };
    const res = maskToBits(raw, width);

    switch (v.op) {
        .add => {
            if (v.flags.nuw and res < a) return poisonResult(v.ty);
            if (v.flags.nsw and signedAddOverflow(a, b, res, width)) return poisonResult(v.ty);
        },
        .sub => {
            if (v.flags.nuw and a < b) return poisonResult(v.ty);
            if (v.flags.nsw and signedSubOverflow(a, b, res, width)) return poisonResult(v.ty);
        },
        .mul => {
            if (v.flags.nuw and unsignedMulOverflow(a, b, width)) return poisonResult(v.ty);
            if (v.flags.nsw and signedMulOverflow(a, b, width)) return poisonResult(v.ty);
        },
        else => {},
    }

    return makeResult(v.ty, res, false);
}

pub fn evalIntUnary(results: []?Result, v: *ir.Value) Error!Result {
    if (!v.ty.isInt()) return error.TypeMismatch;
    const width = v.ty.bits;
    if (width != 8 and width != 16 and width != 32 and width != 64) return error.UnsupportedType;

    const source = try getResult(results, v.operands[0]);
    if (source.poison) return poisonResult(v.ty);
    const raw: u64 = @truncate(maskToBits(source.bits, width));
    const mask: u64 = if (width == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(width)) - 1;
    var result: u64 = 0;
    switch (v.op) {
        .popcount => result = @popCount(raw),
        // NOTE: `raw` is zero above the width.
        .ctz => result = @min(@ctz(raw), width),
        .clz => result = @as(u64, @clz(raw)) - (64 - width),
        .byteswap => {
            const bytes: u16 = width / 8;
            var index: u16 = 0;
            while (index < bytes) : (index += 1) {
                const shift: u6 = @intCast(index * 8);
                const target_shift: u6 = @intCast((bytes - 1 - index) * 8);
                result |= ((raw >> shift) & 0xFF) << target_shift;
            }
        },
        else => return error.InvalidOperand,
    }
    return makeResult(v.ty, result & mask, false);
}

pub fn evalIntDiv(results: []?Result, v: *ir.Value) Error!Result {
    if (!v.ty.isInt()) return error.TypeMismatch;
    if (v.ty.bits == 0 or v.ty.bits > 128) return error.UnsupportedType;
    const width = v.ty.bits;

    const lhs = try getResult(results, v.operands[0]);
    const rhs = try getResult(results, v.operands[1]);
    if (rhs.poison) return error.UndefinedBehavior;

    const a = maskToBits(lhs.bits, width);
    const b = maskToBits(rhs.bits, width);
    if (b == 0) return error.UndefinedBehavior;

    const signed = v.op == .sdiv or v.op == .srem;
    if (signed) {
        const sa = asSigned(a, width);
        const sb = asSigned(b, width);
        if (sb == -1 and sa == minSigned(width)) return error.UndefinedBehavior;
    }
    if (lhs.poison) return poisonResult(v.ty);

    if (signed) {
        const sa = asSigned(a, width);
        const sb = asSigned(b, width);
        if (v.op == .sdiv) {
            const quotient = @divTrunc(sa, sb);
            if (v.flags.exact and @rem(sa, sb) != 0) return poisonResult(v.ty);
            const raw: u128 = @bitCast(quotient);
            return makeResult(v.ty, raw, false);
        }
        const remainder = @rem(sa, sb);
        const raw: u128 = @bitCast(remainder);
        return makeResult(v.ty, raw, false);
    }

    if (v.op == .udiv) {
        if (v.flags.exact and a % b != 0) return poisonResult(v.ty);
        return makeResult(v.ty, a / b, false);
    }
    return makeResult(v.ty, a % b, false);
}

pub fn evalHighProduct(results: []?Result, v: *ir.Value) Error!Result {
    const lhs = results[v.operands[0].id] orelse return error.TypeMismatch;
    const rhs = results[v.operands[1].id] orelse return error.TypeMismatch;
    if (lhs.poison or rhs.poison) return poisonResult(v.ty);
    const product = @as(u128, @as(u64, @truncate(lhs.bits))) * @as(u64, @truncate(rhs.bits));
    return makeResult(v.ty, product >> 64, false);
}

pub fn evalIntShift(results: []?Result, v: *ir.Value) Error!Result {
    if (!v.ty.isInt()) return error.TypeMismatch;
    if (v.ty.bits == 0 or v.ty.bits > 128) return error.UnsupportedType;
    const width = v.ty.bits;

    const lhs = try getResult(results, v.operands[0]);
    const rhs = try getResult(results, v.operands[1]);
    if (lhs.poison or rhs.poison) return poisonResult(v.ty);

    const a = maskToBits(lhs.bits, width);
    const shift_bits = maskToBits(rhs.bits, width);
    if (shift_bits >= width) return poisonResult(v.ty);
    const shift: u7 = @intCast(shift_bits);

    switch (v.op) {
        .shl => {
            const wide: u256 = @as(u256, a) << @intCast(shift);
            const res = maskToBits(@truncate(wide), width);
            if (v.flags.nuw and (res >> shift) != a) return poisonResult(v.ty);
            if (v.flags.nsw and (asSigned(res, width) >> shift) != asSigned(a, width)) {
                return poisonResult(v.ty);
            }
            return makeResult(v.ty, res, false);
        },
        .lshr => {
            if (v.flags.exact and (a & lowMask(shift)) != 0) return poisonResult(v.ty);
            return makeResult(v.ty, a >> shift, false);
        },
        .ashr => {
            if (v.flags.exact and (a & lowMask(shift)) != 0) return poisonResult(v.ty);
            const signed = asSigned(a, width);
            const shifted: i128 = signed >> shift;
            const raw: u128 = @bitCast(shifted);
            return makeResult(v.ty, raw, false);
        },
        else => return error.InvalidOperand,
    }
}

pub fn evalFloatBinary(results: []?Result, v: *ir.Value) Error!Result {
    if (v.ty.isBf16()) return evalBf16Binary(results, v);
    const width = try floatWidth(v.ty);
    const lhs = try getResult(results, v.operands[0]);
    const rhs = try getResult(results, v.operands[1]);
    if (lhs.poison or rhs.poison) return poisonResult(v.ty);

    const raw = switch (width) {
        16 => try doFloatBinary(f16, u16, v.op, lhs.bits, rhs.bits),
        32 => try doFloatBinary(f32, u32, v.op, lhs.bits, rhs.bits),
        64 => try doFloatBinary(f64, u64, v.op, lhs.bits, rhs.bits),
        else => return error.UnsupportedType,
    };
    return makeResult(v.ty, raw, false);
}

fn evalBf16Binary(results: []?Result, v: *ir.Value) Error!Result {
    const lhs = try getResult(results, v.operands[0]);
    const rhs = try getResult(results, v.operands[1]);
    if (lhs.poison or rhs.poison) return poisonResult(v.ty);

    const a: f32 = @bitCast(types.bf16ToF32Bits(@truncate(lhs.bits)));
    const b: f32 = @bitCast(types.bf16ToF32Bits(@truncate(rhs.bits)));
    const result: f32 = switch (v.op) {
        .fadd => a + b,
        .fsub => a - b,
        .fmul => a * b,
        .fdiv => a / b,
        else => return error.InvalidOperand,
    };
    return makeResult(v.ty, types.f32ToBf16Bits(@bitCast(result)), false);
}

fn doFloatBinary(
    comptime T: type,
    comptime U: type,
    op: ir.Op,
    a_bits: u128,
    b_bits: u128,
) Error!u128 {
    const a: T = @bitCast(@as(U, @truncate(a_bits)));
    const b: T = @bitCast(@as(U, @truncate(b_bits)));
    const result: T = switch (op) {
        .fadd => a + b,
        .fsub => a - b,
        .fmul => a * b,
        .fdiv => a / b,
        else => return error.InvalidOperand,
    };
    return @as(U, @bitCast(result));
}

pub fn evalFloatUnary(results: []?Result, v: *ir.Value) Error!Result {
    const width = try floatWidth(v.ty);
    const x = try getResult(results, v.operands[0]);
    if (x.poison) return poisonResult(v.ty);

    const sign_mask: u128 = switch (width) {
        16 => @as(u128, 1) << 15,
        32 => @as(u128, 1) << 31,
        64 => @as(u128, 1) << 63,
        else => return error.UnsupportedType,
    };
    const raw = switch (v.op) {
        .fneg => x.bits ^ sign_mask,
        .fabs => x.bits & ~sign_mask,
        else => return error.InvalidOperand,
    };
    return makeResult(v.ty, raw, false);
}

pub fn evalIcmp(results: []?Result, v: *ir.Value) Error!Result {
    const lhs = try getResult(results, v.operands[0]);
    const rhs = try getResult(results, v.operands[1]);
    if (lhs.poison or rhs.poison) return poisonResult(v.ty);

    const op_ty = v.operands[0].ty;
    if (!op_ty.eql(v.operands[1].ty)) return error.TypeMismatch;

    const width: u16 = if (op_ty.isPointer()) 64 else blk: {
        if (!op_ty.isInt()) return error.TypeMismatch;
        if (op_ty.bits == 0 or op_ty.bits > 128) return error.UnsupportedType;
        break :blk op_ty.bits;
    };

    const pred = switch (v.extra) {
        .cmp => |p| p,
        else => return error.InvalidOperand,
    };
    const a = maskToBits(lhs.bits, width);
    const b = maskToBits(rhs.bits, width);
    const result = switch (pred) {
        .eq => a == b,
        .ne => a != b,
        .ult => a < b,
        .ule => a <= b,
        .ugt => a > b,
        .uge => a >= b,
        .slt => asSigned(a, width) < asSigned(b, width),
        .sle => asSigned(a, width) <= asSigned(b, width),
        .sgt => asSigned(a, width) > asSigned(b, width),
        .sge => asSigned(a, width) >= asSigned(b, width),
        else => return error.InvalidPredicate,
    };
    return makeResult(v.ty, if (result) 1 else 0, false);
}

pub fn evalFcmp(results: []?Result, v: *ir.Value) Error!Result {
    const lhs = try getResult(results, v.operands[0]);
    const rhs = try getResult(results, v.operands[1]);
    if (lhs.poison or rhs.poison) return poisonResult(v.ty);

    const a = try f64FromBits(lhs.bits, v.operands[0].ty);
    const b = try f64FromBits(rhs.bits, v.operands[1].ty);
    const ordered = !std.math.isNan(a) and !std.math.isNan(b);
    const pred = switch (v.extra) {
        .cmp => |p| p,
        else => return error.InvalidOperand,
    };
    const result = switch (pred) {
        .oeq => ordered and a == b,
        .one => ordered and a != b,
        .olt => ordered and a < b,
        .ole => ordered and a <= b,
        .ogt => ordered and a > b,
        .oge => ordered and a >= b,
        .ord => ordered,
        .uno => !ordered,
        else => return error.InvalidPredicate,
    };
    return makeResult(v.ty, if (result) 1 else 0, false);
}

pub fn evalIntConv(results: []?Result, v: *ir.Value) Error!Result {
    const x = try getResult(results, v.operands[0]);
    if (x.poison) return poisonResult(v.ty);

    const from = v.operands[0].ty;
    const to = v.ty;
    if (!from.isInt() or !to.isInt()) return error.TypeMismatch;
    if (from.bits == 0 or from.bits > 128 or to.bits == 0 or to.bits > 128) {
        return error.UnsupportedType;
    }

    return switch (v.op) {
        .sext => makeResult(to, @as(u128, @bitCast(asSigned(x.bits, from.bits))), false),
        .zext => makeResult(to, maskToBits(x.bits, from.bits), false),
        .trunc => makeResult(to, x.bits, false),
        else => error.InvalidOperand,
    };
}

pub fn evalBitcast(results: []?Result, v: *ir.Value) Error!Result {
    const x = try getResult(results, v.operands[0]);
    if (x.poison) return poisonResult(v.ty);

    const bits = v.ty.totalBits();
    if (bits == 0 or bits > 128) return error.UnsupportedType;
    if (x.ty.totalBits() != bits) return error.TypeMismatch;
    return makeResult(v.ty, x.bits, false);
}

pub fn evalIntToFloat(alloc: std.mem.Allocator, results: []?Result, v: *ir.Value) Error!Result {
    const x = try getResult(results, v.operands[0]);
    if (x.poison) return poisonResult(v.ty);

    const from = v.operands[0].ty;
    if (!from.isInt()) return error.TypeMismatch;
    if (from.bits == 0 or from.bits > types.max_int_bits) return error.UnsupportedType;
    _ = try floatWidth(v.ty);

    if (from.bits > 128) {
        const limbs = x.wide orelse return error.InvalidOperand;
        const raw = try wide_float.intToFloatRaw(alloc, from, limbs, v.op == .sitofp, v.ty);
        return makeResult(v.ty, raw, false);
    }
    const raw = if (v.op == .sitofp)
        try signedToFloatRaw(asSigned(x.bits, from.bits), v.ty)
    else
        try unsignedToFloatRaw(maskToBits(x.bits, from.bits), v.ty);
    return makeResult(v.ty, raw, false);
}

fn signedToFloatRaw(value: i128, to: *const Type) Error!u128 {
    if (to.isBf16()) {
        const result: f32 = @floatFromInt(value);
        return types.f32ToBf16Bits(@bitCast(result));
    }
    return switch (to.bits) {
        16 => blk: {
            const result: f16 = @floatFromInt(value);
            break :blk @as(u16, @bitCast(result));
        },
        32 => blk: {
            const result: f32 = @floatFromInt(value);
            break :blk @as(u32, @bitCast(result));
        },
        64 => blk: {
            const result: f64 = @floatFromInt(value);
            break :blk @as(u64, @bitCast(result));
        },
        else => error.UnsupportedType,
    };
}

fn unsignedToFloatRaw(value: u128, to: *const Type) Error!u128 {
    if (to.isBf16()) {
        const result: f32 = @floatFromInt(value);
        return types.f32ToBf16Bits(@bitCast(result));
    }
    return switch (to.bits) {
        16 => blk: {
            const result: f16 = @floatFromInt(value);
            break :blk @as(u16, @bitCast(result));
        },
        32 => blk: {
            const result: f32 = @floatFromInt(value);
            break :blk @as(u32, @bitCast(result));
        },
        64 => blk: {
            const result: f64 = @floatFromInt(value);
            break :blk @as(u64, @bitCast(result));
        },
        else => error.UnsupportedType,
    };
}

pub fn evalFloatToInt(alloc: std.mem.Allocator, results: []?Result, v: *ir.Value) Error!Result {
    const x = try getResult(results, v.operands[0]);
    if (x.poison) return poisonResult(v.ty);

    const from = v.operands[0].ty;
    if (!from.isFloat()) return error.TypeMismatch;
    if (!v.ty.isInt()) return error.TypeMismatch;
    if (v.ty.bits == 0 or v.ty.bits > types.max_int_bits) return error.UnsupportedType;

    if (v.ty.bits > 128) {
        const value = try f64FromBits(x.bits, from);
        const limbs = try wide_float.floatToIntLimbs(alloc, v.ty.bits, value, v.op == .fptosi);
        return .{ .ty = v.ty, .bits = 0, .wide = limbs, .poison = false };
    }
    const raw = try floatToIntRaw(x.bits, from, v.ty.bits, v.op == .fptosi);
    return makeResult(v.ty, raw, false);
}

fn floatToIntRaw(bits: u128, from: *const Type, to_width: u16, signed: bool) Error!u128 {
    const value = try f64FromBits(bits, from);
    if (std.math.isNan(value) or std.math.isInf(value)) return error.UndefinedBehavior;

    const truncated = @trunc(value);
    const lower: f64 = if (signed)
        -std.math.ldexp(@as(f64, 1.0), @intCast(to_width - 1))
    else
        0.0;
    const upper: f64 = if (signed)
        std.math.ldexp(@as(f64, 1.0), @intCast(to_width - 1))
    else
        std.math.ldexp(@as(f64, 1.0), @intCast(to_width));
    if (truncated < lower or truncated >= upper) return error.UndefinedBehavior;

    const clean: f64 = if (truncated == 0.0) 0.0 else truncated;
    if (signed) {
        const value_int: i128 = @intFromFloat(clean);
        const raw: u128 = @bitCast(value_int);
        return maskToBits(raw, to_width);
    }
    const value_uint: u128 = @intFromFloat(clean);
    return maskToBits(value_uint, to_width);
}

pub fn evalFloatConv(results: []?Result, v: *ir.Value) Error!Result {
    const x = try getResult(results, v.operands[0]);
    if (x.poison) return poisonResult(v.ty);

    const from = v.operands[0].ty;
    const to = v.ty;
    if (!from.isFloat() or !to.isFloat()) return error.TypeMismatch;
    const raw = try floatCastRaw(x.bits, from, to);
    return makeResult(to, raw, false);
}

fn floatCastRaw(bits: u128, from: *const Type, to: *const Type) Error!u128 {
    if (from.isBf16()) {
        const value: f32 = @bitCast(types.bf16ToF32Bits(@truncate(bits)));
        return try castFloatValue(value, to);
    }
    const from_width = try floatWidth(from);
    _ = try floatWidth(to);
    return switch (from_width) {
        16 => blk: {
            const value: f16 = @bitCast(@as(u16, @truncate(bits)));
            break :blk try castFloatValue(value, to);
        },
        32 => blk: {
            const value: f32 = @bitCast(@as(u32, @truncate(bits)));
            break :blk try castFloatValue(value, to);
        },
        64 => blk: {
            const value: f64 = @bitCast(@as(u64, @truncate(bits)));
            break :blk try castFloatValue(value, to);
        },
        else => error.UnsupportedType,
    };
}

fn castFloatValue(value: anytype, to: *const Type) Error!u128 {
    if (to.isBf16()) {
        const result: f32 = @floatCast(value);
        return types.f32ToBf16Bits(@bitCast(result));
    }
    return switch (to.bits) {
        16 => blk: {
            const result: f16 = @floatCast(value);
            break :blk @as(u16, @bitCast(result));
        },
        32 => blk: {
            const result: f32 = @floatCast(value);
            break :blk @as(u32, @bitCast(result));
        },
        64 => blk: {
            const result: f64 = @floatCast(value);
            break :blk @as(u64, @bitCast(result));
        },
        else => error.UnsupportedType,
    };
}

pub fn evalSelect(results: []?Result, v: *ir.Value) Error!Result {
    const cond = try getResult(results, v.operands[0]);
    if (cond.poison) return poisonResult(v.ty);

    const arm = if ((cond.bits & 1) != 0) v.operands[1] else v.operands[2];
    const chosen = try getResult(results, arm);
    return makeResult(v.ty, chosen.bits, chosen.poison);
}

pub fn evalFreeze(results: []?Result, v: *ir.Value) Error!Result {
    const x = try getResult(results, v.operands[0]);
    if (x.poison) return makeResult(v.ty, 0, false);
    return makeResult(v.ty, x.bits, false);
}

fn floatWidth(ty: *const Type) Error!u16 {
    if (!ty.isFloat()) return error.TypeMismatch;
    if (ty.isBf16()) {
        if (ty.bits != 16) return error.UnsupportedType;
        return 16;
    }
    return switch (ty.bits) {
        16, 32, 64 => ty.bits,
        else => error.UnsupportedType,
    };
}

fn f64FromBits(bits: u128, ty: *const Type) Error!f64 {
    if (ty.isBf16()) {
        const value: f32 = @bitCast(types.bf16ToF32Bits(@truncate(bits)));
        return @floatCast(value);
    }
    const width = try floatWidth(ty);
    return switch (width) {
        16 => blk: {
            const value: f16 = @bitCast(@as(u16, @truncate(bits)));
            break :blk @floatCast(value);
        },
        32 => blk: {
            const value: f32 = @bitCast(@as(u32, @truncate(bits)));
            break :blk @floatCast(value);
        },
        64 => blk: {
            const value: f64 = @bitCast(@as(u64, @truncate(bits)));
            break :blk value;
        },
        else => error.UnsupportedType,
    };
}

pub fn makeResult(ty: *const Type, bits: u128, poison: bool) Result {
    if (poison) return .{ .ty = ty, .bits = 0, .wide = null, .poison = true };
    return .{ .ty = ty, .bits = maskForType(ty, bits), .wide = null, .poison = false };
}

pub fn poisonResult(ty: *const Type) Result {
    return .{ .ty = ty, .bits = 0, .wide = null, .poison = true };
}

pub fn maskForType(ty: *const Type, bits: u128) u128 {
    return switch (ty.kind) {
        .void => 0,
        .int => maskToBits(bits, ty.bits),
        .float, .bf16, .x87 => maskToBits(bits, ty.bits),
        .ptr, .ref => maskToBits(bits, 64),
        .vector => maskToBits(bits, ty.totalBits()),
        .tuple => 0,
    };
}

pub fn maskToBits(bits: u128, width: u32) u128 {
    if (width == 0) return 0;
    if (width >= 128) return bits;
    const shift: u7 = @intCast(width);
    return bits & ((@as(u128, 1) << shift) - 1);
}

fn lowMask(count: u7) u128 {
    if (count == 0) return 0;
    return (@as(u128, 1) << count) - 1;
}

pub fn asSigned(bits: u128, width: u16) i128 {
    const masked = maskToBits(bits, width);
    if (width >= 128) return @bitCast(masked);
    if (width == 0) return 0;
    const sign_bit = @as(u128, 1) << @intCast(width - 1);
    if ((masked & sign_bit) == 0) return @intCast(masked);
    const extended = masked | ~maskToBits(std.math.maxInt(u128), width);
    return @bitCast(extended);
}

pub fn minSigned(width: u16) i128 {
    if (width >= 128) return std.math.minInt(i128);
    if (width == 0) return 0;
    return -(@as(i128, 1) << @intCast(width - 1));
}

pub fn signedAddOverflow(a: u128, b: u128, res: u128, width: u16) bool {
    const sign_bit = @as(u128, 1) << @intCast(width - 1);
    const sa = (a & sign_bit) != 0;
    const sb = (b & sign_bit) != 0;
    const sr = (res & sign_bit) != 0;
    return sa == sb and sr != sa;
}

pub fn signedSubOverflow(a: u128, b: u128, res: u128, width: u16) bool {
    const sign_bit = @as(u128, 1) << @intCast(width - 1);
    const sa = (a & sign_bit) != 0;
    const sb = (b & sign_bit) != 0;
    const sr = (res & sign_bit) != 0;
    return sa != sb and sr != sa;
}

pub fn unsignedMulOverflow(a: u128, b: u128, width: u16) bool {
    const product: u256 = @as(u256, a) * @as(u256, b);
    const limit: u256 = @as(u256, 1) << @intCast(width);
    return product >= limit;
}

pub fn signedMulOverflow(a: u128, b: u128, width: u16) bool {
    const sa: i256 = asSigned(a, width);
    const sb: i256 = asSigned(b, width);
    const product = sa * sb;
    const limit: i256 = @as(i256, 1) << @intCast(width - 1);
    return product < -limit or product > limit - 1;
}
