const std = @import("std");
const ir = @import("../mod.zig");
const verifier = @import("../verifier.zig");
const format = @import("format.zig");
const gc_binary = @import("gc.zig");
const fn_codec = @import("function.zig");
const struct_codec = @import("structs.zig");
const debug_codec = @import("debug.zig");

pub const KeyEncoder = struct {
    gpa: std.mem.Allocator,
    tmp_arena: std.heap.ArenaAllocator,
    tables: fn_codec.EncodeTables,
    prefix: []u8,

    pub fn init(self: *KeyEncoder, gpa: std.mem.Allocator, module: *ir.Module) !void {
        if (module.functions.items.len > std.math.maxInt(u32)) return error.ModuleTooLarge;
        if (module.globals.items.len > std.math.maxInt(u32)) return error.ModuleTooLarge;

        self.gpa = gpa;
        self.tmp_arena = std.heap.ArenaAllocator.init(gpa);
        errdefer self.tmp_arena.deinit();
        const tmp = self.tmp_arena.allocator();
        self.tables = .{
            .functions = std.AutoHashMap(*ir.Function, u32).init(tmp),
            .globals = std.AutoHashMap(*ir.Global, u32).init(tmp),
            .layouts = struct_codec.LayoutIndices.init(tmp),
        };
        for (module.functions.items, 0..) |item, i| {
            try self.tables.functions.put(item, @intCast(i));
        }
        for (module.globals.items, 0..) |item, i| {
            try self.tables.globals.put(item, @intCast(i));
        }

        var writer = format.Writer.init(gpa);
        errdefer writer.deinit();
        try writer.writeBytes(&format.magic);
        try writer.writeU32(format.version);
        try writer.writeString(module.name);
        try encodeContractSection(&writer, module.target_contract);
        try encodeSourceFiles(&writer, module);
        try debug_codec.encodeModule(&writer, module);
        try encodeCallConvs(&writer, module);
        try gc_binary.encodeStrategies(&writer, module);
        try encodeAliases(&writer, module);
        try struct_codec.encodeLayouts(&writer, module, &self.tables.layouts);
        try encodeGlobals(&writer, module);
        try encodeSymbolAliases(&writer, module);
        try encodeFunctionSignatures(&writer, module, &self.tables);
        self.prefix = try writer.toOwnedSlice();
    }

    pub fn deinit(self: *KeyEncoder) void {
        self.gpa.free(self.prefix);
        self.tmp_arena.deinit();
        self.* = undefined;
    }

    pub fn encodeFunction(self: *const KeyEncoder, writer: *format.Writer, func: *ir.Function) !void {
        try fn_codec.encodeFunction(writer, func, &self.tables);
    }
};

fn encodeFunctionSignatures(
    writer: *format.Writer,
    module: *ir.Module,
    tables: *const fn_codec.EncodeTables,
) !void {
    const section_pos = try writer.beginSection();
    try writer.writeCount(module.functions.items.len);
    for (module.functions.items) |func| {
        try fn_codec.encodeFunctionSignature(writer, func, tables);
    }
    try writer.endSection(section_pos);
}

pub fn encodeModule(gpa: std.mem.Allocator, module: *ir.Module) ![]u8 {
    return encodeModuleWithContract(gpa, module, module.target_contract);
}

