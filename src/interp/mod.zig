const std = @import("std");
const ir = @import("../ir/mod.zig");
const types = @import("../ir/types.zig");
const val = @import("value.zig");
const wide_mod = @import("wide.zig");
const memory_mod = @import("memory.zig");
const checked = @import("checked.zig");
const vector_mod = @import("vector.zig");
const x87 = @import("../opt/legalize/x87.zig");

pub const wide = wide_mod;

const Type = types.Type;

const max_call_depth: u32 = 1024;

pub const Error = val.Error;
pub const Result = val.Result;

const State = struct {
    alloc: std.mem.Allocator,
    memory: memory_mod.Memory,
    scratch: std.ArrayList(Result) = .empty,
};

pub fn evalFunction(gpa: std.mem.Allocator, func: *ir.Function, args: []const Result) Error!Result {
    // NOTE: the interpreter has no 80-bit arithmetic.
    if (x87.isUsed(func.module)) return error.LongDoubleUnsupported;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const alloc = arena.allocator();
    var state = State{
        .alloc = alloc,
        .memory = memory_mod.Memory.init(alloc),
    };
    try state.memory.initGlobals(func.module);
    const result = try runFunction(&state, func, args, 0);
    return try val.cloneResult(result, gpa);
}

fn runFunction(state: *State, func: *ir.Function, args: []const Result, depth: u32) Error!Result {
    if (depth >= max_call_depth) return error.StackOverflow;

    const value_count: usize = @intCast(func.next_value_id);
    const results = try state.alloc.alloc(?Result, value_count);
    for (results) |*slot| slot.* = null;

    if (args.len != func.params.items.len) return error.ArgumentCountMismatch;

    for (func.params.items, args) |param, arg| {
        if (!arg.ty.eql(param.ty)) return error.ArgumentTypeMismatch;
        const id: usize = @intCast(param.id);
        if (id >= results.len) return error.UndefinedValue;
        results[id] = .{
            .ty = param.ty,
            .bits = arg.bits,
            .wide = arg.wide,
            .poison = arg.poison,
            .elements = arg.elements,
        };
    }

    var block = func.entry orelse return error.MissingEntry;

    while (true) {
        var cur = block.first;
        var advanced = false;

        while (cur) |v| {
            const next = v.next;

            switch (v.op) {
                .br => {
                    const edge = switch (v.extra) {
                        .br => |e| e,
                        else => return error.InvalidEdge,
                    };
                    try bindEdge(state, results, edge);
                    block = edge.block;
                    advanced = true;
                },
                .brif => {
                    const cond = try val.getResult(results, v.operands[0]);
                    if (cond.poison) return error.UndefinedBehavior;
                    const info = switch (v.extra) {
                        .brif => |b| b,
                        else => return error.InvalidEdge,
                    };
                    const edge = if ((cond.bits & 1) != 0) info.then_edge else info.else_edge;
                    try bindEdge(state, results, edge);
                    block = edge.block;
                    advanced = true;
                },
                .switch_ => {
                    const selector = try val.getResult(results, v.operands[0]);
                    if (selector.poison) return error.UndefinedBehavior;
                    const info = switch (v.extra) {
                        .switch_ => |s| s,
                        else => return error.InvalidEdge,
                    };
                    var edge = info.default_edge;
                    for (info.cases) |case| {
                        if (case.value == selector.bits) edge = case.edge;
                    }
                    try bindEdge(state, results, edge);
                    block = edge.block;
                    advanced = true;
                },
                .ret => {
                    if (func.ret_type.isVoid()) {
                        if (v.operands.len != 0) return error.InvalidReturn;
                        return val.makeResult(func.ret_type, 0, false);
                    }
                    if (func.ret_type.isTuple()) {
                        if (v.operands.len != func.ret_type.elems.len) return error.InvalidReturn;
                        const elements = try state.alloc.alloc(Result, func.ret_type.elems.len);
                        for (v.operands, func.ret_type.elems, 0..) |operand, elem_ty, i| {
                            const element = try val.getResult(results, operand);
                            if (!element.ty.eql(elem_ty)) return error.InvalidReturn;
                            elements[i] = element;
                        }
                        return Result.fromTuple(func.ret_type, elements);
                    }
                    if (v.operands.len != 1) return error.InvalidReturn;
                    const result = try val.getResult(results, v.operands[0]);
                    if (!result.ty.eql(func.ret_type)) return error.InvalidReturn;
                    return result;
                },
                .trap => return error.Trapped,
                .unreachable_ => return error.Unreachable,
                else => {
                    const id: usize = @intCast(v.id);
                    if (id >= results.len) return error.UndefinedValue;
                    results[id] = try evalValue(state, results, v, depth);
                },
            }

            if (advanced) break;
            cur = next;
        }

        if (!advanced) return error.MissingTerminator;
    }
}

