const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const object = @import("../../../../src/emit/mod.zig");
const codegen = @import("../../../../src/backend/x86_64/mod.zig");
const debug_info = @import("../../../../src/emit/dwarf/debug_info.zig");
const rdi_format = @import("../../../../src/emit/rdi/format.zig");

const pressure_source =
    \\file @0 "src/pressure.c"
    \\debug_type 1 base "long" 8 signed
    \\global @calls: i64 = 0
    \\func @pressure(%xa: i64, %xb: i64) -> i64 {
    \\debug_function 1 loc 0:10:6 prototyped
    \\debug_variable "pa" 1 loc 0:10:20 parameter 1 %a
    \\debug_variable "pb" 1 loc 0:10:28 parameter 2 %b
    \\debug_variable "big" 1 loc 0:11:8 %big
    \\debug_variable "wide" 1 loc 0:11:20 %wide
    \\debug_variable "near" 1 loc 0:11:30 %near
    \\debug_variable "gone" 1 loc 0:11:40
    \\debug_variable "calls" 1 loc 0:11:50 @calls
    \\entry:
    \\  %a = alloca.i64, align 8
    \\  %b = alloca.i64, align 8
    \\  %big = alloca.i64 40, align 8
    \\  %wide = alloca.i64, align 64
    \\  %near = alloca.i64, align 8
    \\  store.i64 %a, %xa, loc 0:12:3
    \\  store.i64 %b, %xb, loc 0:12:3
    \\  store.i64 %big, %xa, loc 0:13:3
    \\  store.i64 %wide, %xb, loc 0:14:3
    \\  %sum = add.i64 %xa, %xb, loc 0:15:3
    \\  %call = call.i64 @helper(%sum), loc 0:16:3
    \\  %total = add.i64 %call, %sum, loc 0:17:3
    \\  store.i64 %near, %total, loc 0:18:3
    \\  ret %total, loc 0:19:3
    \\}
    \\func @helper(%xh: i64) -> i64 {
    \\debug_function 1 loc 0:41:6 prototyped
    \\debug_variable "hx" 1 loc 0:41:18 parameter 1 %h
    \\entry:
    \\  %h = alloca.i64, align 8
    \\  store.i64 %h, %xh, loc 0:42:3
    \\  %hr = add.i64 %xh, %xh, loc 0:42:3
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

// NOTE: the CFA plus a signed offset, or zero for a variable without a location.
fn expectFrameLocation(bytes: []const u8, symbol: SymbolView, offset: i64) !void {
    const bytecode = sectionSlice(bytes, .locations_bytecode_data);
    const kind = symbol.location >> 56;
    try std.testing.expectEqual(@as(u64, @backingInt(rdi_format.LocationKind.addr_bytecode_stream)), kind);
    const start: usize = @intCast(symbol.location & rdi_format.location_off_mask);
    try std.testing.expect(start < bytecode.len);
    try std.testing.expectEqual(@as(u8, @backingInt(rdi_format.EvalOp.push_cfa)), bytecode[start]);
    try std.testing.expectEqual(offset, try decodeSignedOffset(bytecode, start + 1));

    const add = start + 1 + signedConstBytes(bytecode[start + 1]);
    try std.testing.expectEqual(@as(u8, @backingInt(rdi_format.EvalOp.add)), bytecode[add]);
    try std.testing.expectEqual(@as(u8, @backingInt(rdi_format.EvalTypeGroup.signed)), bytecode[add + 1]);
    try std.testing.expectEqual(@as(u8, 0), bytecode[add + 2]);
    try std.testing.expectEqual(@as(u8, @backingInt(rdi_format.EvalOp.stop)), bytecode[add + 3]);
}

test "x86-64 RDI local locations encode frame offsets" {
    const alloc = std.testing.allocator;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, pressure_source);
    const compiled = try codegen.compileModule(alloc, module, .{ .debug_info = true });
    defer freeCompiled(alloc, compiled);

    const bytes = try object.emitRdiFromCompiled(alloc, &compiled);
    defer alloc.free(bytes);

    const scopes = sectionSlice(bytes, .scopes);
    var short_offsets: usize = 0;
    var long_offsets: usize = 0;
    var without_location: usize = 0;
    for (compiled.debug.functions, 0..) |func, func_index| {
        const scope_base = (func_index + 1) * rdi_format.sizes.scope;
        const local_first = readU32(scopes, scope_base + 24);
        try std.testing.expectEqual(@as(u32, @intCast(func.variables.len)), readU32(scopes, scope_base + 28));
        for (func.variables, 0..) |variable, local_index| {
            const symbol = symbolAt(bytes, .local_variables, @as(usize, local_first) + local_index);
            try std.testing.expectEqualStrings(variable.name, symbol.name);
            try std.testing.expectEqual(@as(u32, 2), symbol.type_idx);
            switch (variable.location) {
                .frame_offset => |offset| {
                    try expectFrameLocation(bytes, symbol, offset);
                    if (offset >= -0x80) {
                        short_offsets += 1;
                        continue;
                    }
                    long_offsets += 1;
                },
                // NOTE: RDI describes neither a realigned address nor static storage yet.
                .none, .realigned, .symbol => {
                    try std.testing.expectEqual(@as(u64, 0), symbol.location);
                    without_location += 1;
                },
            }
        }
    }
    try std.testing.expect(short_offsets > 0);
    try std.testing.expect(long_offsets > 0);
    try std.testing.expectEqual(@as(usize, 3), without_location);

    const pressure = compiled.debug.functions[0];
    try std.testing.expect(pressure.variables[0].location == .frame_offset);
    try std.testing.expect(pressure.variables[3].location == .realigned);
    try std.testing.expect(pressure.variables[5].location == .none);
    try std.testing.expect(pressure.variables[6].location == .symbol);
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
    try std.testing.expect(std.mem.indexOf(u8, dump, "kind: ValReg") == null);
}
