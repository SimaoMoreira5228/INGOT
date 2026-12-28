const std = @import("std");
const ir = @import("mod.zig");
const types = @import("types.zig");
const vector_op = @import("vector_op.zig");

const Type = types.Type;
const Value = ir.Value;

pub fn validateFixedVector(ty: *const Type) !void {
    if (!ty.isVector()) return error.TypeMismatch;
    if (ty.scalable) return error.InvalidVector;
    if (ty.lanes == 0 or ty.elem == null) return error.InvalidVector;
}

pub fn intBinary(v: *const Value) !void {
    if (v.operands.len != 2) return error.InvalidOperandCount;
    if (v.ty.isVector()) {
        try validateFixedVector(v.ty);
        if (!v.ty.elem.?.isInt()) return error.TypeMismatch;
    } else if (!v.ty.isInt()) {
        return error.TypeMismatch;
    }
    if (!v.operands[0].ty.eql(v.ty) or !v.operands[1].ty.eql(v.ty)) return error.TypeMismatch;
}

pub fn floatBinary(v: *const Value) !void {
    if (v.operands.len != 2) return error.InvalidOperandCount;
    if (v.ty.isVector()) {
        try validateFixedVector(v.ty);
        if (!v.ty.elem.?.isFloat()) return error.TypeMismatch;
    } else if (!v.ty.isFloat() and !v.ty.isX87()) {
        return error.TypeMismatch;
    }
    if (!v.operands[0].ty.eql(v.ty) or !v.operands[1].ty.eql(v.ty)) return error.TypeMismatch;
}

pub fn floatUnary(v: *const Value) !void {
    if (v.operands.len != 1) return error.InvalidOperandCount;
    if (v.ty.isVector()) {
        try validateFixedVector(v.ty);
        if (!v.ty.elem.?.isFloat()) return error.TypeMismatch;
    } else if (!v.ty.isFloat() and !v.ty.isX87()) {
        return error.TypeMismatch;
    }
    if (!v.operands[0].ty.eql(v.ty)) return error.TypeMismatch;
}

pub fn extractVector(v: *const Value, source_ty: *const Type) !void {
    try validateFixedVector(source_ty);
    const index = switch (v.extra) {
        .extract_index => |lane| lane,
        else => return error.InvalidExtra,
    };
    if (index >= source_ty.lanes) return error.InvalidOperand;
    if (!v.ty.eql(source_ty.elem.?)) return error.TypeMismatch;
}

pub fn splat(v: *const Value) !void {
    if (v.operands.len != 1) return error.InvalidOperandCount;
    try validateFixedVector(v.ty);
    const elem_ty = v.ty.elem.?;
    if (!elem_ty.isInt() and !elem_ty.isFloat() and !elem_ty.isPointer()) return error.TypeMismatch;
    if (!v.operands[0].ty.eql(elem_ty)) return error.TypeMismatch;
}

pub fn insert(v: *const Value) !void {
    if (v.operands.len != 2) return error.InvalidOperandCount;
    try validateFixedVector(v.ty);
    const lane = switch (v.extra) {
        .insert_lane => |index| index,
        else => return error.InvalidExtra,
    };
    const elem_ty = v.ty.elem.?;
    if (!elem_ty.isInt() and !elem_ty.isFloat() and !elem_ty.isPointer()) return error.TypeMismatch;
    if (lane >= v.ty.lanes) return error.InvalidOperand;
    if (!v.operands[0].ty.eql(v.ty) or !v.operands[1].ty.eql(elem_ty)) return error.TypeMismatch;
}

pub fn shuffle(v: *const Value) !void {
    if (v.operands.len != 2) return error.InvalidOperandCount;
    try validateFixedVector(v.ty);
    const mask = switch (v.extra) {
        .shuffle => |indices| indices,
        else => return error.InvalidExtra,
    };
    const lhs_ty = v.operands[0].ty;
    if (!lhs_ty.isVector()) return error.TypeMismatch;
    try validateFixedVector(lhs_ty);
    if (!lhs_ty.eql(v.operands[1].ty)) return error.TypeMismatch;
    if (!v.ty.elem.?.eql(lhs_ty.elem.?)) return error.TypeMismatch;
    if (lhs_ty.lanes > std.math.maxInt(u32) / 2) return error.InvalidVector;
    const source_lanes = @as(u64, lhs_ty.lanes) * 2;
    if (mask.len != v.ty.lanes) return error.InvalidOperand;
    for (mask) |lane| {
        if (lane >= source_lanes) return error.InvalidOperand;
    }
}

pub fn operation(v: *const Value) !void {
    const info = switch (v.extra) {
        .vector => |extra| extra,
        else => return error.InvalidExtra,
    };
    if (v.operands.len != info.op.operandCount()) return error.InvalidOperandCount;
    const second = if (v.operands.len == 2) v.operands[1].ty else null;
    try vector_op.verify(info.op, info.imm, v.ty, v.operands[0].ty, second);
}

pub fn icmpVector(v: *const Value) !void {
    try validateFixedVector(v.ty);
    if (!v.ty.elem.?.isInt() or v.ty.elem.?.bits != 1) return error.TypeMismatch;
    const operand_ty = v.operands[0].ty;
    if (!operand_ty.isVector()) return error.TypeMismatch;
    try validateFixedVector(operand_ty);
    if (!operand_ty.elem.?.isInt() and !operand_ty.elem.?.isPointer()) return error.TypeMismatch;
    if (operand_ty.lanes != v.ty.lanes) return error.TypeMismatch;
}

pub fn fcmpVector(v: *const Value) !void {
    try validateFixedVector(v.ty);
    if (!v.ty.elem.?.isInt() or v.ty.elem.?.bits != 1) return error.TypeMismatch;
    const operand_ty = v.operands[0].ty;
    if (!operand_ty.isVector()) return error.TypeMismatch;
    try validateFixedVector(operand_ty);
    if (!operand_ty.elem.?.isFloat()) return error.TypeMismatch;
    if (operand_ty.lanes != v.ty.lanes) return error.TypeMismatch;
}

pub fn select(v: *const Value) !void {
    if (v.operands.len != 3) return error.InvalidOperandCount;
    if (v.ty.isTuple()) return error.TypeMismatch;
    if (!v.operands[1].ty.eql(v.ty) or !v.operands[2].ty.eql(v.ty)) return error.TypeMismatch;
    if (v.ty.isVector()) try validateFixedVector(v.ty);
    const cond = v.operands[0];
    if (cond.ty.isVector()) {
        try validateFixedVector(cond.ty);
        if (!cond.ty.elem.?.isInt() or cond.ty.elem.?.bits != 1) return error.TypeMismatch;
        if (!v.ty.isVector()) return error.TypeMismatch;
        if (cond.ty.lanes != v.ty.lanes) return error.TypeMismatch;
    } else if (!cond.ty.isInt() or cond.ty.bits != 1) {
        return error.TypeMismatch;
    }
}

pub fn freeze(v: *const Value) !void {
    if (v.operands.len != 1) return error.InvalidOperandCount;
    if (v.ty.isTuple()) return error.TypeMismatch;
    if (v.ty.isVector()) try validateFixedVector(v.ty);
    if (!v.operands[0].ty.eql(v.ty)) return error.TypeMismatch;
}