fn bindEdge(state: *State, results: []?Result, edge: ir.Edge) Error!void {
    if (edge.args.len != edge.block.params.items.len) return error.InvalidEdge;

    state.scratch.clearRetainingCapacity();
    for (edge.args, edge.block.params.items) |maybe_arg, param| {
        const arg = maybe_arg orelse return error.InvalidEdge;
        const result = try val.getResult(results, arg);
        if (!result.ty.eql(param.ty)) return error.ArgumentTypeMismatch;
        try state.scratch.append(state.alloc, .{
            .ty = param.ty,
            .bits = result.bits,
            .wide = result.wide,
            .poison = result.poison,
            .elements = result.elements,
        });
    }

    for (state.scratch.items, edge.block.params.items) |result, param| {
        const id: usize = @intCast(param.id);
        if (id >= results.len) return error.UndefinedValue;
        results[id] = result;
    }
}

fn evalValue(state: *State, results: []?Result, v: *ir.Value, depth: u32) Error!Result {
    return switch (v.op) {
        .extract => evalExtract(results, v),
        .splat => vector_mod.splat(state.alloc, results, v),
        .insert => vector_mod.insert(state.alloc, results, v),
        .shuffle => vector_mod.shuffle(state.alloc, results, v),
        .ptradd, .ref_derive => evalPtrAdd(state, results, v),
        .alloca => evalAlloca(state, results, v),
        .load => blk: {
            if (v.ty.isVector()) {
                break :blk try vector_mod.load(state.alloc, &state.memory, results, v);
            }
            break :blk try evalLoad(state, results, v);
        },
        .store => blk: {
            if (v.operands.len == 2 and v.operands[1].ty.isVector()) {
                break :blk try vector_mod.store(state.alloc, &state.memory, results, v);
            }
            break :blk try evalStore(state, results, v);
        },
        .call => evalCall(state, results, v, depth),
        .gc_load_ref => evalLoad(state, results, v),
        .gc_store_ref => evalStore(state, results, v),
        .atomic_load => evalLoad(state, results, v),
        .atomic_store => evalStore(state, results, v),
        .atomic_rmw => evalAtomicRmw(state, results, v),
        .atomic_cmpxchg => evalAtomicCmpxchg(state, results, v),
        .fence => val.makeResult(v.ty, 0, false),
        // NOTE: allocations here live as long as the call, so there is nothing to give back.
        .stack_save, .stack_restore, .prefetch => val.makeResult(v.ty, 0, false),
        .safepoint_poll => val.makeResult(v.ty, 0, false),
        .global_addr => evalGlobalAddr(state, v),
        .br, .brif, .switch_, .ret, .trap, .unreachable_ => error.InvalidOperand,
        else => evalScalarOrVectorOp(state.alloc, results, v),
    };
}

