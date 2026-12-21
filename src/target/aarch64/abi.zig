const ir = @import("../../ir/ir.zig");
const encode = @import("encode.zig");
const ct = @import("codegen_types.zig");

const Reg = encode.Reg;
const R = encode.Regs;

pub const int_arg_regs = [_]Reg{ R.x0, R.x1, R.x2, R.x3, R.x4, R.x5, R.x6, R.x7 };
pub const float_arg_regs = [_]encode.FReg{ 0, 1, 2, 3, 4, 5, 6, 7 };
pub const max_int_args: usize = 8;
pub const max_float_args: usize = 8;

pub const CallArgCounts = struct {
    int_count: usize,
    float_count: usize,
};

pub fn countCallArgs(arg_values: []const *ir.Value) ct.Error!CallArgCounts {
    var int_count: usize = 0;
    var float_count: usize = 0;
    for (arg_values) |arg| {
        if (arg.ty.isVoid()) return error.Unsupported;
        if (!ct.typeSupported(arg.ty)) return error.Unsupported;
        switch (arg.ty.kind) {
            .float => {
                float_count += 1;
                if (float_count > max_float_args) return error.Unsupported;
            },
            .int, .ptr, .ref => {
                int_count += 1;
                if (int_count > max_int_args) return error.Unsupported;
            },
            else => return error.Unsupported,
        }
    }
    return .{ .int_count = int_count, .float_count = float_count };
}

pub fn validateFunctionSignature(func: *ir.Function) ct.Error!void {
    if (func.cc != .c) return error.Unsupported;
    if (!ct.typeSupported(func.ret_type)) return error.Unsupported;

    var int_params: usize = 0;
    var float_params: usize = 0;
    for (func.params.items) |param| {
        if (!ct.typeSupported(param.ty) or param.ty.isVoid()) return error.Unsupported;
        switch (param.ty.kind) {
            .float => {
                float_params += 1;
                if (float_params > max_float_args) return error.Unsupported;
            },
            .int, .ptr, .ref => {
                int_params += 1;
                if (int_params > max_int_args) return error.Unsupported;
            },
            else => return error.Unsupported,
        }
    }
}

pub fn validateCall(info: ir.CallInfo, arg_values: []const *ir.Value) ct.Error!void {
    if (info.cc != .c) return error.Unsupported;
    if (info.tail) return error.Unsupported;
    _ = try countCallArgs(arg_values);
    switch (info.callee) {
        .function => |callee| {
            if (callee.name.len == 0) return error.Unsupported;
        },
        .symbol => |name| {
            if (name.len == 0) return error.Unsupported;
        },
        .indirect => {},
    }
}
