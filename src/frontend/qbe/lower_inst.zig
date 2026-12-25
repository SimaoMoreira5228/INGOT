const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const parser = @import("parser.zig");
const syntax = @import("syntax.zig");
const support = @import("lower_support.zig");

const Type = types.Type;
const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;
const Error = support.Error;
const Env = support.Env;

pub fn lowerInst(env: *Env, block: *Block, inst: parser.Inst) Error!void {
    const ctx = env.func.module.ctx;

    if (syntax.eq(inst.op, "call")) {
        const call_value = try lowerCall(env, block, inst);
        if (inst.result) |name| {
            try env.defineLocal(name, call_value);
        }
        return;
    }

    if (syntax.isStoreOp(inst.op)) {
        try lowerStore(env, block, inst);
        return;
    }

    if (syntax.eq(inst.op, "jmp")) {
        if (inst.targets.len != 1) return error.InvalidCall;
        const target = env.blocks.get(inst.targets[0]) orelse return error.UndefinedBlock;
        _ = try env.b.br(target);
        return;
    }

    if (syntax.eq(inst.op, "jnz")) {
        if (inst.targets.len != 2) return error.InvalidCall;
        const cond = try env.resolveCondition(block, inst.operands[0]);
        const then_block = env.blocks.get(inst.targets[0]) orelse return error.UndefinedBlock;
        const else_block = env.blocks.get(inst.targets[1]) orelse return error.UndefinedBlock;
        _ = try env.b.brif(cond, then_block, else_block);
        return;
    }

    if (syntax.eq(inst.op, "ret")) {
        if (env.func.ret_type.isVoid()) {
            if (inst.operands.len != 0) return error.InvalidReturn;
            _ = try env.b.ret(null);
            return;
        }
        if (inst.operands.len != 1) return error.InvalidReturn;
        const value = try env.resolveOperand(block, inst.operands[0], env.func.ret_type);
        _ = try env.b.ret(value);
        return;
    }

    if (syntax.eq(inst.op, "vastart")) {
        const list = try env.resolveAddress(block, inst.operands[0]);
        _ = try env.b.vaStart(list);
        return;
    }

    if (syntax.eq(inst.op, "hlt")) {
        _ = try env.b.unreachable_();
        return;
    }

    const result_name = inst.result orelse return error.UnsupportedInstruction;
    const res_ty = try syntax.mapType(ctx, inst.ty orelse return error.InvalidType);

    if (syntax.eq(inst.op, "vaarg")) {
        const list = try env.resolveAddress(block, inst.operands[0]);
        try env.defineLocal(result_name, try env.b.vaArg(res_ty, list));
        return;
    }

    if (syntax.eq(inst.op, "copy")) {
        const value = try env.resolveOperand(block, inst.operands[0], res_ty);
        try env.defineLocal(result_name, value);
        return;
    }

    if (syntax.eq(inst.op, "cast")) {
        const value = try lowerCast(env, block, inst, res_ty);
        try env.defineLocal(result_name, value);
        return;
    }

    if (syntax.eq(inst.op, "neg")) {
        const operand = try env.resolveOperand(block, inst.operands[0], res_ty);
        const value = if (res_ty.isFloat())
            try env.b.unary(.fneg, operand, .{})
        else blk: {
            const zero = try env.newIntConst(block, res_ty, 0);
            break :blk try env.b.binary(.sub, zero, operand, .{});
        };
        try env.defineLocal(result_name, value);
        return;
    }

    if (syntax.parseComparison(inst.op)) |cmp| {
        const cmp_ty = try syntax.mapType(ctx, cmp.operand_ty);
        const lhs = try env.resolveOperand(block, inst.operands[0], cmp_ty);
        const rhs = try env.resolveOperand(block, inst.operands[1], cmp_ty);
        const cond = if (cmp.is_float)
            try env.b.fcmp(cmp.pred, lhs, rhs)
        else
            try env.b.icmp(cmp.pred, lhs, rhs);

        if (!res_ty.isInt()) return error.TypeMismatch;
        const value = if (res_ty.bits == 1)
            cond
        else
            try env.b.convert(.zext, cond, res_ty);
        try env.defineLocal(result_name, value);
        return;
    }

    if (isConversionOp(inst.op)) {
        const value = try lowerConversion(env, block, inst, res_ty);
        try env.defineLocal(result_name, value);
        return;
    }

    if (isLoadOp(inst.op)) {
        const value = try lowerLoad(env, block, inst, res_ty);
        try env.defineLocal(result_name, value);
        return;
    }

    if (syntax.eq(inst.op, "alloc4") or syntax.eq(inst.op, "alloc8") or syntax.eq(inst.op, "alloc16")) {
        const value = try lowerAlloc(env, block, inst, res_ty);
        try env.defineLocal(result_name, value);
        return;
    }

    if (syntax.isArithBinary(inst.op)) {
        const lhs = try env.resolveOperand(block, inst.operands[0], res_ty);
        const rhs = if (isShiftOp(inst.op))
            try env.resolveShiftCount(block, inst.operands[1], res_ty)
        else
            try env.resolveOperand(block, inst.operands[1], res_ty);
        const ir_op = try arithmeticOp(inst.op, res_ty);
        const value = try env.b.binary(ir_op, lhs, rhs, .{});
        try env.defineLocal(result_name, value);
        return;
    }

    return error.UnsupportedInstruction;
}

