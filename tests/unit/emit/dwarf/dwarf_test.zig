const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const object = @import("../../../../src/emit/mod.zig");
const object_types = @import("../../../../src/emit/types.zig");
const codegen = @import("../../../../src/backend/x86_64/mod.zig");
const debug_info = @import("../../../../src/emit/dwarf/debug_info.zig");
const reader = @import("dwarf_reader.zig");

const debug_source =
    \\file @0 "src/foo.c"
    \\debug_type 1 base "long" 8 signed
    \\debug_type 2 pointer 1
    \\debug_global "total" 1 @total loc 0:5:6
    \\global @total: i64 = 0
    \\func @work(%a: i64, %b: i64) -> i64 {
    \\debug_function 1 loc 0:10:3 prototyped
    \\debug_scope 1 in 0 loc 0:13:3
    \\debug_variable "a" 1 loc 0:10:13 parameter 1 %pa
    \\debug_variable "b" 1 loc 0:10:21 parameter 2 %pb
    \\debug_variable "slot" 1 loc 0:11:8 %slot
    \\debug_variable "sum" 1 loc 0:13:10 in 1 %sum
    \\entry:
    \\  %pa = alloca.i64, align 8, loc 0:10:3
    \\  %pb = alloca.i64, align 8, loc 0:10:3
    \\  %slot = alloca.i64, align 8, loc 0:10:3
    \\  %sum = alloca.i64, align 8, loc 0:10:3
    \\  store.i64 %pa, %a, align 8, loc 0:10:13
    \\  store.i64 %pb, %b, align 8, loc 0:10:21
    \\  store.i64 %slot, %a, align 8, loc 0:11:3
    \\  %v = load.i64 %slot, align 8, volatile, loc 0:12:3
    \\  %s = add.i64 %v, %b, loc 0:13:5 scope 1
    \\  store.i64 %sum, %s, align 8, loc 0:13:10 scope 1
    \\  ret %s, loc 0:14:3
    \\}
    \\func @leaf(%x: i64) -> i64 {
    \\debug_function 1 loc 0:20:3 prototyped
    \\debug_variable "x" 1 loc 0:20:13 parameter 1 %px
    \\debug_variable "one" 1 loc 0:20:8 %slot
    \\entry:
    \\  %px = alloca.i64, align 8, loc 0:20:3
    \\  %slot = alloca.i64, align 8, loc 0:20:3
    \\  store.i64 %px, %x, align 8, loc 0:20:13
    \\  %one = const.i64 1, loc 0:20:3
    \\  store.i64 %slot, %one, align 8, loc 0:20:8
    \\  %r = add.i64 %x, %one, loc 0:21:3
    \\  ret %r, loc 0:22:3
    \\}
    \\func @caller(%x: i64) -> i64 {
    \\debug_function 1 loc 0:30:3 prototyped
    \\debug_variable "x" 1 loc 0:30:15 parameter 1 %slot
    \\debug_variable "where" 2 loc 0:32:9 %where
    \\entry:
    \\  %slot = alloca.i64, align 8, loc 0:30:3
    \\  %where = alloca.ptr, align 8, loc 0:30:3
    \\  store.i64 %slot, %x, align 8, loc 0:31:3
    \\  store.ptr %where, %slot, align 8, loc 0:32:9
    \\  %v = load.i64 %slot, align 8, loc 0:32:3
    \\  %r = call.i64 @leaf(%v), loc 0:33:3
    \\  ret %r, loc 0:34:3
    \\}
    \\
;

const toolAvailable = reader.toolAvailable;
const runTool = reader.runTool;
const findSection = reader.findSection;
const sectionBytes = reader.sectionBytes;
const sectionHeader = reader.sectionHeader;

fn readU16(bytes: []const u8, offset: usize) u16 {
    return reader.readInt(u16, bytes, offset);
}

fn readU32(bytes: []const u8, offset: usize) u32 {
    return reader.readInt(u32, bytes, offset);
}

fn debugStringOffset(str_bytes: []const u8, needle: []const u8) ?u32 {
    const position = std.mem.indexOf(u8, str_bytes, needle) orelse return null;
    if (position > 0 and str_bytes[position - 1] != 0) return null;
    if (position + needle.len >= str_bytes.len) return null;
    if (str_bytes[position + needle.len] != 0) return null;
    return @intCast(position);
}

