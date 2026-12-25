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
        if (named > args.len or info.tail or info.cc != .c) return error.InvalidCall;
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
        if (expected.layout != actual.layout or expected.place != actual.place) return error.InvalidCall;
    }
}