fn evalScalarOrVectorOp(alloc: std.mem.Allocator, results: []?Result, v: *ir.Value) Error!Result {
    return switch (v.op) {
        .add,
        .sub,
        .mul,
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
        .popcount,
        .ctz,
        .clz,
        .byteswap,
        .udiv_safe,
        .sdiv_safe,
        .urem_safe,
        .srem_safe,
        .fadd,
        .fsub,
        .fmul,
        .fdiv,
        .fneg,
        .fabs,
        .icmp,
        .fcmp,
        => blk: {
            if (v.ty.isVector()) {
                break :blk try vector_mod.elementwise(alloc, evalScalarOp, results, v);
            }
            break :blk try evalScalarOp(alloc, results, v);
        },
        .select => blk: {
            if (v.ty.isVector()) {
                break :blk try vector_mod.select(alloc, results, v);
            }
            break :blk try evalScalarOp(alloc, results, v);
        },
        .freeze => blk: {
            if (v.ty.isVector()) {
                break :blk try vector_mod.freeze(alloc, results, v);
            }
            break :blk try evalScalarOp(alloc, results, v);
        },
        else => evalScalarOp(alloc, results, v),
    };
}

fn evalScalarOp(alloc: std.mem.Allocator, results: []?Result, v: *ir.Value) Error!Result {
    return switch (v.op) {
        .param => {
            const id: usize = @intCast(v.id);
            if (id < results.len) {
                if (results[id]) |result| return result;
            }
            return error.UndefinedValue;
        },
        .const_int => blk: {
            if (wide_mod.isWideInt(v.ty)) {
                break :blk try wide_mod.evalConstInt(alloc, v);
            }
            break :blk try val.evalConst(v);
        },
        .const_float, .const_null => val.evalConst(v),
        .add, .sub, .mul, .and_, .or_, .xor => blk: {
            if (wide_mod.isWideInt(v.ty)) {
                break :blk try wide_mod.evalIntBinary(alloc, results, v);
            }
            break :blk try val.evalIntBinary(results, v);
        },
        .umulh => try val.evalHighProduct(results, v),
        .udiv, .sdiv, .urem, .srem => blk: {
            if (wide_mod.isWideInt(v.ty)) {
                break :blk try wide_mod.evalIntDiv(alloc, results, v);
            }
            break :blk try val.evalIntDiv(results, v);
        },
        .udiv_safe, .sdiv_safe, .urem_safe, .srem_safe => checked.evalSafeDiv(alloc, results, v),
        .add_ovf_s,
        .add_ovf_u,
        .sub_ovf_s,
        .sub_ovf_u,
        .mul_ovf_s,
        .mul_ovf_u,
        => checked.evalOvf(alloc, results, v),
        .add_trap_s,
        .add_trap_u,
        .sub_trap_s,
        .sub_trap_u,
        .mul_trap_s,
        .mul_trap_u,
        => checked.evalTrapArithmetic(alloc, results, v),
        .check_bounds => checked.evalCheckBounds(results, v),
        .check_null => checked.evalCheckNull(results, v),
        .shl, .lshr, .ashr => blk: {
            if (wide_mod.isWideInt(v.ty)) {
                break :blk try wide_mod.evalIntShift(alloc, results, v);
            }
            break :blk try val.evalIntShift(results, v);
        },
        .popcount, .byteswap, .ctz, .clz => val.evalIntUnary(results, v),
        .fadd, .fsub, .fmul, .fdiv => val.evalFloatBinary(results, v),
        .fneg, .fabs => val.evalFloatUnary(results, v),
        .icmp => blk: {
            if (wide_mod.isWideInt(v.operands[0].ty)) {
                break :blk try wide_mod.evalIcmp(results, v);
            }
            break :blk try val.evalIcmp(results, v);
        },
        .fcmp => val.evalFcmp(results, v),
        .sext, .zext, .trunc => blk: {
            if (v.ty.isVector()) break :blk try vector_mod.elementwise(alloc, evalScalarOp, results, v);
            if (wide_mod.isWideInt(v.operands[0].ty) or wide_mod.isWideInt(v.ty)) {
                break :blk try wide_mod.evalIntConv(alloc, results, v);
            }
            break :blk try val.evalIntConv(results, v);
        },
        .bitcast => blk: {
            if (v.ty.isVector()) break :blk try vector_mod.bitcast(alloc, results, v);
            if (v.operands[0].ty.isVector()) break :blk try vector_mod.gather(results, v);
            if (v.ty.totalBits() > 128 or v.operands[0].ty.totalBits() > 128) {
                break :blk try wide_mod.evalBitcast(alloc, results, v);
            }
            break :blk try val.evalBitcast(results, v);
        },
        .sitofp, .uitofp => val.evalIntToFloat(alloc, results, v),
        .fptosi, .fptoui => val.evalFloatToInt(alloc, results, v),
        .fpext, .fptrunc => val.evalFloatConv(results, v),
        .select => blk: {
            if (wide_mod.isWideInt(v.ty)) {
                break :blk try wide_mod.evalSelect(results, v);
            }
            break :blk try val.evalSelect(results, v);
        },
        .freeze => blk: {
            if (wide_mod.isWideInt(v.ty)) {
                break :blk try wide_mod.evalFreeze(alloc, results, v);
            }
            break :blk try val.evalFreeze(results, v);
        },
        else => error.InvalidOperand,
    };
}