test "x86-64 debug lines match emitted offsets and leave text unchanged" {
    const alloc = std.testing.allocator;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, debug_source);

    const plain = try codegen.compileModule(alloc, module, .{ .opt_level = 1 });
    defer freeCompiled(alloc, plain);
    const debug = try codegen.compileModule(alloc, module, .{ .opt_level = 1, .debug_info = true });
    defer freeCompiled(alloc, debug);

    try std.testing.expectEqualSlices(u8, plain.text, debug.text);
    try std.testing.expectEqual(@as(usize, 0), plain.debug_lines.len);
    try std.testing.expectEqual(@as(usize, 0), plain.source_files.len);
    try std.testing.expect(debug.debug_lines.len > 0);
    try std.testing.expectEqual(@as(usize, 1), debug.source_files.len);
    try std.testing.expectEqualStrings("src/foo.c", debug.source_files[0]);

    var previous: u32 = 0;
    for (debug.debug_lines, 0..) |line, index| {
        try std.testing.expect(line.file == 0);
        try std.testing.expect(line.line >= 10 and line.line <= 34);
        try std.testing.expect(line.offset < debug.text.len);
        if (index > 0) try std.testing.expect(line.offset > previous);
        previous = line.offset;
    }

    const plain_obj = try object.emitObjectBytes(alloc, module, .{ .opt_level = 1 });
    defer alloc.free(plain_obj);
    const debug_obj = try object.emitObjectBytes(alloc, module, .{ .opt_level = 1, .debug_info = true });
    defer alloc.free(debug_obj);

    try std.testing.expect(findSection(plain_obj, ".eh_frame") != null);
    try std.testing.expect(findSection(plain_obj, ".debug_line") == null);
    try std.testing.expect(findSection(plain_obj, ".debug_info") == null);
    try std.testing.expect(findSection(plain_obj, ".debug_abbrev") == null);
    try std.testing.expect(findSection(plain_obj, ".debug_str") == null);
    try std.testing.expect(findSection(debug_obj, ".eh_frame") != null);
    try std.testing.expect(findSection(debug_obj, ".rela.eh_frame") != null);
    try std.testing.expect(findSection(debug_obj, ".debug_line") != null);
    try std.testing.expect(findSection(debug_obj, ".rela.debug_line") != null);
    try std.testing.expect(findSection(debug_obj, ".debug_info") != null);
    try std.testing.expect(findSection(debug_obj, ".debug_abbrev") != null);
    try std.testing.expect(findSection(debug_obj, ".debug_str") != null);
    try std.testing.expect(findSection(debug_obj, ".rela.debug_info") != null);

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "debug.o", .data = debug_obj });
    const object_path = try tmp.dir.realPathFileAlloc(io, "debug.o", alloc);
    defer alloc.free(object_path);

    if (try toolAvailable(io, &.{ "readelf", "--version" })) {
        const frames = try runTool(alloc, io, &.{ "readelf", "--debug-dump=frames", object_path });
        defer alloc.free(frames);
        try std.testing.expect(std.mem.indexOf(u8, frames, "CIE") != null);
        try std.testing.expect(std.mem.indexOf(u8, frames, "FDE") != null);
        try std.testing.expect(std.mem.indexOf(u8, frames, "DW_CFA_def_cfa") != null);

        const lines = try runTool(alloc, io, &.{ "readelf", "--debug-dump=decodedline", object_path });
        defer alloc.free(lines);
        try std.testing.expect(std.mem.indexOf(u8, lines, "src/foo.c") != null);

        const relocs = try runTool(alloc, io, &.{ "readelf", "-r", object_path });
        defer alloc.free(relocs);
        try std.testing.expect(std.mem.indexOf(u8, relocs, "R_X86_64_PC32") != null);
        try std.testing.expect(std.mem.indexOf(u8, relocs, "R_X86_64_64") != null);
    }

    if (try toolAvailable(io, &.{ "llvm-dwarfdump", "--version" })) {
        const frames = try runTool(alloc, io, &.{ "llvm-dwarfdump", "--eh-frame", object_path });
        defer alloc.free(frames);
        try std.testing.expect(std.mem.indexOf(u8, frames, "CIE") != null);
        try std.testing.expect(std.mem.indexOf(u8, frames, "FDE") != null);
        try std.testing.expect(std.mem.indexOf(u8, frames, "DW_CFA_def_cfa_offset") != null);

        const lines = try runTool(alloc, io, &.{ "llvm-dwarfdump", "--debug-line", object_path });
        defer alloc.free(lines);
        try std.testing.expect(std.mem.indexOf(u8, lines, "src/foo.c") != null);
        try std.testing.expect(std.mem.indexOf(u8, lines, "version: 5") != null);
    }
}

