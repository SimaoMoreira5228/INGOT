const std = @import("std");
const ir = @import("../ir/mod.zig");
const debug = @import("../ir/debug.zig");
const capi = @import("mod.zig");

const Builder = capi.Builder;
const Status = capi.Status;
const TypeRef = debug.TypeRef;

const invalid_type: TypeRef = std.math.maxInt(TypeRef);
const unknown_count = std.math.maxInt(u64);

pub const Member = extern struct {
    name: ?[*:0]const u8,
    type: TypeRef,
    bit_size: u32,
    bit_offset: u64,
};

pub const Enumerator = extern struct {
    name: ?[*:0]const u8,
    value: i64,
};

pub const Variable = extern struct {
    name: ?[*:0]const u8,
    type: TypeRef,
    file: u32,
    line: u32,
    column: u32,
    scope: u32,
    parameter: u32,
    address: ?*ir.Value,
    symbol: ?[*:0]const u8,
};

fn optional(name: ?[*:0]const u8) []const u8 {
    return capi.cString(name) orelse "";
}

fn add(module: ?*ir.Module, ty: debug.Type) TypeRef {
    const m = module orelse return invalid_type;
    return m.debug.addType(m.ctx.alloc, ty) catch invalid_type;
}

pub export fn ig_debug_base_type(module: ?*ir.Module, name: ?[*:0]const u8, size: u32, encoding: c_int) TypeRef {
    const text = capi.cString(name) orelse return invalid_type;
    const byte = std.math.cast(u8, encoding) orelse return invalid_type;
    const kind = std.enums.fromInt(debug.Encoding, byte) orelse return invalid_type;
    return add(module, .{ .base = .{ .name = text, .size = size, .encoding = kind } });
}

pub export fn ig_debug_pointer_type(module: ?*ir.Module, pointee: TypeRef) TypeRef {
    return add(module, .{ .pointer = pointee });
}

pub export fn ig_debug_qualified_type(module: ?*ir.Module, qualifier: c_int, ty: TypeRef) TypeRef {
    const byte = std.math.cast(u8, qualifier) orelse return invalid_type;
    const kind = std.enums.fromInt(debug.Qualifier, byte) orelse return invalid_type;
    return add(module, .{ .qualified = .{ .qualifier = kind, .type = ty } });
}

pub export fn ig_debug_typedef(module: ?*ir.Module, name: ?[*:0]const u8, ty: TypeRef) TypeRef {
    const text = capi.cString(name) orelse return invalid_type;
    return add(module, .{ .typedef = .{ .name = text, .type = ty } });
}

pub export fn ig_debug_array_type(module: ?*ir.Module, element: TypeRef, count: u64, vector: c_int) TypeRef {
    return add(module, .{ .array = .{
        .element = element,
        .count = if (count == unknown_count) null else count,
        .vector = vector != 0,
    } });
}

pub export fn ig_debug_function_type(
    module: ?*ir.Module,
    result: TypeRef,
    params: ?[*]const TypeRef,
    count: usize,
    variadic: c_int,
    prototyped: c_int,
) TypeRef {
    const list: []const TypeRef = if (count == 0) &.{} else (params orelse return invalid_type)[0..count];
    return add(module, .{ .function = .{
        .result = result,
        .params = list,
        .variadic = variadic != 0,
        .prototyped = prototyped != 0,
    } });
}

pub export fn ig_debug_record_type(module: ?*ir.Module, name: ?[*:0]const u8, is_union: c_int) TypeRef {
    return add(module, .{ .record = .{ .name = optional(name), .is_union = is_union != 0 } });
}

pub export fn ig_debug_record_complete(
    module: ?*ir.Module,
    record: TypeRef,
    size: u64,
    members: ?[*]const Member,
    count: usize,
) Status {
    const m = module orelse return .invalid_argument;
    const found = m.debug.get(record) orelse return .invalid_argument;
    if (found.* != .record) return .invalid_argument;
    const described: []const Member = if (count == 0) &.{} else (members orelse return .invalid_argument)[0..count];

    const copies = m.ctx.alloc.alloc(debug.Member, count) catch return .out_of_memory;
    for (copies, described) |*copy, member| {
        copy.* = .{
            .name = m.ctx.alloc.dupe(u8, optional(member.name)) catch return .out_of_memory,
            .type = member.type,
            .bit_offset = member.bit_offset,
            .bit_size = member.bit_size,
        };
    }
    found.record.complete = true;
    found.record.size = size;
    found.record.members = copies;
    return .ok;
}

