const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const builder_mod = @import("../../ir/builder.zig");
const parser = @import("parser.zig");
const syntax = @import("syntax.zig");

const Type = types.Type;
const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;
const Module = ir.Module;

pub const Error = error{
    DuplicateFunction,
    DuplicateGlobal,
    DuplicateBlock,
    DuplicateValue,
    UndefinedValue,
    UndefinedBlock,
    UndefinedFunction,
    TypeMismatch,
    InvalidType,
    InvalidNumber,
    InvalidAlignment,
    InvalidData,
    InvalidEscape,
    EmptyData,
    DataTooLarge,
    InvalidReturn,
    InvalidCall,
    ArgumentCountMismatch,
    InvalidEdge,
    InvalidPhiPlacement,
    DuplicatePhiPredecessor,
    MissingPhiIncoming,
    MissingTerminator,
    MissingBlock,
    BlockTerminated,
    UnsupportedInstruction,
    UnsupportedAggregateType,
    UnsupportedDataRelocation,
    OutOfMemory,
} || builder_mod.BuildError;

pub const Env = struct {
    func: *Function,
    b: *builder_mod.FunctionBuilder,
    temp: std.mem.Allocator,
    locals: *std.StringHashMap(*Value),
    blocks: *std.StringHashMap(*Block),

    pub fn appendRaw(
        self: *Env,
        block: *Block,
        op: ir.Op,
        ty: *const Type,
        operands: []const *Value,
        extra: ir.Extra,
    ) Error!*Value {
        const value = try self.func.newValue(op, ty, operands, .{}, extra);
        try insertValue(self.func, block, value);
        return value;
    }

    pub fn newIntConst(self: *Env, block: *Block, ty: *const Type, value: i128) Error!*Value {
        const bytes = try ir.intConstFromI128(self.func.module.ctx.alloc, ty, value);
        return try self.appendRaw(block, .const_int, ty, &.{}, .{ .int_const = bytes });
    }

    pub fn newFloatConst(self: *Env, block: *Block, ty: *const Type, bits: u64) Error!*Value {
        return try self.appendRaw(block, .const_float, ty, &.{}, .{ .float_const = bits });
    }

    pub fn defineLocal(self: *Env, name: []const u8, value: *Value) Error!void {
        if (self.locals.contains(name)) return error.DuplicateValue;
        try self.locals.put(name, value);
    }

    pub fn resolveOperand(
        self: *Env,
        block: *Block,
        operand: parser.Operand,
        expected: *const Type,
    ) Error!*Value {
        const ctx = self.func.module.ctx;

        switch (operand) {
            .local => |name| {
                const value = self.locals.get(name) orelse return error.UndefinedValue;
                return try self.coerceValue(block, value, expected);
            },
            .global => |name| {
                const global = try getOrCreateGlobal(self.func.module, name);
                const ptr_ty = try ctx.typePtr(0);
                const address = try self.appendRaw(block, .global_addr, ptr_ty, &.{}, .{ .global = global });

                if (expected.isPtr()) {
                    if (expected.eql(ptr_ty)) return address;
                    return try self.appendRaw(block, .bitcast, expected, &.{address}, .none);
                }
                if (!expected.isInt()) return error.TypeMismatch;

                if (expected.bits == 64) {
                    return try self.appendRaw(block, .bitcast, expected, &.{address}, .none);
                }
                if (expected.bits < 64) {
                    const i64_ty = try ctx.typeInt(64);
                    const wide = try self.appendRaw(block, .bitcast, i64_ty, &.{address}, .none);
                    return try self.appendRaw(block, .trunc, expected, &.{wide}, .none);
                }
                return error.TypeMismatch;
            },
            .int => |value| {
                if (expected.isInt()) {
                    return try self.newIntConst(block, expected, value);
                }
                if (expected.isFloat()) {
                    const raw: u128 = @bitCast(value);
                    const bits: u64 = @truncate(raw);
                    return try self.newFloatConst(block, expected, bits);
                }
                return error.TypeMismatch;
            },
            .float => |text| {
                if (!expected.isFloat()) return error.TypeMismatch;
                const bits = try syntax.parseFloatBits(expected, text);
                return try self.newFloatConst(block, expected, bits);
            },
        }
    }

    pub fn coerceValue(self: *Env, block: *Block, value: *Value, expected: *const Type) Error!*Value {
        if (value.ty.eql(expected)) return value;
        if (value.ty.isInt() and expected.isInt() and expected.bits < value.ty.bits) {
            return try self.appendRaw(block, .trunc, expected, &.{value}, .none);
        }
        return error.TypeMismatch;
    }

    pub fn resolveAddress(self: *Env, block: *Block, operand: parser.Operand) Error!*Value {
        const ctx = self.func.module.ctx;
        if (operand == .global) {
            const global = try getOrCreateGlobal(self.func.module, operand.global);
            const ptr_ty = try ctx.typePtr(0);
            return try self.appendRaw(block, .global_addr, ptr_ty, &.{}, .{ .global = global });
        }

        const i64_ty = try ctx.typeInt(64);
        const address = try self.resolveOperand(block, operand, i64_ty);
        const ptr_ty = try ctx.typePtr(0);
        return try self.appendRaw(block, .bitcast, ptr_ty, &.{address}, .none);
    }

    pub fn resolveShiftCount(
        self: *Env,
        block: *Block,
        operand: parser.Operand,
        expected: *const Type,
    ) Error!*Value {
        if (operand == .local and expected.isInt()) {
            const value = self.locals.get(operand.local) orelse return error.UndefinedValue;
            if (value.ty.isInt() and !value.ty.eql(expected)) {
                if (value.ty.bits < expected.bits) {
                    return try self.appendRaw(block, .zext, expected, &.{value}, .none);
                }
                if (value.ty.bits > expected.bits) {
                    return try self.appendRaw(block, .trunc, expected, &.{value}, .none);
                }
            }
        }
        return try self.resolveOperand(block, operand, expected);
    }

    pub fn resolveCondition(self: *Env, block: *Block, operand: parser.Operand) Error!*Value {
        const ctx = self.func.module.ctx;

        switch (operand) {
            .local => |name| {
                const value = self.locals.get(name) orelse return error.UndefinedValue;
                if (!value.ty.isInt()) return error.TypeMismatch;
                if (value.ty.bits == 1) return value;
                const zero = try self.newIntConst(block, value.ty, 0);
                return try self.b.icmp(.ne, value, zero);
            },
            .global => {
                const i64_ty = try ctx.typeInt(64);
                const value = try self.resolveOperand(block, operand, i64_ty);
                const zero = try self.newIntConst(block, i64_ty, 0);
                return try self.b.icmp(.ne, value, zero);
            },
            .int => {
                const i32_ty = try ctx.typeInt(32);
                const value = try self.resolveOperand(block, operand, i32_ty);
                const zero = try self.newIntConst(block, i32_ty, 0);
                return try self.b.icmp(.ne, value, zero);
            },
            .float => return error.TypeMismatch,
        }
    }
};

fn insertValue(func: *Function, block: *Block, value: *Value) Error!void {
    if (block.last) |last| {
        if (last.isTerminator()) {
            value.block = block;
            value.prev = last.prev;
            value.next = last;
            if (last.prev) |previous| {
                previous.next = value;
            } else {
                block.first = value;
            }
            last.prev = value;
            return;
        }
    }
    try func.appendInst(block, value);
}

fn getOrCreateGlobal(module: *Module, name: []const u8) Error!*ir.Global {
    if (module.global_map.get(name)) |global| return global;
    const i8_ty = try module.ctx.typeInt(8);
    return try module.createGlobal(name, i8_ty, true);
}