test "x86-64 debug info describes units, functions, parameters, and types" {
    const alloc = std.testing.allocator;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, debug_source);

    const compiled = try codegen.compileModule(alloc, module, .{ .debug_info = true });
    defer freeCompiled(alloc, compiled);

    const expected_functions = [_]struct {
        name: []const u8,
        line: u32,
        params: usize,
        locals: usize,
    }{
        .{ .name = "work", .line = 10, .params = 2, .locals = 2 },
        .{ .name = "leaf", .line = 20, .params = 1, .locals = 1 },
        .{ .name = "caller", .line = 30, .params = 1, .locals = 1 },
    };
    try std.testing.expectEqual(expected_functions.len, compiled.debug.functions.len);
    for (expected_functions, compiled.debug.functions) |expected, func| {
        try std.testing.expectEqualStrings(expected.name, func.name);
        const decl = func.decl orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u32, 0), decl.file);
        try std.testing.expectEqual(expected.line, decl.line);
        try std.testing.expectEqual(@as(u32, 3), decl.column);
        try std.testing.expectEqual(@as(ir.debug.TypeRef, 1), func.result);
        try std.testing.expect(func.prototyped);

        var params: usize = 0;
        var locals: usize = 0;
        for (func.variables) |variable| {
            try std.testing.expect(variable.name.len != 0);
            try std.testing.expect(variable.type != ir.debug.void_type);
            try std.testing.expect(variable.location == .frame_offset);
            if (variable.parameter == 0) {
                locals += 1;
                continue;
            }
            params += 1;
        }
        try std.testing.expectEqual(expected.params, params);
        try std.testing.expectEqual(expected.locals, locals);
    }

    const work = compiled.debug.functions[0];
    try std.testing.expectEqual(@as(usize, 1), work.scopes.len);
    try std.testing.expectEqual(@as(usize, 1), work.scopes[0].ranges.len);
    try std.testing.expect(work.scopes[0].ranges[0].start < work.scopes[0].ranges[0].end);
    try std.testing.expect(work.scopes[0].ranges[0].end <= work.size);

    try std.testing.expectEqual(@as(usize, 2), compiled.debug.types.len);
    try std.testing.expectEqualStrings("long", compiled.debug.types[0].base.name);
    try std.testing.expectEqual(@as(u32, 8), compiled.debug.types[0].base.size);
    try std.testing.expectEqual(ir.debug.Encoding.signed, compiled.debug.types[0].base.encoding);
    try std.testing.expectEqual(@as(ir.debug.TypeRef, 1), compiled.debug.types[1].pointer);
    try std.testing.expectEqual(@as(usize, 1), compiled.debug.globals.len);
    try std.testing.expect(compiled.debug.globals[0].located);
    try std.testing.expectEqualStrings("total", compiled.debug.globals[0].symbol);

    const plain_obj = try object.emitObjectBytes(alloc, module, .{});
    defer alloc.free(plain_obj);
    const debug_obj = try object.emitObjectBytes(alloc, module, .{ .debug_info = true });
    defer alloc.free(debug_obj);

    const plain_text = sectionBytes(plain_obj, ".text").?;
    const debug_text = sectionBytes(debug_obj, ".text").?;
    try std.testing.expectEqualSlices(u8, plain_text, debug_text);
    try std.testing.expect(findSection(plain_obj, ".debug_info") == null);
    try std.testing.expect(findSection(plain_obj, ".debug_abbrev") == null);
    try std.testing.expect(findSection(plain_obj, ".debug_str") == null);

    const info_index = findSection(debug_obj, ".debug_info").?;
    const info_bytes = sectionBytes(debug_obj, ".debug_info").?;
    try std.testing.expectEqual(@as(u16, 5), readU16(info_bytes, 4));
    try std.testing.expectEqual(@as(u8, 1), info_bytes[6]);
    try std.testing.expectEqual(@as(u8, 8), info_bytes[7]);
    try std.testing.expectEqual(@as(u32, 0), readU32(info_bytes, 8));
    try std.testing.expectEqual(info_bytes.len, @as(usize, readU32(info_bytes, 0)) + 4);

    const str_bytes = sectionBytes(debug_obj, ".debug_str").?;
    try std.testing.expectEqual(@as(u8, 0), str_bytes[0]);
    try std.testing.expect(debugStringOffset(str_bytes, "INGOT 0.1.0") != null);
    const producer_off = debugStringOffset(str_bytes, "INGOT 0.1.0").?;
    const file_off = debugStringOffset(str_bytes, "src/foo.c").?;
    const work_off = debugStringOffset(str_bytes, "work").?;
    const long_off = debugStringOffset(str_bytes, "long").?;

    const rela_index = findSection(debug_obj, ".rela.debug_info").?;
    const rela_header = sectionHeader(debug_obj, rela_index);
    try std.testing.expectEqual(@as(u32, 4), rela_header.section_type);
    try std.testing.expectEqual(@as(u64, 0x40), rela_header.flags);
    try std.testing.expectEqual(@as(u64, 24), rela_header.entsize);
    try std.testing.expectEqual(info_index, @as(usize, @intCast(rela_header.info)));
    try std.testing.expectEqual(findSection(debug_obj, ".symtab").?, @as(usize, @intCast(rela_header.link)));
    try std.testing.expectEqual(@as(usize, 0), rela_header.size % 24);

    var address_count: usize = 0;
    var global_count: usize = 0;
    var function_mask: u32 = 0;
    var saw_zero_addr = false;
    var saw_zero32 = false;
    var saw_producer = false;
    var saw_file = false;
    var saw_work = false;
    var saw_long = false;
    for (0..rela_header.size / 24) |entry_index| {
        const rela = reader.relocation(debug_obj, rela_index, entry_index);
        try std.testing.expect(rela.offset < info_bytes.len);
        if (rela.rel_type == 1) {
            const symbol = reader.symbolName(debug_obj, rela.symbol);
            if (symbol.len != 0) {
                try std.testing.expectEqualStrings("total", symbol);
                global_count += 1;
                continue;
            }
            address_count += 1;
            if (rela.addend == 0) saw_zero_addr = true;
            for (compiled.functions, 0..) |func, func_index| {
                if (rela.addend == @as(i64, func.offset)) {
                    function_mask |= @as(u32, 1) << @intCast(func_index);
                }
            }
            continue;
        }
        try std.testing.expectEqual(@as(u32, 10), rela.rel_type);
        if (rela.addend == 0) saw_zero32 = true;
        if (rela.addend == @as(i64, producer_off)) saw_producer = true;
        if (rela.addend == @as(i64, file_off)) saw_file = true;
        if (rela.addend == @as(i64, work_off)) saw_work = true;
        if (rela.addend == @as(i64, long_off)) saw_long = true;
    }
    // NOTE: the unit, each function and the one lexical block begin somewhere in the text.
    try std.testing.expectEqual(compiled.functions.len + 2, address_count);
    try std.testing.expectEqual(@as(usize, 1), global_count);
    try std.testing.expectEqual((@as(u32, 1) << @intCast(compiled.functions.len)) - 1, function_mask);
    try std.testing.expect(saw_zero_addr);
    try std.testing.expect(saw_zero32);
    try std.testing.expect(saw_producer);
    try std.testing.expect(saw_file);
    try std.testing.expect(saw_work);
    try std.testing.expect(saw_long);
    try std.testing.expect(info_index != rela_index);

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "info.o", .data = debug_obj });
    const object_path = try tmp.dir.realPathFileAlloc(io, "info.o", alloc);
    defer alloc.free(object_path);

    if (try toolAvailable(io, &.{ "readelf", "--version" })) {
        const info = try runTool(alloc, io, &.{ "readelf", "--debug-dump=info", object_path });
        defer alloc.free(info);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_TAG_compile_unit") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "INGOT 0.1.0") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "src/foo.c") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_AT_stmt_list") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_TAG_subprogram") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "work") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "leaf") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "caller") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_TAG_base_type") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "long") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_TAG_formal_parameter") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_TAG_variable") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_AT_location") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_AT_decl_file") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_AT_decl_line") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_TAG_pointer_type") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_TAG_lexical_block") != null);

        const relocs = try runTool(alloc, io, &.{ "readelf", "-r", object_path });
        defer alloc.free(relocs);
        try std.testing.expect(std.mem.indexOf(u8, relocs, "R_X86_64_64") != null);
        try std.testing.expect(std.mem.indexOf(u8, relocs, "R_X86_64_32") != null);
        try std.testing.expect(std.mem.indexOf(u8, relocs, ".debug_abbrev") != null);
        try std.testing.expect(std.mem.indexOf(u8, relocs, ".debug_str") != null);
        try std.testing.expect(std.mem.indexOf(u8, relocs, ".debug_line") != null);

        const lines = try runTool(alloc, io, &.{ "readelf", "--debug-dump=decodedline", object_path });
        defer alloc.free(lines);
        try std.testing.expect(std.mem.indexOf(u8, lines, "src/foo.c") != null);
    }

    if (try toolAvailable(io, &.{ "llvm-dwarfdump", "--version" })) {
        const info = try runTool(alloc, io, &.{ "llvm-dwarfdump", "--debug-info", object_path });
        defer alloc.free(info);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_UT_compile") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "INGOT 0.1.0") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "src/foo.c") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_AT_stmt_list\t(0x00000000)") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_TAG_subprogram") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "work") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "leaf") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "caller") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_TAG_base_type") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_ATE_signed") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_TAG_formal_parameter") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_TAG_variable") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_AT_location") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_AT_decl_file") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_AT_decl_line") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_TAG_pointer_type") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_TAG_lexical_block") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_OP_fbreg") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_OP_addr") != null);

        const verify = try runTool(alloc, io, &.{ "llvm-dwarfdump", "--verify", object_path });
        defer alloc.free(verify);
        try std.testing.expect(std.mem.indexOf(u8, verify, "No errors.") != null);

        const lines = try runTool(alloc, io, &.{ "llvm-dwarfdump", "--debug-line", object_path });
        defer alloc.free(lines);
        try std.testing.expect(std.mem.indexOf(u8, lines, "version: 5") != null);
        try std.testing.expect(std.mem.indexOf(u8, lines, "src/foo.c") != null);
    }
}

