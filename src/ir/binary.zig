const std = @import("std");
const ir = @import("ir.zig");
const verifier = @import("verifier.zig");
const format = @import("binary_format.zig");
const fn_codec = @import("binary_function.zig");

pub fn encodeModule(gpa: std.mem.Allocator, module: *ir.Module) ![]u8 {
    if (module.functions.items.len > std.math.maxInt(u32)) return error.ModuleTooLarge;
    if (module.globals.items.len > std.math.maxInt(u32)) return error.ModuleTooLarge;
    if (module.alias_names.items.len > std.math.maxInt(u32)) return error.ModuleTooLarge;

    var writer = format.Writer.init(gpa);
    errdefer writer.deinit();

    var tmp_arena = std.heap.ArenaAllocator.init(gpa);
    defer tmp_arena.deinit();
    const tmp = tmp_arena.allocator();

    var tables = fn_codec.EncodeTables{
        .functions = std.AutoHashMap(*ir.Function, u32).init(tmp),
        .globals = std.AutoHashMap(*ir.Global, u32).init(tmp),
    };
    for (module.functions.items, 0..) |func, i| {
        try tables.functions.put(func, @intCast(i));
    }
    for (module.globals.items, 0..) |global, i| {
        try tables.globals.put(global, @intCast(i));
    }

    try writer.writeBytes(&format.magic);
    try writer.writeU32(format.version);
    const body_pos = try writer.beginSection();
    try writer.writeString(module.name);
    try encodeAliases(&writer, module);
    try encodeGlobals(&writer, module);
    try encodeFunctions(&writer, module, &tables);
    try writer.endSection(body_pos);
    return writer.toOwnedSlice();
}

fn encodeAliases(writer: *format.Writer, module: *ir.Module) !void {
    if (module.alias_names.items.len == 0) return error.InvalidAliasClass;
    if (module.alias_names.items[0].len != 0) return error.InvalidAliasClass;

    const section_pos = try writer.beginSection();
    try writer.writeCount(module.alias_names.items.len);
    for (module.alias_names.items) |name| {
        try writer.writeString(name);
    }
    try writer.endSection(section_pos);
}

fn encodeGlobals(writer: *format.Writer, module: *ir.Module) !void {
    const section_pos = try writer.beginSection();
    try writer.writeCount(module.globals.items.len);
    for (module.globals.items) |global| {
        try writer.writeU32(global.id);
        try writer.writeString(global.name);
        try writer.writeType(global.ty, 0);

        var flags: u8 = 0;
        if (global.is_extern) flags |= 1;
        if (global.is_const) flags |= 2;
        try writer.writeU8(flags);

        try writer.writeU32(global.alignment);
        if (global.init) |init_bytes| {
            try writer.writeU8(1);
            try writer.writeCount(init_bytes.len);
            try writer.writeBytes(init_bytes);
        } else {
            try writer.writeU8(0);
        }
    }
    try writer.endSection(section_pos);
}

fn encodeFunctions(
    writer: *format.Writer,
    module: *ir.Module,
    tables: *const fn_codec.EncodeTables,
) !void {
    const section_pos = try writer.beginSection();
    try writer.writeCount(module.functions.items.len);
    for (module.functions.items) |func| {
        const func_pos = try writer.beginSection();
        try fn_codec.encodeFunction(writer, func, tables);
        try writer.endSection(func_pos);
    }
    try writer.endSection(section_pos);
}

pub fn decodeModule(
    gpa: std.mem.Allocator,
    ctx: *ir.Context,
    bytes: []const u8,
) !*ir.Module {
    var reader = format.Reader.init(bytes);
    const magic_bytes = try reader.readBytes(format.magic.len);
    if (!std.mem.eql(u8, magic_bytes, &format.magic)) return error.InvalidMagic;

    const byte_version = try reader.readU32();
    if (byte_version != format.version) return error.UnsupportedVersion;
    var body_reader = try reader.readSection();
    try reader.expectEnd();

    var tmp_arena = std.heap.ArenaAllocator.init(gpa);
    defer tmp_arena.deinit();
    const tmp = tmp_arena.allocator();

    const module_name = try body_reader.readString();
    const module = try ctx.createModule(module_name);

    var alias_reader = try body_reader.readSection();
    try decodeAliases(&alias_reader, module);
    try alias_reader.expectEnd();

    var globals_reader = try body_reader.readSection();
    try decodeGlobals(&globals_reader, ctx, module);
    try globals_reader.expectEnd();

    var functions_reader = try body_reader.readSection();
    try decodeFunctions(&functions_reader, ctx, module, tmp);
    try functions_reader.expectEnd();
    try body_reader.expectEnd();

    try verifier.verifyModule(gpa, module);
    return module;
}

fn decodeAliases(reader: *format.Reader, module: *ir.Module) !void {
    const count = try reader.readCount(4);
    if (count == 0) return error.InvalidAliasClass;

    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const alias_name = try reader.readString();
        if (i == 0) {
            if (alias_name.len != 0) return error.InvalidAliasClass;
            continue;
        }
        const id = try module.aliasClass(alias_name);
        if (id != i) return error.InvalidAliasClass;
    }
}

fn decodeGlobals(
    reader: *format.Reader,
    ctx: *ir.Context,
    module: *ir.Module,
) !void {
    const count = try reader.readCount(26);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const global_id = try reader.readU32();
        const name = try reader.readString();
        const ty = try format.readType(reader, ctx, 0);

        const flags = try reader.readU8();
        if ((flags & ~@as(u8, 3)) != 0) return error.InvalidGlobalFlags;
        const alignment = try reader.readU32();

        const init_tag = try reader.readU8();
        var init: ?[]const u8 = null;
        if (init_tag == 1) {
            const init_len = try reader.readU32();
            const init_bytes = try reader.readBytes(init_len);
            init = try ctx.alloc.dupe(u8, init_bytes);
        } else if (init_tag != 0) {
            return error.InvalidInitTag;
        }

        const global = try module.createGlobal(name, ty, (flags & 1) != 0);
        global.id = global_id;
        global.is_const = (flags & 2) != 0;
        global.alignment = alignment;
        global.init = init;
    }
}

fn decodeFunctions(
    reader: *format.Reader,
    ctx: *ir.Context,
    module: *ir.Module,
    tmp: std.mem.Allocator,
) !void {
    const count = try reader.readCount(4);
    const slices = try tmp.alloc([]const u8, @as(usize, count));
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const section = try reader.readSection();
        slices[i] = section.bytes;
    }

    for (slices) |slice| {
        var header_reader = format.Reader.init(slice);
        const header = try fn_codec.readFunctionHeader(&header_reader, ctx);
        const func = try module.createFunction(header.name, header.cc, &.{}, header.ret_type);
        func.id = header.id;
        func.next_value_id = header.next_value_id;
        func.next_block_id = header.next_block_id;
    }

    for (slices, 0..) |slice, index| {
        var body_reader = format.Reader.init(slice);
        const func = module.functions.items[index];
        try fn_codec.decodeFunctionBody(&body_reader, module, func, tmp);
    }
}
