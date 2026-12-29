const std = @import("std");
const capi = @import("mod.zig");
const ir = @import("../ir/mod.zig");
const types = @import("../ir/types.zig");

const Status = capi.Status;

pub const FieldDesc = extern struct {
    ty: ?*const types.Type,
    offset: u32,
};

fn belongsTo(module: *const ir.Module, layout: *const ir.StructLayout) bool {
    for (module.layouts.items) |known| {
        if (known == layout) return true;
    }
    return false;
}

pub export fn ig_module_add_struct(
    module: ?*ir.Module,
    name: ?[*:0]const u8,
    size: u32,
    alignment: u32,
    fields: ?[*]const FieldDesc,
    count: usize,
) ?*const ir.StructLayout {
    const owner = module orelse return null;
    const layout_name = name orelse return null;
    const descriptions = fields orelse return null;

    const owned = owner.ctx.alloc.alloc(ir.StructField, count) catch return null;
    for (descriptions[0..count], owned) |description, *field| {
        field.* = .{ .ty = description.ty orelse return null, .offset = description.offset };
    }
    return owner.addLayout(.{
        .name = std.mem.span(layout_name),
        .size = size,
        .alignment = alignment,
        .fields = owned,
    }) catch null;
}

pub export fn ig_func_set_param_struct(func: ?*ir.Function, index: u32, layout: ?*const ir.StructLayout) Status {
    const target = func orelse return .invalid_argument;
    const carried = layout orelse return .invalid_argument;
    if (!belongsTo(target.module, carried) or index >= target.params.items.len) return .invalid_argument;

    const param = target.params.items[index];
    if (!param.ty.isPtr()) return .invalid_argument;
    param.extra = .{ .param_abi = .{ .layout = carried } };
    return .ok;
}

pub export fn ig_func_set_result_struct(func: ?*ir.Function, layout: ?*const ir.StructLayout) Status {
    const target = func orelse return .invalid_argument;
    const carried = layout orelse return .invalid_argument;
    if (!belongsTo(target.module, carried) or !target.ret_type.isPtr()) return .invalid_argument;

    target.ret_layout = carried;
    return .ok;
}

pub export fn ig_call_set_arg_struct(
    builder: ?*capi.Builder,
    call: ?*ir.Value,
    index: u32,
    layout: ?*const ir.StructLayout,
) Status {
    const b = builder orelse return .invalid_argument;
    const value = call orelse return .invalid_argument;
    const carried = layout orelse return .invalid_argument;
    const module = b.fb.func.module;
    if (value.op != .call or !belongsTo(module, carried)) return .invalid_argument;

    var info = value.extra.call;
    const first: usize = if (info.callee == .indirect) 1 else 0;
    const args = value.operands[first..];
    if (index >= args.len or !args[index].ty.isPtr()) return .invalid_argument;

    const marks = module.ctx.alloc.alloc(ir.ArgAbi, args.len) catch return .out_of_memory;
    for (marks, 0..) |*mark, i| {
        mark.* = if (i < info.args_abi.len) info.args_abi[i] else .{};
    }
    marks[index].layout = carried;
    info.args_abi = marks;
    value.extra = .{ .call = info };
    return .ok;
}

pub export fn ig_call_set_result_struct(
    builder: ?*capi.Builder,
    call: ?*ir.Value,
    layout: ?*const ir.StructLayout,
) Status {
    const b = builder orelse return .invalid_argument;
    const value = call orelse return .invalid_argument;
    const carried = layout orelse return .invalid_argument;
    if (value.op != .call or !value.ty.isPtr() or !belongsTo(b.fb.func.module, carried)) return .invalid_argument;

    value.extra.call.result_layout = carried;
    return .ok;
}

pub export fn ig_call_set_variadic(builder: ?*capi.Builder, call: ?*ir.Value, named_count: u32) Status {
    if (builder == null) return .invalid_argument;
    const value = call orelse return .invalid_argument;
    if (value.op != .call) return .invalid_argument;

    const first: usize = if (value.extra.call.callee == .indirect) 1 else 0;
    if (named_count > value.operands.len - first) return .invalid_argument;
    value.extra.call.named_args = named_count;
    return .ok;
}

pub export fn ig_func_set_variadic(func: ?*ir.Function) Status {
    const target = func orelse return .invalid_argument;
    if (target.cc != .c) return .invalid_argument;
    target.variadic = true;
    return .ok;
}

pub export fn ig_stack_save(builder: ?*capi.Builder) ?*ir.Value {
    const b = builder orelse return null;
    return b.fb.stackSave() catch null;
}

pub export fn ig_frame_address(builder: ?*capi.Builder) ?*ir.Value {
    const b = builder orelse return null;
    return b.fb.frameAddress() catch null;
}

pub export fn ig_value_set_inrange(address: ?*ir.Value, bytes: u32) Status {
    const value = address orelse return .invalid_argument;
    if (value.op != .ptradd or bytes == 0) return .invalid_argument;
    value.extra = .{ .inrange = bytes };
    return .ok;
}

pub export fn ig_prefetch(builder: ?*capi.Builder, ptr: ?*ir.Value, write: c_int, locality: c_uint) Status {
    const b = builder orelse return .invalid_argument;
    const p = ptr orelse return .invalid_argument;
    if (locality > 3) return .invalid_argument;
    _ = b.fb.prefetch(p, .{ .write = write != 0, .locality = @intCast(locality) }) catch return .invalid_argument;
    return .ok;
}

pub export fn ig_stack_restore(builder: ?*capi.Builder, saved: ?*ir.Value) Status {
    const b = builder orelse return .invalid_argument;
    const value = saved orelse return .invalid_argument;
    if (!value.ty.isPtr()) return .invalid_argument;
    _ = b.fb.stackRestore(value) catch return .invalid_argument;
    return .ok;
}

pub export fn ig_va_start(builder: ?*capi.Builder, list: ?*ir.Value) Status {
    const b = builder orelse return .invalid_argument;
    const value = list orelse return .invalid_argument;
    if (!b.fb.func.variadic or !value.ty.isPtr()) return .invalid_argument;
    _ = b.fb.vaStart(value) catch return .invalid_argument;
    return .ok;
}

pub export fn ig_va_arg(builder: ?*capi.Builder, ty: ?*const types.Type, list: ?*ir.Value) ?*ir.Value {
    const b = builder orelse return null;
    const result = ty orelse return null;
    const value = list orelse return null;
    if (!value.ty.isPtr()) return null;
    return b.fb.vaArg(result, value) catch null;
}

pub export fn ig_va_arg_struct(
    builder: ?*capi.Builder,
    layout: ?*const ir.StructLayout,
    list: ?*ir.Value,
) ?*ir.Value {
    const b = builder orelse return null;
    const carried = layout orelse return null;
    const value = list orelse return null;
    if (!value.ty.isPtr() or !belongsTo(b.fb.func.module, carried)) return null;

    const ptr_ty = b.fb.func.module.ctx.typePtr(0) catch return null;
    const result = b.fb.vaArg(ptr_ty, value) catch return null;
    result.extra = .{ .param_abi = .{ .layout = carried } };
    return result;
}