test "debug info emits without source files or line table" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const source =
        \\func @ping(%x: i32) -> i32 {
        \\entry:
        \\  ret %x
        \\}
        \\
    ;
    const module = try text.parseModule(alloc, &ctx, source);
    const obj = try object.emitObjectBytes(alloc, module, .{ .debug_info = true });
    defer alloc.free(obj);

    try std.testing.expect(findSection(obj, ".debug_line") == null);
    try std.testing.expect(findSection(obj, ".debug_info") != null);
    try std.testing.expect(findSection(obj, ".debug_abbrev") != null);
    try std.testing.expect(findSection(obj, ".debug_str") != null);
    try std.testing.expect(findSection(obj, ".rela.debug_info") != null);

    const info_bytes = sectionBytes(obj, ".debug_info").?;
    try std.testing.expectEqual(@as(u16, 5), readU16(info_bytes, 4));
    try std.testing.expectEqual(info_bytes.len, @as(usize, readU32(info_bytes, 0)) + 4);

    const rela_index = findSection(obj, ".rela.debug_info").?;
    const rela_header = sectionHeader(obj, rela_index);
    var saw_address = false;
    var saw_abs32 = false;
    for (0..rela_header.size / 24) |entry_index| {
        const rela = reader.relocation(obj, rela_index, entry_index);
        if (rela.rel_type == 1) saw_address = true;
        if (rela.rel_type == 10) saw_abs32 = true;
    }
    try std.testing.expect(saw_address);
    try std.testing.expect(saw_abs32);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "plain.o", .data = obj });
    const object_path = try tmp.dir.realPathFileAlloc(io, "plain.o", alloc);
    defer alloc.free(object_path);

    if (try toolAvailable(io, &.{ "llvm-dwarfdump", "--version" })) {
        const verify = try runTool(alloc, io, &.{ "llvm-dwarfdump", "--verify", object_path });
        defer alloc.free(verify);
        try std.testing.expect(std.mem.indexOf(u8, verify, "No errors.") != null);
        const info = try runTool(alloc, io, &.{ "llvm-dwarfdump", "--debug-info", object_path });
        defer alloc.free(info);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_TAG_subprogram") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "ping") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_AT_stmt_list") == null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_TAG_formal_parameter") == null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_TAG_base_type") == null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_AT_location") == null);
    }
}