fn evalExtract(results: []?Result, v: *ir.Value) Error!Result {
    const source = try val.getResult(results, v.operands[0]);
    if (source.ty.isVector()) return vector_mod.extract(results, v);
    if (!source.ty.isTuple()) return error.TypeMismatch;
    const index = switch (v.extra) {
        .extract_index => |i| i,
        else => return error.InvalidOperand,
    };
    if (index >= source.elements.len) return error.InvalidOperand;
    if (source.poison) return val.poisonResult(v.ty);
    const element = source.elements[index];
    if (!element.ty.eql(v.ty)) return error.TypeMismatch;
    return element;
}

fn evalPtrAdd(state: *State, results: []?Result, v: *ir.Value) Error!Result {
    const base = try val.getResult(results, v.operands[0]);
    const offset = try val.getResult(results, v.operands[1]);
    if (base.poison or offset.poison) return val.poisonResult(v.ty);

    const offset_ty = v.operands[1].ty;
    if (!offset_ty.isInt()) return error.TypeMismatch;
    if (offset_ty.bits == 0 or offset_ty.bits > types.max_int_bits) return error.UnsupportedType;

    const base_addr: u64 = @truncate(base.bits);
    const offset_signed: i128 = if (wide_mod.isWideInt(offset_ty)) blk: {
        const limbs = offset.wide orelse return error.InvalidOperand;
        if (!wide_mod.fitsSignedI64(limbs, offset_ty.bits)) return val.poisonResult(v.ty);
        break :blk wide_mod.signedOffsetI128(limbs);
    } else val.asSigned(offset.bits, offset_ty.bits);
    const offset_bits: u64 = @truncate(@as(u128, @bitCast(offset_signed)));
    const result_addr = base_addr +% offset_bits;

    if (v.flags.inbounds) {
        if (!state.memory.inboundsValid(base_addr, result_addr, offset_signed)) {
            return val.poisonResult(v.ty);
        }
    }
    return val.makeResult(v.ty, result_addr, false);
}

fn evalGlobalAddr(state: *State, v: *ir.Value) Error!Result {
    const global = switch (v.extra) {
        .global => |g| g,
        else => return error.InvalidOperand,
    };
    const addr = state.memory.global_addrs.get(global) orelse return error.UnsupportedGlobal;
    return val.makeResult(v.ty, addr, false);
}

fn evalAlloca(state: *State, results: []?Result, v: *ir.Value) Error!Result {
    const info = switch (v.extra) {
        .alloca => |a| a,
        else => return error.InvalidOperand,
    };

    var count: usize = 1;
    if (v.operands.len == 1) {
        const count_value = try val.getResult(results, v.operands[0]);
        if (count_value.poison) return error.UndefinedBehavior;
        count = wide_mod.toUsize(count_value) orelse return error.InvalidAllocation;
    }

    const elem_size = try memory_mod.typeByteSize(info.elem_ty);
    if (elem_size == 0) return error.UnsupportedType;
    const size = std.math.mul(usize, elem_size, count) catch return error.InvalidAllocation;
    const addr = try state.memory.allocate(size, info.alignment);
    return val.makeResult(v.ty, addr, false);
}

