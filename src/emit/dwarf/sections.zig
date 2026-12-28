const std = @import("std");
const object_types = @import("../types.zig");
const die = @import("die.zig");
const type_dies = @import("type_dies.zig");

pub const DebugReloc = die.Reloc;

const tag = die.tag;
const at = die.at;
const Writer = die.Writer;

const Function = object_types.DebugFunction;
const Range = object_types.DebugRange;

const dw_op_const8u: u8 = 0x0e;
const dw_op_and: u8 = 0x1a;
const dw_op_plus_uconst: u8 = 0x23;
const dw_op_fbreg: u8 = 0x91;
const dw_op_call_frame_cfa: u8 = 0x9c;

const dw_ut_compile: u8 = 0x01;
const dw_lang_c11: u16 = 0x1d;
const producer: []const u8 = "INGOT 0.1.0";

fn writeCompileUnit(
    writer: *Writer,
    source_files: []const []const u8,
    text_len: ?u32,
    has_debug_line: bool,
) !void {
    writer.begin(tag.compile_unit);
    try writer.string(at.producer, producer);
    try writer.data2(at.language, dw_lang_c11);
    try writer.string(at.name, if (source_files.len > 0) source_files[0] else ".");
    try writer.string(at.comp_dir, ".");
    if (text_len) |length| {
        try writer.textAddress(at.low_pc, 0);
        try writer.data8(at.high_pc, length);
    }
    if (has_debug_line) try writer.lineOffset(at.stmt_list);
    try writer.end(true);
}

fn writeLocation(writer: *Writer, location: object_types.DebugLocation) !void {
    var bytes: std.ArrayList(u8) = .empty;
    switch (location) {
        .none => return,
        .symbol => |symbol| return writer.symbolAddress(at.location, symbol),
        .frame_offset => |offset| {
            try bytes.append(writer.alloc, dw_op_fbreg);
            try die.appendSleb(&bytes, writer.alloc, offset);
        },
        .realigned => |realigned| {
            try bytes.append(writer.alloc, dw_op_fbreg);
            try die.appendSleb(&bytes, writer.alloc, realigned.offset);
            try bytes.append(writer.alloc, dw_op_plus_uconst);
            try die.appendUleb(&bytes, writer.alloc, realigned.alignment - 1);
            try bytes.append(writer.alloc, dw_op_const8u);
            try die.appendInt(&bytes, writer.alloc, u64, ~@as(u64, realigned.alignment - 1));
            try bytes.append(writer.alloc, dw_op_and);
        },
    }
    try writer.expression(at.location, bytes.items);
}

fn writeVariable(writer: *Writer, variable: *const object_types.DebugVariable) !void {
    writer.begin(if (variable.parameter != 0) tag.formal_parameter else tag.variable);
    try writer.name(variable.name);
    try writer.typeRef(variable.type);
    try writer.declared(variable.file, variable.line, variable.column);
    try writeLocation(writer, variable.location);
    try writer.end(false);
}

fn parameterBefore(_: void, a: *const object_types.DebugVariable, b: *const object_types.DebugVariable) bool {
    return a.parameter < b.parameter;
}

// NOTE: a scope split into several ranges of code is described once for each, inside `window`.
fn writeScope(writer: *Writer, func: *const Function, scope: u32, window: Range) !void {
    for (func.variables) |*variable| {
        if (variable.scope == scope and variable.parameter == 0) try writeVariable(writer, variable);
    }
    for (func.scopes, 1..) |child, id| {
        if (child.parent != scope) continue;
        for (child.ranges) |range| {
            if (range.start < window.start or range.end > window.end) continue;
            writer.begin(tag.lexical_block);
            try writer.textAddress(at.low_pc, func.offset + range.start);
            try writer.data8(at.high_pc, range.end - range.start);
            try writer.end(true);
            try writeScope(writer, func, @intCast(id), range);
            try writer.endChildren();
        }
    }
}

fn writeSubprogram(writer: *Writer, func: *const Function) !void {
    writer.begin(tag.subprogram);
    if (func.external) try writer.flag(at.external);
    try writer.string(at.name, func.name);
    try writer.string(at.linkage_name, func.name);
    try writer.textAddress(at.low_pc, func.offset);
    try writer.data8(at.high_pc, func.size);
    try writer.expression(at.frame_base, &.{dw_op_call_frame_cfa});
    if (func.decl) |decl| try writer.declared(decl.file, decl.line, decl.column);
    if (func.prototyped) try writer.flag(at.prototyped);
    try writer.typeRef(func.result);
    try writer.end(true);

    var parameters: std.ArrayList(*const object_types.DebugVariable) = .empty;
    for (func.variables) |*variable| {
        if (variable.parameter != 0) try parameters.append(writer.alloc, variable);
    }
    std.mem.sort(*const object_types.DebugVariable, parameters.items, {}, parameterBefore);
    for (parameters.items) |parameter| {
        try writeVariable(writer, parameter);
    }
    if (func.variadic) {
        writer.begin(tag.unspecified_parameters);
        try writer.end(false);
    }
    try writeScope(writer, func, 0, .{ .start = 0, .end = func.size });
    try writer.endChildren();
}

fn writeGlobal(writer: *Writer, global: *const object_types.DebugGlobal) !void {
    writer.begin(tag.variable);
    try writer.name(global.name);
    try writer.typeRef(global.type);
    if (global.external) try writer.flag(at.external);
    try writer.declared(global.file, global.line, global.column);
    if (global.declaration) try writer.flag(at.declaration);
    if (global.located) try writer.symbolAddress(at.location, global.symbol);
    try writer.end(false);
}

pub fn build(
    alloc: std.mem.Allocator,
    debug: *const object_types.DebugInfo,
    source_files: []const []const u8,
    text_len: ?u32,
    has_debug_line: bool,
    out_info: *std.ArrayList(u8),
    out_abbrev: *std.ArrayList(u8),
    out_str: *std.ArrayList(u8),
) !?[]const DebugReloc {
    if (debug.functions.len == 0 and debug.types.len == 0 and source_files.len == 0) return null;

    var writer = Writer{
        .alloc = alloc,
        .info = out_info,
        .abbrev = out_abbrev,
        .str = out_str,
    };
    try out_str.append(alloc, 0);

    const unit_start = out_info.items.len;
    try die.appendInt(out_info, alloc, u32, 0);
    try die.appendInt(out_info, alloc, u16, 5);
    try out_info.appendSlice(alloc, &.{ dw_ut_compile, 8 });
    try writer.relocs.append(alloc, .{
        .offset = @intCast(out_info.items.len),
        .target = .debug_abbrev,
        .addend = 0,
        .address = false,
    });
    try die.appendInt(out_info, alloc, u32, 0);

    try writeCompileUnit(&writer, source_files, text_len, has_debug_line);
    const type_offsets = try type_dies.write(&writer, debug.types, unit_start);
    for (debug.globals) |*global| {
        try writeGlobal(&writer, global);
    }
    for (debug.functions) |*func| {
        try writeSubprogram(&writer, func);
    }
    try writer.endChildren();
    try out_abbrev.append(alloc, 0);
    writer.patchTypes(type_offsets);

    const unit_length = std.math.cast(u32, out_info.items.len - unit_start - 4) orelse return error.OutputTooLarge;
    std.mem.writeInt(u32, out_info.items[unit_start..][0..4], unit_length, .little);
    return writer.relocs.items;
}
