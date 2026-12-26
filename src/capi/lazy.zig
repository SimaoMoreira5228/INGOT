const std = @import("std");
const ir = @import("../ir/mod.zig");
const convert = @import("convert.zig");

const Function = ir.Function;
const Module = ir.Module;
const Status = convert.Status;

const CProvider = struct {
    user_data: ?*anyopaque,
    callback: *const fn (?*anyopaque, ?*Function) callconv(.c) Status,
};

fn materialize(context: *anyopaque, func: *Function) anyerror!void {
    const provider: *CProvider = @ptrCast(@alignCast(context));
    return switch (provider.callback(provider.user_data, func)) {
        .ok => {},
        .out_of_memory => error.OutOfMemory,
        else => error.ProviderFailed,
    };
}

pub export fn ig_module_set_body_provider(
    module: ?*Module,
    callback: ?*const fn (?*anyopaque, ?*Function) callconv(.c) Status,
    user_data: ?*anyopaque,
) Status {
    const m = module orelse return .invalid_argument;
    const cb = callback orelse return .invalid_argument;
    const state = m.ctx.alloc.create(CProvider) catch return .out_of_memory;
    state.* = .{ .user_data = user_data, .callback = cb };
    m.body_provider = .{ .context = state, .materialize = materialize };
    return .ok;
}

pub export fn ig_func_set_lazy(func: ?*Function, lazy: c_int) Status {
    const f = func orelse return .invalid_argument;
    if (lazy != 0 and (f.entry != null or f.blocks.items.len != 0)) return .invalid_argument;
    f.lazy = lazy != 0;
    return .ok;
}