fn evalAtomicRmw(state: *State, results: []?Result, v: *ir.Value) Error!Result {
    const info = switch (v.extra) {
        .atomic => |a| a,
        else => return error.InvalidOperand,
    };
    const ptr = try val.getResult(results, v.operands[0]);
    if (ptr.poison) return error.UndefinedBehavior;
    const operand = try val.getResult(results, v.operands[1]);
    if (operand.poison) return error.UndefinedBehavior;

    const addr = try memory_mod.pointerAddress(ptr.bits);
    const size = try memory_mod.typeByteSize(v.ty);
    try state.memory.checkBounds(addr, size);

    const old_bits = val.maskForType(v.ty, memory_mod.loadLittleEndian(addr, size));
    const operand_bits = val.maskForType(v.ty, operand.bits);
    const new_bits: u128 = switch (info.rmw_op) {
        .xchg => operand_bits,
        .add => old_bits +% operand_bits,
        .sub => old_bits -% operand_bits,
        .and_ => old_bits & operand_bits,
        .or_ => old_bits | operand_bits,
        .xor => old_bits ^ operand_bits,
    };
    memory_mod.storeLittleEndian(addr, size, val.maskForType(v.ty, new_bits));
    return val.makeResult(v.ty, old_bits, false);
}

fn evalAtomicCmpxchg(state: *State, results: []?Result, v: *ir.Value) Error!Result {
    const ptr = try val.getResult(results, v.operands[0]);
    if (ptr.poison) return error.UndefinedBehavior;
    const expected = try val.getResult(results, v.operands[1]);
    if (expected.poison) return error.UndefinedBehavior;
    const desired = try val.getResult(results, v.operands[2]);
    if (desired.poison) return error.UndefinedBehavior;

    const addr = try memory_mod.pointerAddress(ptr.bits);
    const size = try memory_mod.typeByteSize(v.ty);
    try state.memory.checkBounds(addr, size);

    const old_bits = val.maskForType(v.ty, memory_mod.loadLittleEndian(addr, size));
    const expected_bits = val.maskForType(v.ty, expected.bits);
    if (old_bits == expected_bits) {
        const desired_bits = val.maskForType(v.ty, desired.bits);
        memory_mod.storeLittleEndian(addr, size, desired_bits);
    }
    return val.makeResult(v.ty, old_bits, false);
}

fn evalLoad(state: *State, results: []?Result, v: *ir.Value) Error!Result {
    const ptr = try val.getResult(results, v.operands[0]);
    if (ptr.poison) return error.UndefinedBehavior;

    const addr = try memory_mod.pointerAddress(ptr.bits);
    const size = try memory_mod.typeByteSize(v.ty);
    if (size == 0) return error.UnsupportedType;
    try state.memory.checkBounds(addr, size);

    if (wide_mod.isWideInt(v.ty)) return try wide_mod.loadWide(state.alloc, v.ty, addr);
    const raw = memory_mod.loadLittleEndian(addr, size);
    return val.makeResult(v.ty, raw, false);
}

fn evalStore(state: *State, results: []?Result, v: *ir.Value) Error!Result {
    const ptr = try val.getResult(results, v.operands[0]);
    if (ptr.poison) return error.UndefinedBehavior;

    const stored = try val.getResult(results, v.operands[1]);
    const value_ty = v.operands[1].ty;
    if (value_ty.isVoid()) return error.UnsupportedType;

    const addr = try memory_mod.pointerAddress(ptr.bits);
    const size = try memory_mod.typeByteSize(value_ty);
    if (size == 0) return error.UnsupportedType;
    try state.memory.checkBounds(addr, size);

    if (wide_mod.isWideInt(value_ty)) {
        try wide_mod.storeWide(state.alloc, value_ty, addr, stored);
        return val.makeResult(v.ty, 0, false);
    }
    const stored_bits: u128 = if (stored.poison) 0 else val.maskForType(value_ty, stored.bits);
    memory_mod.storeLittleEndian(addr, size, stored_bits);
    return val.makeResult(v.ty, 0, false);
}