pub fn encodeModuleWithContract(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    contract: ?ir.TargetContract,
) ![]u8 {
    if (module.functions.items.len > std.math.maxInt(u32)) return error.ModuleTooLarge;
    if (module.globals.items.len > std.math.maxInt(u32)) return error.ModuleTooLarge;
    if (module.alias_names.items.len > std.math.maxInt(u32)) return error.ModuleTooLarge;
    if (module.source_files.items.len > std.math.maxInt(u32)) return error.ModuleTooLarge;

    var writer = format.Writer.init(gpa);
    errdefer writer.deinit();

    var tmp_arena = std.heap.ArenaAllocator.init(gpa);
    defer tmp_arena.deinit();
    const tmp = tmp_arena.allocator();

    var tables = fn_codec.EncodeTables{
        .functions = std.AutoHashMap(*ir.Function, u32).init(tmp),
        .globals = std.AutoHashMap(*ir.Global, u32).init(tmp),
        .layouts = struct_codec.LayoutIndices.init(tmp),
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
    try encodeSourceFiles(&writer, module);
    try debug_codec.encodeModule(&writer, module);
    try encodeCallConvs(&writer, module);
    try gc_binary.encodeStrategies(&writer, module);
    try encodeAliases(&writer, module);
    try struct_codec.encodeLayouts(&writer, module, &tables.layouts);
    try encodeGlobals(&writer, module);
    try encodeSymbolAliases(&writer, module);
    try encodeFunctions(&writer, module, &tables);
    try encodeContractSection(&writer, contract);
    try writer.endSection(body_pos);
    return writer.toOwnedSlice();
}

fn encodeContractSection(writer: *format.Writer, contract: ?ir.TargetContract) !void {
    const section_pos = try writer.beginSection();
    if (contract) |value| {
        if (value.semantic_contract.len > 64 or value.object_format.len == 0 or value.object_format.len > 32) {
            return error.InvalidTargetContract;
        }
        try writer.writeU8(1);
        try writer.writeU8(@backingInt(value.arch));
        try writer.writeString(value.semantic_contract);
        try writer.writeString(value.object_format);
    } else {
        try writer.writeU8(0);
    }
    try writer.endSection(section_pos);
}

fn decodeContract(reader: *format.Reader, module: *ir.Module) !void {
    const tag = try reader.readU8();
    switch (tag) {
        0 => {},
        1 => {
            const arch_tag = try reader.readU8();
            if (arch_tag > @backingInt(ir.TargetArch.riscv64)) return error.InvalidTargetContract;
            const semantic = try reader.readString();
            if (semantic.len > 64) return error.InvalidTargetContract;
            const object_format = try reader.readString();
            if (object_format.len == 0 or object_format.len > 32) return error.InvalidTargetContract;
            module.target_contract = .{
                .semantic_contract = try module.ctx.alloc.dupe(u8, semantic),
                .arch = @fromBackingInt(@intCast(arch_tag)),
                .object_format = try module.ctx.alloc.dupe(u8, object_format),
            };
        },
        else => return error.InvalidTargetContract,
    }
}

fn writeStringList(writer: *format.Writer, list: []const []const u8) !void {
    try writer.writeCount(list.len);
    for (list) |item| {
        try writer.writeString(item);
    }
}

fn encodeSourceFiles(writer: *format.Writer, module: *ir.Module) !void {
    const section_pos = try writer.beginSection();
    try writer.writeCount(module.source_files.items.len);
    for (module.source_files.items) |path| {
        try writer.writeString(path);
    }
    try writer.endSection(section_pos);
}

fn decodeSourceFiles(reader: *format.Reader, module: *ir.Module) !void {
    const count = try reader.readCount(4);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const path = try reader.readString();
        const id = try module.addSourceFile(path);
        if (id != i) return error.DuplicateSourceFile;
    }
}

fn encodeCallConvs(writer: *format.Writer, module: *ir.Module) !void {
    const section_pos = try writer.beginSection();
    try writer.writeCount(module.callconvs.items.len);
    for (module.callconvs.items) |desc| {
        try writer.writeString(desc.name);
        try writer.writeU8(@backingInt(desc.target));
        try writeStringList(writer, desc.args);
        try writeStringList(writer, desc.fp_args);
        try writeStringList(writer, desc.returns);
        try writeStringList(writer, desc.preserved);
        try writer.writeU32(desc.stack_align);
        try writer.writeBool(desc.red_zone);
    }
    try writer.endSection(section_pos);
}

