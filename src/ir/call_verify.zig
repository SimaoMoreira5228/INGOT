const ir = @import("mod.zig");
const Value = ir.Value;
const Function = ir.Function;

pub fn verifyStructArgs(func: *const Function) !void {
    if (func.ret_layout != null and !func.ret_type.isPtr()) return error.TypeMismatch;
    for (func.params.items) |param| {
        if (param.extra != .param_abi) continue;
        if (param.extra.param_abi.layout != null and !param.ty.isPtr()) return error.TypeMismatch;
    }

    for (func.blocks.items) |block| {
        var current = block.first;
        while (current) |value| : (current = value.next) {
            if (value.op != .call or value.extra != .call) continue;
            try verifyCallStructs(func.module, value);
        }
    }
}

pub fn verifyCallStructs(module: *const ir.Module, call: *const Value) !void {
    const info = call.extra.call;
    const first_arg: usize = if (info.callee == .indirect) 1 else 0;
    const args = call.operands[first_arg..];
    if (info.args_abi.len != 0 and info.args_abi.len != args.len) return error.InvalidCall;
    if (info.result_layout != null and !call.ty.isPtr()) return error.TypeMismatch;
    if (info.named_args) |named| {
        if (named > args.len or info.tail or (info.cc != .c and info.cc != .win64)) return error.InvalidCall;
    }
    for (info.args_abi, 0..) |abi, i| {
        if (abi.layout != null and !args[i].ty.isPtr()) return error.TypeMismatch;
    }

    const target = switch (info.callee) {
        .function => |function| function,
        .symbol => |name| module.func_map.get(name) orelse return,
        .indirect => return,
    };
    if (target.variadic and info.named_args == null) return error.InvalidCall;
    // NOTE: a caller and callee that disagree would pass the struct in different places.
    if (target.ret_layout != info.result_layout) return error.InvalidCall;
    for (target.params.items, 0..) |param, i| {
        if (i >= args.len or (target.variadic and i >= info.named_args.?)) break;
        const expected: ir.ArgAbi = if (param.extra == .param_abi) param.extra.param_abi else .{};
        const actual: ir.ArgAbi = if (info.args_abi.len != 0) info.args_abi[i] else .{};
        // NOTE: lowering a variadic callee marks the scalars that overflow to the stack. A call of scalars alone
        // is not lowered and says nothing, which puts them in the same place.
        const implied = info.args_abi.len == 0 and expected.layout == null and expected.place == .stack;
        if (expected.layout != actual.layout or (expected.place != actual.place and !implied)) return error.InvalidCall;
    }
}

fn isWin64Scalar(ty: *const ir.Type) bool {
    return switch (ty.kind) {
        .int => ty.bits <= 64 or ty.bits == 128,
        .ptr, .ref => true,
        .float => ty.bits == 32 or ty.bits == 64,
        else => false,
    };
}

// NOTE: a vector of two `i64` lanes is how an `i128` result leaves, in `xmm0`.
fn isWin64Result(ty: *const ir.Type) bool {
    if (ty.isVoid() or isWin64Scalar(ty)) return true;
    if (ty.isTuple()) {
        for (ty.elems) |elem| {
            if (!isWin64Scalar(elem)) return false;
        }
        return true;
    }
    return ty.kind == .vector and !ty.scalable and ty.lanes == 2 and ty.elem.?.kind == .int and ty.elem.?.bits == 64;
}

pub fn verifyWin64Function(func: *const Function) !void {
    if (func.cc != .win64) return;
    if (!isWin64Result(func.ret_type)) return error.InvalidCallConv;
    for (func.params.items) |param| {
        if (!isWin64Scalar(param.ty)) return error.InvalidCallConv;
        if (param.extra != .param_abi) continue;
        if (param.extra.param_abi.place != .assigned) return error.InvalidCallConv;
    }
}

pub fn verifyWin64Call(func: *const Function, call: *const Value) !void {
    const info = call.extra.call;
    // NOTE: a tail call reuses the caller's own shadow space, and only a `win64` caller has one.
    if (info.tail and (func.cc == .win64) != (info.cc == .win64)) return error.InvalidCall;
    if (info.cc != .win64) return;

    if (!isWin64Result(call.ty)) return error.InvalidCallConv;
    const args = call.operands[if (info.callee == .indirect) 1 else 0..];
    if (info.tail and args.len > 4) return error.InvalidCall;
    for (args) |arg| {
        if (!isWin64Scalar(arg.ty)) return error.InvalidCallConv;
    }
    for (info.args_abi) |abi| {
        if (abi.place != .assigned) return error.InvalidCallConv;
    }
}
