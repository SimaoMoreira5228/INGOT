const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const object = @import("../../../../src/emit/mod.zig");
const codegen = @import("../../../../src/backend/x86_64/mod.zig");
const debug_info = @import("../../../../src/emit/dwarf/debug_info.zig");
const rdi_format = @import("../../../../src/emit/rdi/format.zig");

const pressure_source =
    \\file @0 "src/pressure.c"
    \\func @pressure(%pa: i64, %pb: i64) -> i64 {
    \\entry:
    \\  %pv0 = add.i64 %pa, %pb, loc 0:12:3
    \\  %pv1 = add.i64 %pv0, %pa, loc 0:13:3
    \\  %pv2 = add.i64 %pv1, %pb, loc 0:14:3
    \\  %pv3 = add.i64 %pv2, %pa, loc 0:15:3
    \\  %pv4 = add.i64 %pv3, %pb, loc 0:16:3
    \\  %pv5 = add.i64 %pv4, %pa, loc 0:17:3
    \\  %pv6 = add.i64 %pv5, %pb, loc 0:18:3
    \\  %pv7 = add.i64 %pv6, %pa, loc 0:19:3
    \\  %pv8 = add.i64 %pv7, %pb, loc 0:20:3
    \\  %pv9 = add.i64 %pv8, %pa, loc 0:21:3
    \\  %pv10 = add.i64 %pv9, %pb, loc 0:22:3
    \\  %pv11 = add.i64 %pv10, %pa, loc 0:23:3
    \\  %pv12 = add.i64 %pv11, %pb, loc 0:24:3
    \\  %pcall = call.i64 @helper(%pv0), loc 0:25:3
    \\  %ps0 = add.i64 %pv0, %pcall, loc 0:26:3
    \\  %ps1 = add.i64 %ps0, %pv1, loc 0:27:3
    \\  %ps2 = add.i64 %ps1, %pv2, loc 0:28:3
    \\  %ps3 = add.i64 %ps2, %pv3, loc 0:29:3
    \\  %ps4 = add.i64 %ps3, %pv4, loc 0:30:3
    \\  %ps5 = add.i64 %ps4, %pv5, loc 0:31:3
    \\  %ps6 = add.i64 %ps5, %pv6, loc 0:32:3
    \\  %ps7 = add.i64 %ps6, %pv7, loc 0:33:3
    \\  %ps8 = add.i64 %ps7, %pv8, loc 0:34:3
    \\  %ps9 = add.i64 %ps8, %pv9, loc 0:35:3
    \\  %ps10 = add.i64 %ps9, %pv10, loc 0:36:3
    \\  %ps11 = add.i64 %ps10, %pv11, loc 0:37:3
    \\  %ps12 = add.i64 %ps11, %pv12, loc 0:38:3
    \\  ret %ps12, loc 0:39:3
    \\}
    \\func @helper(%hx: i64) -> i64 {
    \\entry:
    \\  %hr = add.i64 %hx, %hx, loc 0:42:3
    \\  ret %hr, loc 0:43:3
    \\}
    \\
;