pub export fn ig_debug_enum_type(
    module: ?*ir.Module,
    name: ?[*:0]const u8,
    underlying: TypeRef,
    enumerators: ?[*]const Enumerator,
    count: usize,
) TypeRef {
    const m = module orelse return invalid_type;
    const described: []const Enumerator = if (count == 0)
        &.{}
    else
        (enumerators orelse return invalid_type)[0..count];
    const copies = m.ctx.alloc.alloc(debug.Enumerator, count) catch return invalid_type;
    for (copies, described) |*copy, enumerator| {
        copy.* = .{ .name = optional(enumerator.name), .value = enumerator.value };
    }
    return add(m, .{ .enumeration = .{
        .name = optional(name),
        .underlying = underlying,
        .enumerators = copies,
    } });
}

pub export fn ig_debug_global(
    module: ?*ir.Module,
    name: ?[*:0]const u8,
    ty: TypeRef,
    file: u32,
    line: u32,
    column: u32,
    symbol: ?[*:0]const u8,
) Status {
    const m = module orelse return .invalid_argument;
    const text = capi.cString(name) orelse return .invalid_argument;
    const linked = capi.cString(symbol) orelse return .invalid_argument;
    if (file >= m.source_files.items.len) return .invalid_argument;
    m.debug.addGlobal(m.ctx.alloc, .{
        .name = text,
        .type = ty,
        .loc = .{ .file = file, .line = line, .column = column },
        .symbol = linked,
    }) catch return .out_of_memory;
    return .ok;
}

pub export fn ig_func_set_debug(
    func: ?*ir.Function,
    result: TypeRef,
    file: u32,
    line: u32,
    column: u32,
    variadic: c_int,
    prototyped: c_int,
) Status {
    const f = func orelse return .invalid_argument;
    if (file >= f.module.source_files.items.len) return .invalid_argument;
    const loc = ir.SourceLoc{ .file = file, .line = line, .column = column };
    const described = f.describe(loc, result) catch return .out_of_memory;
    described.variadic = variadic != 0;
    described.prototyped = prototyped != 0;
    return .ok;
}

pub export fn ig_builder_debug_scope(
    builder: ?*Builder,
    parent: u32,
    file: u32,
    line: u32,
    column: u32,
) u32 {
    const b = builder orelse return invalid_type;
    const described = b.fb.func.debug orelse return invalid_type;
    return described.addScope(b.fb.alloc, .{
        .parent = parent,
        .loc = .{ .file = file, .line = line, .column = column },
    }) catch invalid_type;
}

pub export fn ig_builder_set_debug_scope(builder: ?*Builder, scope: u32) Status {
    const b = builder orelse return .invalid_argument;
    const described = b.fb.func.debug orelse return .invalid_argument;
    if (scope > described.scopes.items.len) return .invalid_argument;
    b.fb.setDebugScope(scope);
    return .ok;
}

pub export fn ig_builder_set_prologue(builder: ?*Builder, prologue: c_int) Status {
    const b = builder orelse return .invalid_argument;
    b.fb.prologue = prologue != 0;
    return .ok;
}

pub export fn ig_builder_debug_variable(builder: ?*Builder, variable: ?*const Variable) Status {
    const b = builder orelse return .invalid_argument;
    const found = variable orelse return .invalid_argument;
    const described = b.fb.func.debug orelse return .invalid_argument;
    const name = capi.cString(found.name) orelse return .invalid_argument;
    if (found.file >= b.fb.func.module.source_files.items.len) return .invalid_argument;

    var storage: debug.Storage = .none;
    if (found.address) |address| {
        if (address.op != .alloca) return .invalid_argument;
        storage = .{ .address = address };
    } else if (capi.cString(found.symbol)) |symbol| {
        storage = .{ .symbol = symbol };
    }
    described.addVariable(b.fb.alloc, .{
        .name = name,
        .type = found.type,
        .loc = .{ .file = found.file, .line = found.line, .column = found.column },
        .scope = found.scope,
        .parameter = found.parameter,
        .storage = storage,
    }) catch return .out_of_memory;
    return .ok;
}
