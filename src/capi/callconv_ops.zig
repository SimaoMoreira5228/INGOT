const std = @import("std");
const ir = @import("../ir/mod.zig");
const types = @import("../ir/types.zig");
const verifier = @import("../ir/verifier.zig");
const capi = @import("mod.zig");

const Type = types.Type;
const Value = ir.Value;
const Function = ir.Function;
const Module = ir.Module;
const Status = capi.Status;

fn stringList(module: *Module, ptr: ?[*]const ?[*:0]const u8, count: usize) ![]const []const u8 {
    if (count == 0) return &.{};
    const raw = ptr orelse return error.InvalidArgument;
    const list = try module.ctx.alloc.alloc([]const u8, count);
    for (0..count) |i| {
        const item = raw[i] orelse return error.InvalidArgument;
        list[i] = std.mem.span(item);
    }
    return list;
}

fn addStatus(err: anyerror) Status {
    const status = capi.statusFromError(err);
    return if (status == .verify) .invalid_argument else status;
}

pub export fn ig_module_add_callconv(module: ?*Module, desc_ptr: ?*const capi.CallConvDesc) Status {
    const m = module orelse return .invalid_argument;
    const desc = desc_ptr orelse return .invalid_argument;
    const name = capi.cString(desc.name) orelse return .invalid_argument;
    const target = capi.mapTarget(desc.target) orelse return .invalid_argument;
    if (desc.red_zone != 0 and desc.red_zone != 1) return .invalid_argument;

    const args = stringList(m, desc.args, desc.arg_count) catch return .invalid_argument;
    const fp_args = stringList(m, desc.fp_args, desc.fp_arg_count) catch return .invalid_argument;
    const returns = stringList(m, desc.returns, desc.return_count) catch return .invalid_argument;
    const preserved = stringList(m, desc.preserved, desc.preserved_count) catch return .invalid_argument;

    const ir_desc: ir.CallConvDesc = .{
        .name = name,
        .target = target,
        .args = args,
        .fp_args = fp_args,
        .returns = returns,
        .preserved = preserved,
        .stack_align = if (desc.stack_align == 0) 16 else desc.stack_align,
        .red_zone = desc.red_zone != 0,
    };
    verifier.verifyCallConv(&ir_desc) catch |err| return addStatus(err);
    _ = m.addCallConv(ir_desc) catch |err| return addStatus(err);
    return .ok;
}

pub export fn ig_module_has_callconv(
    module: ?*Module,
    name: ?[*:0]const u8,
    target: capi.TargetArch,
) c_int {
    const m = module orelse return 0;
    const n = capi.cString(name) orelse return 0;
    const ir_target = capi.mapTarget(target) orelse return 0;
    return if (m.findCallConv(n, ir_target) != null) 1 else 0;
}

pub export fn ig_func_new_custom(
    module: ?*Module,
    name: ?[*:0]const u8,
    convention: ?[*:0]const u8,
    param_types: ?[*]*const Type,
    param_count: usize,
    ret_type: ?*const Type,
) ?*Function {
    const m = module orelse return null;
    const n = capi.cString(name) orelse return null;
    const conv = capi.cString(convention) orelse return null;
    const ret = ret_type orelse return null;
    const cc = capi.customCC(conv, m.ctx.alloc) catch return null;
    var params: []const *const Type = &.{};
    if (param_count > 0) {
        const p = param_types orelse return null;
        params = p[0..param_count];
    }
    return m.createFunction(n, cc, params, ret) catch null;
}

pub export fn ig_call_symbol_custom(
    builder: ?*capi.Builder,
    symbol: ?[*:0]const u8,
    ret_type: ?*const Type,
    args: ?[*]*Value,
    arg_count: usize,
    convention: ?[*:0]const u8,
    tail: c_int,
) ?*Value {
    const b = builder orelse return null;
    const sym = capi.cString(symbol) orelse return null;
    const ret = ret_type orelse return null;
    const conv = capi.cString(convention) orelse return null;
    const vals = capi.valueSlice(args, arg_count) catch return null;
    const cc = capi.customCC(conv, b.fb.alloc) catch return null;
    const owned = b.fb.alloc.dupe(u8, sym) catch return null;
    return b.fb.callWithTail(.{ .symbol = owned }, vals, ret, cc, tail != 0) catch null;
}

pub export fn ig_call_indirect_custom(
    builder: ?*capi.Builder,
    callee: ?*Value,
    args: ?[*]*Value,
    arg_count: usize,
    ret_type: ?*const Type,
    convention: ?[*:0]const u8,
    tail: c_int,
) ?*Value {
    const b = builder orelse return null;
    const fn_ptr = callee orelse return null;
    const ret = ret_type orelse return null;
    const conv = capi.cString(convention) orelse return null;
    const vals = capi.valueSlice(args, arg_count) catch return null;
    const cc = capi.customCC(conv, b.fb.alloc) catch return null;
    return b.fb.callIndirectWithTail(fn_ptr, vals, ret, cc, tail != 0) catch null;
}

pub export fn ig_call_set_nogc(builder: ?*capi.Builder, call_value: ?*Value) Status {
    const b = builder orelse return .invalid_argument;
    const value = call_value orelse return .invalid_argument;
    b.fb.setNoGc(value) catch return .invalid_argument;
    return .ok;
}