fn isShiftOp(op: []const u8) bool {
    return syntax.eq(op, "sar") or syntax.eq(op, "shr") or syntax.eq(op, "shl");
}

fn arithmeticOp(op: []const u8, res_ty: *const Type) Error!ir.Op {
    if (res_ty.isFloat()) {
        if (syntax.eq(op, "add")) return .fadd;
        if (syntax.eq(op, "sub")) return .fsub;
        if (syntax.eq(op, "mul")) return .fmul;
        if (syntax.eq(op, "div")) return .fdiv;
        return error.TypeMismatch;
    }
    if (!res_ty.isInt()) return error.TypeMismatch;

    if (syntax.eq(op, "add")) return .add;
    if (syntax.eq(op, "sub")) return .sub;
    if (syntax.eq(op, "mul")) return .mul;
    if (syntax.eq(op, "div")) return .sdiv;
    if (syntax.eq(op, "udiv")) return .udiv;
    if (syntax.eq(op, "rem")) return .srem;
    if (syntax.eq(op, "urem")) return .urem;
    if (syntax.eq(op, "and")) return .and_;
    if (syntax.eq(op, "or")) return .or_;
    if (syntax.eq(op, "xor")) return .xor;
    if (syntax.eq(op, "sar")) return .ashr;
    if (syntax.eq(op, "shr")) return .lshr;
    if (syntax.eq(op, "shl")) return .shl;
    return error.UnsupportedInstruction;
}

fn lowerCast(
    env: *Env,
    block: *Block,
    inst: parser.Inst,
    res_ty: *const Type,
) Error!*Value {
    const ctx = env.func.module.ctx;
    if (!res_ty.isInt() and !res_ty.isFloat()) return error.TypeMismatch;

    var source_ty: *const Type = undefined;
    if (res_ty.isInt() and res_ty.bits == 32) {
        source_ty = try ctx.typeFloat(32);
    } else if (res_ty.isInt() and res_ty.bits == 64) {
        source_ty = try ctx.typeFloat(64);
    } else if (res_ty.isFloat() and res_ty.bits == 32) {
        source_ty = try ctx.typeInt(32);
    } else if (res_ty.isFloat() and res_ty.bits == 64) {
        source_ty = try ctx.typeInt(64);
    } else {
        return error.TypeMismatch;
    }

    const value = try env.resolveOperand(block, inst.operands[0], source_ty);
    return try env.b.convert(.bitcast, value, res_ty);
}

fn isConversionOp(op: []const u8) bool {
    return syntax.eq(op, "extsw") or
        syntax.eq(op, "extuw") or
        syntax.eq(op, "extsh") or
        syntax.eq(op, "extuh") or
        syntax.eq(op, "extsb") or
        syntax.eq(op, "extub") or
        syntax.eq(op, "exts") or
        syntax.eq(op, "extu") or
        syntax.eq(op, "truncd") or
        syntax.eq(op, "stosi") or
        syntax.eq(op, "dtosi") or
        syntax.eq(op, "stoui") or
        syntax.eq(op, "dtoui") or
        syntax.eq(op, "swtof") or
        syntax.eq(op, "sltof") or
        syntax.eq(op, "uwtof") or
        syntax.eq(op, "ultof");
}