fn readStringList(reader: *format.Reader, tmp: std.mem.Allocator) ![]const []const u8 {
    const count = try reader.readCount(4);
    if (count == 0) return &.{};
    const list = try tmp.alloc([]const u8, @as(usize, count));
    for (list) |*slot| {
        slot.* = try reader.readString();
    }
    return list;
}

fn decodeCallConvs(
    reader: *format.Reader,
    module: *ir.Module,
    tmp: std.mem.Allocator,
) !void {
    const count = try reader.readCount(26);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const name = try reader.readString();
        const target_tag = try reader.readU8();
        if (target_tag > @backingInt(ir.TargetArch.riscv64)) return error.InvalidTargetArch;
        const target: ir.TargetArch = @fromBackingInt(@intCast(target_tag));
        const args = try readStringList(reader, tmp);
        const fp_args = try readStringList(reader, tmp);
        const returns = try readStringList(reader, tmp);
        const preserved = try readStringList(reader, tmp);
        const stack_align = try reader.readU32();
        const red_zone = try reader.readBool();
        _ = try module.addCallConv(.{
            .name = name,
            .target = target,
            .args = args,
            .fp_args = fp_args,
            .returns = returns,
            .preserved = preserved,
            .stack_align = stack_align,
            .red_zone = red_zone,
        });
    }
}

fn encodeAliases(writer: *format.Writer, module: *ir.Module) !void {
    if (module.alias_names.items.len == 0) return error.InvalidAliasClass;
    if (module.alias_names.items[0].len != 0) return error.InvalidAliasClass;
    if (module.alias_parents.items.len != module.alias_names.items.len) return error.InvalidAliasClass;
    if (module.alias_parents.items[0] != 0) return error.InvalidAliasClass;

    const section_pos = try writer.beginSection();
    try writer.writeCount(module.alias_names.items.len);
    for (module.alias_names.items, 0..) |name, id| {
        const parent = module.alias_parents.items[id];
        if (id > 0 and parent >= id) return error.InvalidAliasClass;
        try writer.writeString(name);
        try writer.writeU32(parent);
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
        flags |= @as(u8, @backingInt(global.linkage)) << 2;
        try writer.writeU8((flags) | @as(u8, @intFromBool(global.thread_local)) << 4);

        try writer.writeU8(@backingInt(global.visibility));
        try writer.writeOptionalString(global.section);

        try writer.writeU32(global.alignment);
        if (global.init) |init_bytes| {
            try writer.writeU8(1);
            try writer.writeCount(init_bytes.len);
            try writer.writeBytes(init_bytes);
        } else {
            try writer.writeU8(0);
        }

        try writer.writeCount(global.relocs.len);
        for (global.relocs) |reloc| {
            try writer.writeU32(reloc.offset);
            try writer.writeString(reloc.symbol);
            try writer.writeU64(@bitCast(reloc.addend));
        }
    }
    try writer.endSection(section_pos);
}

fn encodeSymbolAliases(writer: *format.Writer, module: *ir.Module) !void {
    const section_pos = try writer.beginSection();
    try writer.writeCount(module.symbol_aliases.count());
    for (module.symbol_aliases.values()) |alias| {
        try writer.writeString(alias.name);
        try writer.writeString(alias.target);
        try writer.writeU8(@backingInt(alias.linkage));
        try writer.writeU8(@backingInt(alias.visibility));
    }
    try writer.endSection(section_pos);
}