fn readU16(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn readU32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn readU64(bytes: []const u8, offset: usize) u64 {
    return std.mem.readInt(u64, bytes[offset..][0..8], .little);
}

fn readI64(bytes: []const u8, offset: usize) i64 {
    return std.mem.readInt(i64, bytes[offset..][0..8], .little);
}

fn sectionSlice(bytes: []const u8, kind: rdi_format.SectionKind) []const u8 {
    const table_off: usize = @intCast(readU32(bytes, 12));
    const count = readU32(bytes, 16);
    const index = @backingInt(kind);
    if (index >= count) return &.{};
    const entry = table_off + @as(usize, index) * rdi_format.section_entry_size;
    const off: usize = @intCast(readU64(bytes, entry + 8));
    const size: usize = @intCast(readU64(bytes, entry + 24));
    if (size == 0) return &.{};
    return bytes[off..][0..size];
}

fn stringAt(bytes: []const u8, index: u32) []const u8 {
    const table = sectionSlice(bytes, .string_table);
    const data = sectionSlice(bytes, .string_data);
    const count = table.len / 4;
    if (index >= count or count <= 1) return "";
    const start: usize = readU32(table, @as(usize, index) * 4);
    const end: usize = if (index + 1 < count)
        readU32(table, @as(usize, index + 1) * 4)
    else
        data.len;
    const opl = @min(end, data.len);
    const off = @min(start, opl);
    return data[off..opl];
}

const SymbolView = struct {
    name: []const u8,
    location: u64,
    type_idx: u32,
};

fn symbolAt(bytes: []const u8, kind: rdi_format.SectionKind, index: usize) SymbolView {
    const data = sectionSlice(bytes, kind);
    const base = index * rdi_format.sizes.symbol;
    return .{
        .name = stringAt(bytes, readU32(data, base + 0)),
        .location = readU64(data, base + 8),
        .type_idx = readU32(data, base + 20),
    };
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

fn toolAvailable(io: std.Io, argv: []const []const u8) !bool {
    const result = std.process.run(std.testing.allocator, io, .{ .argv = argv }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    return result.term.success();
}

fn runTool(alloc: std.mem.Allocator, io: std.Io, argv: []const []const u8) ![]u8 {
    const result = try std.process.run(alloc, io, .{ .argv = argv });
    defer alloc.free(result.stderr);
    if (!result.term.success()) {
        alloc.free(result.stdout);
        return error.TestUnexpectedResult;
    }
    return result.stdout;
}

fn signedConstBytes(op: u8) usize {
    if (op == @backingInt(rdi_format.EvalOp.const_u8)) return 4;
    if (op == @backingInt(rdi_format.EvalOp.const_u16)) return 5;
    if (op == @backingInt(rdi_format.EvalOp.const_u32)) return 7;
    return 9;
}

fn decodeSignedOffset(bytes: []const u8, start: usize) !i64 {
    const op = bytes[start];
    if (op == @backingInt(rdi_format.EvalOp.const_u8)) {
        const value: i8 = @bitCast(bytes[start + 1]);
        return value;
    }
    if (op == @backingInt(rdi_format.EvalOp.const_u16)) {
        const value: i16 = @bitCast(readU16(bytes, start + 1));
        return value;
    }
    if (op == @backingInt(rdi_format.EvalOp.const_u32)) {
        const value: i32 = @bitCast(readU32(bytes, start + 1));
        return value;
    }
    if (op == @backingInt(rdi_format.EvalOp.const_u64)) {
        return readI64(bytes, start + 1);
    }
    return error.UnexpectedOp;
}

test "x86-64 RDI local locations encode registers and frame offsets" {
    const alloc = std.testing.allocator;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, pressure_source);
    const compiled = try codegen.compileModule(alloc, module, .{ .debug_info = true });
    defer freeCompiled(alloc, compiled);

    const bytes = try object.emitRdiFromCompiled(alloc, &compiled);
    defer alloc.free(bytes);

    const scopes = sectionSlice(bytes, .scopes);
    const bytecode = sectionSlice(bytes, .locations_bytecode_data);
    const locals = sectionSlice(bytes, .local_variables);
    var saw_reg = false;
    var saw_frame = false;
    for (compiled.debug.functions, 0..) |func, func_index| {
        const scope_base = (func_index + 1) * rdi_format.sizes.scope;
        const local_first = readU32(scopes, scope_base + 24);
        var local_index: usize = 0;
        for (func.params) |param| {
            const name = param.name orelse continue;
            const symbol = symbolAt(bytes, .local_variables, @as(usize, local_first) + local_index);
            try std.testing.expectEqualStrings(name, symbol.name);
            try std.testing.expectEqual(@as(u32, if (param.type_index) |index| index + 2 else 0), symbol.type_idx);
            switch (param.location) {
                .none => try std.testing.expectEqual(@as(u64, 0), symbol.location),
                .reg => |reg| {
                    const expected = rdi_format.x64RegCodeFromDwarf(reg) orelse 0;
                    const expected_location = if (expected == 0) 0 else rdi_format.locationValReg(expected);
                    try std.testing.expectEqual(expected_location, symbol.location);
                    saw_reg = true;
                },
                .frame_offset => |offset| {
                    const kind = symbol.location >> 56;
                    try std.testing.expectEqual(@as(u64, @backingInt(rdi_format.LocationKind.addr_bytecode_stream)), kind);
                    const byte_offset: usize = @intCast(symbol.location & rdi_format.location_off_mask);
                    try std.testing.expect(byte_offset < bytecode.len);
                    try std.testing.expectEqual(@as(u8, @backingInt(rdi_format.EvalOp.push_cfa)), bytecode[byte_offset]);
                    const decoded = try decodeSignedOffset(bytecode, byte_offset + 1);
                    try std.testing.expectEqual(offset, decoded);
                    const add_index = byte_offset + 1 + signedConstBytes(bytecode[byte_offset + 1]);
                    try std.testing.expectEqual(@as(u8, @backingInt(rdi_format.EvalOp.add)), bytecode[add_index]);
                    try std.testing.expectEqual(@as(u8, @backingInt(rdi_format.EvalTypeGroup.signed)), bytecode[add_index + 1]);
                    try std.testing.expectEqual(@as(u8, 0), bytecode[add_index + 2]);
                    try std.testing.expectEqual(@as(u8, @backingInt(rdi_format.EvalOp.stop)), bytecode[add_index + 3]);
                    saw_frame = true;
                },
            }
            local_index += 1;
        }
        for (func.locals) |local| {
            const symbol = symbolAt(bytes, .local_variables, @as(usize, local_first) + local_index);
            try std.testing.expectEqualStrings(local.name, symbol.name);
            switch (local.location) {
                .none => try std.testing.expectEqual(@as(u64, 0), symbol.location),
                .reg => |reg| {
                    const expected = rdi_format.x64RegCodeFromDwarf(reg) orelse 0;
                    const expected_location = if (expected == 0) 0 else rdi_format.locationValReg(expected);
                    try std.testing.expectEqual(expected_location, symbol.location);
                    saw_reg = true;
                },
                .frame_offset => |offset| {
                    const kind = symbol.location >> 56;
                    try std.testing.expectEqual(@as(u64, @backingInt(rdi_format.LocationKind.addr_bytecode_stream)), kind);
                    const byte_offset: usize = @intCast(symbol.location & rdi_format.location_off_mask);
                    try std.testing.expect(byte_offset < bytecode.len);
                    try std.testing.expectEqual(@as(u8, @backingInt(rdi_format.EvalOp.push_cfa)), bytecode[byte_offset]);
                    const decoded = try decodeSignedOffset(bytecode, byte_offset + 1);
                    try std.testing.expectEqual(offset, decoded);
                    saw_frame = true;
                },
            }
            local_index += 1;
        }
    }
    try std.testing.expect(saw_reg);
    try std.testing.expect(saw_frame);
    try std.testing.expect(locals.len > rdi_format.sizes.symbol);
}

test "RDI dump parses with radbin when available" {
    const alloc = std.testing.allocator;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, pressure_source);
    const bytes = try object.emitRdiBytes(alloc, module, .{});
    defer alloc.free(bytes);

    const io = std.testing.io;
    if (!try toolAvailable(io, &.{ "radbin", "--help" })) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "pressure.rdi", .data = bytes });
    const path = try tmp.dir.realPathFileAlloc(io, "pressure.rdi", alloc);
    defer alloc.free(path);

    const dump = try runTool(alloc, io, &.{ "radbin", "--dump", path });
    defer alloc.free(dump);
    try std.testing.expect(std.mem.indexOf(u8, dump, "arch:          X64") != null);
    try std.testing.expect(std.mem.indexOf(u8, dump, "producer_name: 'INGOT 0.1.0'") != null);
    try std.testing.expect(std.mem.indexOf(u8, dump, "unit_name: 'src/pressure.c'") != null);
    try std.testing.expect(std.mem.indexOf(u8, dump, "line_table[1]") != null);
    try std.testing.expect(std.mem.indexOf(u8, dump, "file: 1, line: 12") != null);
    try std.testing.expect(std.mem.indexOf(u8, dump, "'pressure'") != null);
    try std.testing.expect(std.mem.indexOf(u8, dump, "'pressure::pa'") != null);
    try std.testing.expect(std.mem.indexOf(u8, dump, "kind: AddrBytecodeStream") != null);
    try std.testing.expect(std.mem.indexOf(u8, dump, "RDI_EvalOp_PushCfa") != null);
    try std.testing.expect(std.mem.indexOf(u8, dump, "RDI_EvalOp_Add(S)") != null);
    try std.testing.expect(std.mem.indexOf(u8, dump, "kind: ValReg") != null);
}