test "x86-64 debug object links and runs" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    if (!try toolAvailable(io, &.{ "gcc", "--version" })) return;

    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, debug_source);
    const obj = try object.emitObjectBytes(alloc, module, .{ .debug_info = true });
    defer alloc.free(obj);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "case.o", .data = obj });
    const harness =
        \\long work(long a, long b);
        \\long caller(long x);
        \\int main(void) {
        \\    return work(2, 40) == 42 && caller(5) == 6 ? 0 : 1;
        \\}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "harness.c", .data = harness });
    const object_path = try tmp.dir.realPathFileAlloc(io, "case.o", alloc);
    defer alloc.free(object_path);
    const harness_path = try tmp.dir.realPathFileAlloc(io, "harness.c", alloc);
    defer alloc.free(harness_path);
    const exe_path = try std.fmt.allocPrint(alloc, "{s}.exe", .{object_path});
    defer alloc.free(exe_path);

    const link = try std.process.run(alloc, io, .{
        .argv = &.{ "gcc", "-no-pie", "-Wl,-z,noexecstack", object_path, harness_path, "-o", exe_path },
    });
    defer alloc.free(link.stdout);
    defer alloc.free(link.stderr);
    if (!link.term.success()) {
        std.debug.print("debug link failed: {s}\n", .{link.stderr});
        return error.TestUnexpectedResult;
    }

    const run = try std.process.run(alloc, io, .{ .argv = &.{exe_path} });
    defer alloc.free(run.stdout);
    defer alloc.free(run.stderr);
    try std.testing.expect(run.term.success());
}