fn decodeSymbolAliases(reader: *format.Reader, module: *ir.Module) !void {
    const count = try reader.readCount(10);
    for (0..count) |_| {
        const name = try reader.readString();
        const target = try reader.readString();
        const linkage = std.enums.fromInt(ir.Linkage, try reader.readU8()) orelse return error.InvalidLinkage;
        const visibility = std.enums.fromInt(ir.Visibility, try reader.readU8()) orelse
            return error.InvalidVisibility;
        try ir.symbol_alias.add(module, .{
            .name = name,
            .target = target,
            .linkage = linkage,
            .visibility = visibility,
        });
    }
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

    var files_reader = try body_reader.readSection();
    try decodeSourceFiles(&files_reader, module);
    try files_reader.expectEnd();

    try debug_codec.decodeModule(&body_reader, module, tmp);

    var cc_reader = try body_reader.readSection();
    try decodeCallConvs(&cc_reader, module, tmp);

    var gc_reader = try body_reader.readSection();
    try gc_binary.decodeStrategies(&gc_reader, module);
    try cc_reader.expectEnd();

    var alias_reader = try body_reader.readSection();
    try decodeAliases(&alias_reader, module);
    try alias_reader.expectEnd();

    var layouts_reader = try body_reader.readSection();
    try struct_codec.decodeLayouts(&layouts_reader, ctx, module, tmp);
    try layouts_reader.expectEnd();

    var globals_reader = try body_reader.readSection();
    try decodeGlobals(&globals_reader, ctx, module);
    try globals_reader.expectEnd();

    var symbol_alias_reader = try body_reader.readSection();
    try decodeSymbolAliases(&symbol_alias_reader, module);
    try symbol_alias_reader.expectEnd();

    var functions_reader = try body_reader.readSection();
    try decodeFunctions(&functions_reader, module, tmp);
    try functions_reader.expectEnd();
    if (!body_reader.atEnd()) {
        var contract_reader = try body_reader.readSection();
        try decodeContract(&contract_reader, module);
        try contract_reader.expectEnd();
    }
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
        const parent = try reader.readU32();
        if (i == 0) {
            if (alias_name.len != 0 or parent != 0) return error.InvalidAliasClass;
            continue;
        }
        if (parent >= i) return error.InvalidAliasClass;
        const id = module.addAliasClassWithParent(alias_name, parent) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidAliasClass => return error.InvalidAliasClass,
        };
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
        const linkage_tag = (flags >> 2) & 3;
        if (flags >> 5 != 0) return error.InvalidGlobalFlags;
        if (linkage_tag > @backingInt(ir.Linkage.weak)) return error.InvalidGlobalFlags;
        const visibility_tag = try reader.readU8();
        if (visibility_tag > @backingInt(ir.Visibility.protected)) return error.InvalidGlobalFlags;
        const section = try reader.readOptionalString();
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
        global.thread_local = (flags & 16) != 0;
        global.linkage = @fromBackingInt(@intCast(linkage_tag));
        global.visibility = @fromBackingInt(@intCast(visibility_tag));
        global.section = if (section) |section_name| try ctx.alloc.dupe(u8, section_name) else null;

        const reloc_count = try reader.readCount(16);
        var reloc_index: u32 = 0;
        while (reloc_index < reloc_count) : (reloc_index += 1) {
            const offset = try reader.readU32();
            const symbol = try reader.readString();
            const addend: i64 = @bitCast(try reader.readU64());
            try global.addReloc(.{ .offset = offset, .symbol = symbol, .addend = addend });
        }
        global.alignment = alignment;
        global.init = init;
    }
}

fn decodeFunctions(
    reader: *format.Reader,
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
        const header = try fn_codec.readFunctionHeader(&header_reader, module);
        const func = try module.createFunction(header.name, header.cc, &.{}, header.ret_type);
        func.id = header.id;
        func.next_value_id = header.next_value_id;
        func.next_block_id = header.next_block_id;
        func.gc_strategy = header.gc_strategy;
        func.linkage = header.linkage;
        func.visibility = header.visibility;
        func.ret_layout = header.ret_layout;
        func.variadic = header.variadic;
        func.inlining = header.inlining;
        func.features = header.features;
        func.used = header.used;
        func.section = header.section;
    }

    for (slices, 0..) |slice, index| {
        var body_reader = format.Reader.init(slice);
        const func = module.functions.items[index];
        try fn_codec.decodeFunctionBody(&body_reader, module, func, tmp);
    }
}