fn lowerConversion(
    env: *Env,
    block: *Block,
    inst: parser.Inst,
    res_ty: *const Type,
) Error!*Value {
    const ctx = env.func.module.ctx;
    const op = inst.op;
    const operand = inst.operands[0];

    if (syntax.eq(op, "extsw") or syntax.eq(op, "extuw")) {
        if (!res_ty.isInt() or res_ty.bits != 64) return error.TypeMismatch;
        const src_ty = try ctx.typeInt(32);
        const value = try env.resolveOperand(block, operand, src_ty);
        const conv: ir.Op = if (syntax.eq(op, "extsw")) .sext else .zext;
        return try env.b.convert(conv, value, res_ty);
    }

    if (syntax.eq(op, "extsh") or syntax.eq(op, "extuh") or
        syntax.eq(op, "extsb") or syntax.eq(op, "extub"))
    {
        if (!res_ty.isInt()) return error.TypeMismatch;
        const narrow_bits: u16 = if (syntax.eq(op, "extsh") or syntax.eq(op, "extuh")) 16 else 8;
        if (res_ty.bits <= narrow_bits) return error.TypeMismatch;

        const src_ty = try ctx.typeInt(32);
        const value = try env.resolveOperand(block, operand, src_ty);
        const narrow_ty = try ctx.typeInt(narrow_bits);
        const narrowed = try env.b.convert(.trunc, value, narrow_ty);
        const conv: ir.Op = if (syntax.eq(op, "extsh") or syntax.eq(op, "extsb")) .sext else .zext;
        return try env.b.convert(conv, narrowed, res_ty);
    }

    if (syntax.eq(op, "exts")) {
        if (res_ty.isFloat() and res_ty.bits == 64) {
            const src_ty = try ctx.typeFloat(32);
            const value = try env.resolveOperand(block, operand, src_ty);
            return try env.b.convert(.fpext, value, res_ty);
        }
        if (res_ty.isInt() and res_ty.bits == 64) {
            const src_ty = try ctx.typeInt(32);
            const value = try env.resolveOperand(block, operand, src_ty);
            return try env.b.convert(.sext, value, res_ty);
        }
        return error.TypeMismatch;
    }

    if (syntax.eq(op, "extu")) {
        if (!res_ty.isInt() or res_ty.bits != 64) return error.TypeMismatch;
        const src_ty = try ctx.typeInt(32);
        const value = try env.resolveOperand(block, operand, src_ty);
        return try env.b.convert(.zext, value, res_ty);
    }

    if (syntax.eq(op, "truncd")) {
        if (!res_ty.isFloat() or res_ty.bits != 32) return error.TypeMismatch;
        const src_ty = try ctx.typeFloat(64);
        const value = try env.resolveOperand(block, operand, src_ty);
        return try env.b.convert(.fptrunc, value, res_ty);
    }

    if (syntax.eq(op, "stosi") or syntax.eq(op, "stoui") or
        syntax.eq(op, "dtosi") or syntax.eq(op, "dtoui"))
    {
        if (!res_ty.isInt()) return error.TypeMismatch;
        const src_bits: u16 = if (syntax.eq(op, "stosi") or syntax.eq(op, "stoui")) 32 else 64;
        const src_ty = try ctx.typeFloat(src_bits);
        const value = try env.resolveOperand(block, operand, src_ty);
        const conv: ir.Op = if (syntax.eq(op, "stosi") or syntax.eq(op, "dtosi")) .fptosi else .fptoui;
        return try env.b.convert(conv, value, res_ty);
    }

    if (syntax.eq(op, "swtof") or syntax.eq(op, "uwtof") or
        syntax.eq(op, "sltof") or syntax.eq(op, "ultof"))
    {
        if (!res_ty.isFloat()) return error.TypeMismatch;
        const src_bits: u16 = if (syntax.eq(op, "swtof") or syntax.eq(op, "uwtof")) 32 else 64;
        const src_ty = try ctx.typeInt(src_bits);
        const value = try env.resolveOperand(block, operand, src_ty);
        const conv: ir.Op = if (syntax.eq(op, "swtof") or syntax.eq(op, "sltof")) .sitofp else .uitofp;
        return try env.b.convert(conv, value, res_ty);
    }

    return error.UnsupportedInstruction;
}

fn isLoadOp(op: []const u8) bool {
    return syntax.eq(op, "loadw") or
        syntax.eq(op, "loadl") or
        syntax.eq(op, "loads") or
        syntax.eq(op, "loadd") or
        syntax.eq(op, "loadsb") or
        syntax.eq(op, "loadub") or
        syntax.eq(op, "loadsh") or
        syntax.eq(op, "loaduh") or
        syntax.eq(op, "loadsw") or
        syntax.eq(op, "loaduw");
}