fn evalMemoryBuiltin(
    state: *State,
    results: []?Result,
    v: *ir.Value,
    name: []const u8,
) Error!Result {
    if (v.operands.len != 3) return error.ArgumentCountMismatch;
    const dst_arg = try val.getResult(results, v.operands[0]);
    if (dst_arg.poison) return error.UndefinedBehavior;
    const dst_addr = try memory_mod.pointerAddress(dst_arg.bits);
    const value_arg = try val.getResult(results, v.operands[1]);
    if (value_arg.poison) return error.UndefinedBehavior;
    const size_arg = try val.getResult(results, v.operands[2]);
    if (size_arg.poison) return error.UndefinedBehavior;
    const count = wide_mod.toUsize(size_arg) orelse return error.InvalidOperand;

    if (std.mem.eql(u8, name, "memset")) {
        if (count > 0) {
            try state.memory.checkBounds(dst_addr, count);
            const dst: [*]u8 = @ptrFromInt(dst_addr);
            @memset(dst[0..count], @truncate(value_arg.bits));
        }
    } else {
        const src_addr = try memory_mod.pointerAddress(value_arg.bits);
        if (count > 0) {
            try state.memory.checkBounds(dst_addr, count);
            try state.memory.checkBounds(src_addr, count);
            const dst: [*]u8 = @ptrFromInt(dst_addr);
            const src: [*]const u8 = @ptrFromInt(src_addr);
            if (std.mem.eql(u8, name, "memmove") and dst_addr > src_addr) {
                std.mem.copyBackwards(u8, dst[0..count], src[0..count]);
            } else {
                std.mem.copyForwards(u8, dst[0..count], src[0..count]);
            }
        }
    }

    if (v.ty.isVoid()) return val.makeResult(v.ty, 0, false);
    if (v.ty.isPointer()) return val.makeResult(v.ty, dst_addr, false);
    return error.TypeMismatch;
}

fn evalCall(state: *State, results: []?Result, v: *ir.Value, depth: u32) Error!Result {
    const info = switch (v.extra) {
        .call => |c| c,
        else => return error.InvalidOperand,
    };
    // NOTE: the interpreter has no memory model for struct copies.
    if (info.args_abi.len != 0 or info.result_layout != null) return error.UnsupportedType;

    switch (info.callee) {
        .function => |callee| {
            if (v.operands.len != callee.params.items.len) return error.ArgumentCountMismatch;

            var stack_args: [16]Result = undefined;
            const call_args = if (v.operands.len <= stack_args.len)
                stack_args[0..v.operands.len]
            else
                try state.alloc.alloc(Result, v.operands.len);

            for (v.operands, callee.params.items, 0..) |op, param, i| {
                const arg = try val.getResult(results, op);
                if (!arg.ty.eql(param.ty)) return error.ArgumentTypeMismatch;
                call_args[i] = arg;
            }

            const result = try runFunction(state, callee, call_args, depth + 1);
            if (!result.ty.eql(v.ty)) return error.TypeMismatch;
            return result;
        },
        .symbol => |name| {
            if (std.mem.eql(u8, name, "llvm.trap") or
                std.mem.eql(u8, name, "trap") or
                std.mem.eql(u8, name, "abort"))
            {
                return error.UndefinedBehavior;
            }
            if (std.mem.eql(u8, name, "memset") or
                std.mem.eql(u8, name, "memcpy") or
                std.mem.eql(u8, name, "memmove"))
            {
                return evalMemoryBuiltin(state, results, v, name);
            }
            return error.UnsupportedExternalCall;
        },
        .indirect => return error.UnsupportedIndirectCall,
    }
}