test "aarch64 and riscv64 unwind and line sections parse with external tools" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    if (!try toolAvailable(io, &.{ "readelf", "--version" })) return;

    const cases = [_]struct {
        arch: object_types.Arch,
        reloc: []const u8,
        address_type: u32,
        abs32_type: u32,
        address_reloc: []const u8,
        abs32_reloc: []const u8,
    }{
        .{
            .arch = .aarch64,
            .reloc = "R_AARCH64_PREL32",
            .address_type = 257,
            .abs32_type = 258,
            .address_reloc = "R_AARCH64_ABS64",
            .abs32_reloc = "R_AARCH64_ABS32",
        },
        .{
            .arch = .riscv64,
            .reloc = "R_RISCV_32_PCREL",
            .address_type = 2,
            .abs32_type = 1,
            .address_reloc = "R_RISCV_64",
            .abs32_reloc = "R_RISCV_32",
        },
    };

    for (cases) |case| {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const module = try text.parseModule(alloc, &ctx, debug_source);
        const obj = try object.emitObjectBytesForArchFormat(
            alloc,
            module,
            .{ .debug_info = true },
            case.arch,
            .elf,
        );
        defer alloc.free(obj);

        try std.testing.expect(findSection(obj, ".eh_frame") != null);
        try std.testing.expect(findSection(obj, ".debug_line") != null);
        try std.testing.expect(findSection(obj, ".debug_info") != null);
        try std.testing.expect(findSection(obj, ".debug_abbrev") != null);
        try std.testing.expect(findSection(obj, ".debug_str") != null);
        try std.testing.expect(findSection(obj, ".rela.debug_info") != null);

        const info_bytes = sectionBytes(obj, ".debug_info").?;
        try std.testing.expectEqual(@as(u16, 5), readU16(info_bytes, 4));
        try std.testing.expectEqual(@as(u8, 1), info_bytes[6]);
        try std.testing.expectEqual(@as(u8, 8), info_bytes[7]);
        try std.testing.expectEqual(info_bytes.len, @as(usize, readU32(info_bytes, 0)) + 4);

        const rela_index = findSection(obj, ".rela.debug_info").?;
        const rela_header = sectionHeader(obj, rela_index);
        try std.testing.expectEqual(@as(u32, 4), rela_header.section_type);
        try std.testing.expectEqual(@as(u64, 24), rela_header.entsize);
        try std.testing.expect(rela_header.size >= 4 * 24);
        var saw_address = false;
        var saw_abs32 = false;
        for (0..rela_header.size / 24) |entry_index| {
            const rela = reader.relocation(obj, rela_index, entry_index);
            try std.testing.expect(rela.rel_type == case.address_type or rela.rel_type == case.abs32_type);
            if (rela.rel_type == case.address_type) saw_address = true;
            if (rela.rel_type == case.abs32_type) saw_abs32 = true;
        }
        try std.testing.expect(saw_address);
        try std.testing.expect(saw_abs32);

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "case.o", .data = obj });
        const object_path = try tmp.dir.realPathFileAlloc(io, "case.o", alloc);
        defer alloc.free(object_path);

        const frames = try runTool(alloc, io, &.{ "readelf", "--debug-dump=frames", object_path });
        defer alloc.free(frames);
        try std.testing.expect(std.mem.indexOf(u8, frames, "CIE") != null);
        try std.testing.expect(std.mem.indexOf(u8, frames, "FDE") != null);
        try std.testing.expect(std.mem.indexOf(u8, frames, "DW_CFA_def_cfa_offset") != null);
        try std.testing.expect(std.mem.indexOf(u8, frames, "DW_CFA_offset") != null);

        const relocs = try runTool(alloc, io, &.{ "readelf", "-r", object_path });
        defer alloc.free(relocs);
        try std.testing.expect(std.mem.indexOf(u8, relocs, case.reloc) != null);
        try std.testing.expect(std.mem.indexOf(u8, relocs, case.address_reloc) != null);
        try std.testing.expect(std.mem.indexOf(u8, relocs, case.abs32_reloc) != null);

        const lines = try runTool(alloc, io, &.{ "readelf", "--debug-dump=decodedline", object_path });
        defer alloc.free(lines);
        try std.testing.expect(std.mem.indexOf(u8, lines, "src/foo.c") != null);

        const info = try runTool(alloc, io, &.{ "readelf", "--debug-dump=info", object_path });
        defer alloc.free(info);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_TAG_compile_unit") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "src/foo.c") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_TAG_subprogram") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "work") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_TAG_base_type") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "long") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_TAG_formal_parameter") != null);

        if (try toolAvailable(io, &.{ "llvm-dwarfdump", "--version" })) {
            const llvm_frames = try runTool(alloc, io, &.{ "llvm-dwarfdump", "--eh-frame", object_path });
            defer alloc.free(llvm_frames);
            try std.testing.expect(std.mem.indexOf(u8, llvm_frames, "FDE") != null);
            const llvm_lines = try runTool(alloc, io, &.{ "llvm-dwarfdump", "--debug-line", object_path });
            defer alloc.free(llvm_lines);
            try std.testing.expect(std.mem.indexOf(u8, llvm_lines, "src/foo.c") != null);
            const llvm_info = try runTool(alloc, io, &.{ "llvm-dwarfdump", "--debug-info", object_path });
            defer alloc.free(llvm_info);
            try std.testing.expect(std.mem.indexOf(u8, llvm_info, "DW_TAG_compile_unit") != null);
            try std.testing.expect(std.mem.indexOf(u8, llvm_info, "src/foo.c") != null);
            try std.testing.expect(std.mem.indexOf(u8, llvm_info, "DW_TAG_subprogram") != null);
            try std.testing.expect(std.mem.indexOf(u8, llvm_info, "DW_TAG_base_type") != null);
            try std.testing.expect(std.mem.indexOf(u8, llvm_info, "DW_ATE_signed") != null);
            const llvm_verify = try runTool(alloc, io, &.{ "llvm-dwarfdump", "--verify", object_path });
            defer alloc.free(llvm_verify);
            try std.testing.expect(std.mem.indexOf(u8, llvm_verify, "No errors.") != null);
        }
    }
}

fn freeCompiled(alloc: std.mem.Allocator, compiled: codegen.CompiledModule) void {
    alloc.free(compiled.text);
    alloc.free(compiled.functions);
    alloc.free(compiled.relocs);
    alloc.free(compiled.data);
    alloc.free(compiled.globals);
    alloc.free(compiled.traps);
    if (compiled.debug_lines.len > 0) alloc.free(compiled.debug_lines);
    if (compiled.source_files.len > 0) {
        for (compiled.source_files) |path| alloc.free(path);
        alloc.free(compiled.source_files);
    }
    debug_info.freeDebug(alloc, &compiled.debug);
}