fn lowerLoad(
    env: *Env,
    block: *Block,
    inst: parser.Inst,
    res_ty: *const Type,
) Error!*Value {
    const ctx = env.func.module.ctx;
    const op = inst.op;
    const address = try env.resolveAddress(block, inst.operands[0]);

    var raw_ty: *const Type = undefined;
    var alignment: u32 = 1;

    if (syntax.eq(op, "loadw") or syntax.eq(op, "loadsw") or syntax.eq(op, "loaduw")) {
        raw_ty = try ctx.typeInt(32);
        alignment = 4;
    } else if (syntax.eq(op, "loadl")) {
        raw_ty = try ctx.typeInt(64);
        alignment = 8;
    } else if (syntax.eq(op, "loads")) {
        raw_ty = try ctx.typeFloat(32);
        alignment = 4;
    } else if (syntax.eq(op, "loadd")) {
        raw_ty = try ctx.typeFloat(64);
        alignment = 8;
    } else if (syntax.eq(op, "loadsb") or syntax.eq(op, "loadub")) {
        raw_ty = try ctx.typeInt(8);
        alignment = 1;
    } else if (syntax.eq(op, "loadsh") or syntax.eq(op, "loaduh")) {
        raw_ty = try ctx.typeInt(16);
        alignment = 2;
    } else {
        return error.UnsupportedInstruction;
    }

    const raw = try env.b.load(raw_ty, address, .{ .alignment = alignment });

    if (syntax.eq(op, "loadl") or syntax.eq(op, "loads") or syntax.eq(op, "loadd")) {
        if (!res_ty.eql(raw_ty)) return error.TypeMismatch;
        return raw;
    }

    if (!res_ty.isInt()) return error.TypeMismatch;

    if (syntax.eq(op, "loadw") or syntax.eq(op, "loadsw")) {
        if (res_ty.bits != 32 and res_ty.bits != 64) return error.TypeMismatch;
        return try extendLoaded(env, raw, res_ty, true);
    }
    if (syntax.eq(op, "loaduw")) {
        if (res_ty.bits != 32 and res_ty.bits != 64) return error.TypeMismatch;
        return try extendLoaded(env, raw, res_ty, false);
    }
    if (syntax.eq(op, "loadsb") or syntax.eq(op, "loadsh")) {
        return try extendLoaded(env, raw, res_ty, true);
    }
    if (syntax.eq(op, "loadub") or syntax.eq(op, "loaduh")) {
        return try extendLoaded(env, raw, res_ty, false);
    }
    return error.UnsupportedInstruction;
}

fn extendLoaded(env: *Env, raw: *Value, res_ty: *const Type, signed: bool) Error!*Value {
    if (raw.ty.eql(res_ty)) return raw;
    if (!res_ty.isInt() or res_ty.bits <= raw.ty.bits) return error.TypeMismatch;
    return try env.b.convert(if (signed) .sext else .zext, raw, res_ty);
}

fn lowerAlloc(
    env: *Env,
    block: *Block,
    inst: parser.Inst,
    res_ty: *const Type,
) Error!*Value {
    const ctx = env.func.module.ctx;
    if (!res_ty.isInt() or res_ty.bits != 64) return error.TypeMismatch;

    const alignment: u32 = if (syntax.eq(inst.op, "alloc4"))
        4
    else if (syntax.eq(inst.op, "alloc8"))
        8
    else
        16;

    const i64_ty = try ctx.typeInt(64);
    const size_value = try env.resolveOperand(block, inst.operands[0], i64_ty);
    const i8_ty = try ctx.typeInt(8);
    const pointer = try env.b.alloca(i8_ty, size_value, alignment);
    return try env.b.convert(.bitcast, pointer, res_ty);
}

fn lowerStore(env: *Env, block: *Block, inst: parser.Inst) Error!void {
    const ctx = env.func.module.ctx;
    const address = try env.resolveAddress(block, inst.operands[1]);
    const value_operand = inst.operands[0];

    if (syntax.eq(inst.op, "storew")) {
        const i32_ty = try ctx.typeInt(32);
        const value = try env.resolveOperand(block, value_operand, i32_ty);
        _ = try env.b.store(address, value, .{ .alignment = 4 });
        return;
    }
    if (syntax.eq(inst.op, "storel")) {
        const i64_ty = try ctx.typeInt(64);
        const value = try env.resolveOperand(block, value_operand, i64_ty);
        _ = try env.b.store(address, value, .{ .alignment = 8 });
        return;
    }
    if (syntax.eq(inst.op, "stores")) {
        const f32_ty = try ctx.typeFloat(32);
        const value = try env.resolveOperand(block, value_operand, f32_ty);
        _ = try env.b.store(address, value, .{ .alignment = 4 });
        return;
    }
    if (syntax.eq(inst.op, "stored")) {
        const f64_ty = try ctx.typeFloat(64);
        const value = try env.resolveOperand(block, value_operand, f64_ty);
        _ = try env.b.store(address, value, .{ .alignment = 8 });
        return;
    }
    if (syntax.eq(inst.op, "storeb") or syntax.eq(inst.op, "storeh")) {
        const i32_ty = try ctx.typeInt(32);
        const value = try env.resolveOperand(block, value_operand, i32_ty);
        const narrow_bits: u16 = if (syntax.eq(inst.op, "storeb")) 8 else 16;
        const narrow_ty = try ctx.typeInt(narrow_bits);
        const narrowed = try env.b.convert(.trunc, value, narrow_ty);
        _ = try env.b.store(address, narrowed, .{ .alignment = narrow_ty.bits / 8 });
        return;
    }
    return error.UnsupportedInstruction;
}

fn lowerCall(env: *Env, block: *Block, inst: parser.Inst) Error!*Value {
    const ctx = env.func.module.ctx;
    if (inst.operands.len != 1) return error.InvalidCall;

    var callee: ir.Callee = undefined;
    var defined_fn: ?*Function = null;
    var indirect_target: ?*Value = null;

    switch (inst.operands[0]) {
        .global => |name| {
            if (env.func.module.findFunction(name)) |target| {
                callee = .{ .function = target };
                defined_fn = target;
            } else {
                const owned = try ctx.alloc.dupe(u8, name);
                callee = .{ .symbol = owned };
            }
        },
        .local => {
            const i64_ty = try ctx.typeInt(64);
            const value = try env.resolveOperand(block, inst.operands[0], i64_ty);
            const ptr_ty = try ctx.typePtr(0);
            const fn_ptr = try env.appendRaw(block, .bitcast, ptr_ty, &.{value}, .none);
            indirect_target = fn_ptr;
            callee = .indirect;
        },
        else => return error.InvalidCall,
    }

    var ret_ty: *const Type = undefined;
    if (inst.result != null) {
        ret_ty = try syntax.mapType(ctx, inst.ty orelse return error.InvalidType);
        if (defined_fn) |target| {
            if (!target.ret_type.eql(ret_ty)) return error.TypeMismatch;
        }
    } else if (defined_fn) |target| {
        ret_ty = target.ret_type;
    } else {
        ret_ty = try ctx.typeVoid();
    }

    var args: std.ArrayList(*Value) = .empty;
    for (inst.call_args, 0..) |arg, index| {
        var expected: ?*const Type = null;
        if (defined_fn) |target| {
            if (index < target.params.items.len) {
                expected = target.params.items[index].ty;
            }
        }

        var value: *Value = undefined;
        if (arg.ty) |base_ty| {
            const explicit_ty = try syntax.mapType(ctx, base_ty);
            value = try env.resolveOperand(block, arg.value, explicit_ty);
            if (expected) |param_ty| {
                if (!value.ty.eql(param_ty)) {
                    value = try env.coerceValue(block, value, param_ty);
                }
            }
        } else if (expected) |param_ty| {
            value = try env.resolveOperand(block, arg.value, param_ty);
        } else {
            const inferred_ty = try inferArgType(env, arg.value);
            value = try env.resolveOperand(block, arg.value, inferred_ty);
        }
        try args.append(env.temp, value);
    }

    if (defined_fn) |target| {
        const extra = target.variadic and args.items.len > target.params.items.len;
        if (args.items.len != target.params.items.len and !extra) return error.ArgumentCountMismatch;
    }

    const call = if (indirect_target) |fn_ptr|
        try env.b.callIndirect(fn_ptr, args.items, ret_ty, .c)
    else
        try env.b.call(callee, args.items, ret_ty, .c);
    call.extra.call.named_args = inst.named_args;
    return call;
}

fn inferArgType(env: *Env, operand: parser.Operand) Error!*const Type {
    const ctx = env.func.module.ctx;
    switch (operand) {
        .local => |name| {
            const value = env.locals.get(name) orelse return error.UndefinedValue;
            return value.ty;
        },
        .global => return try ctx.typeInt(64),
        .int => |value| {
            if (value >= std.math.minInt(i32) and value <= std.math.maxInt(i32)) {
                return try ctx.typeInt(32);
            }
            return try ctx.typeInt(64);
        },
        .float => |text| {
            if (text.len >= 2 and text[0] == 's' and text[1] == '_') {
                return try ctx.typeFloat(32);
            }
            return try ctx.typeFloat(64);
        },
    }
}
