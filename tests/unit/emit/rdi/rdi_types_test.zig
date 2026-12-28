const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const object = @import("../../../../src/emit/mod.zig");
const rdi_format = @import("../../../../src/emit/rdi/format.zig");

const TypeKind = rdi_format.TypeKind;
const SectionKind = rdi_format.SectionKind;

const types_source =
    \\file @0 "src/types.c"
    \\debug_type 1 base "int" 4 signed
    \\debug_type 2 base "char" 1 signed_char
    \\debug_type 3 base "unsigned char" 1 unsigned_char
    \\debug_type 4 base "_Bool" 1 boolean
    \\debug_type 5 base "float" 4 float
    \\debug_type 6 base "unsigned long" 8 unsigned
    \\debug_type 7 base "char16_t" 2 utf
    \\debug_type 8 base "long double" 16 float
    \\debug_type 9 base "int24" 3 signed
    \\debug_type 10 pointer 0
    \\debug_type 11 qualified constant 2
    \\debug_type 12 qualified volatile 1
    \\debug_type 13 qualified restrict 10
    \\debug_type 14 qualified atomic 1
    \\debug_type 15 typedef "size_t" 6
    \\debug_type 16 array 1 count 3
    \\debug_type 17 array 2
    \\debug_type 18 vector 5 count 4
    \\debug_type 19 function 1 (1, 10) variadic prototyped
    \\debug_type 20 struct "node" size 24 { "next" 21 at 0, "low" 1 at 64 bits 3, "high" 1 at 67 bits 5, "v" 16 at 96 }
    \\debug_type 21 pointer 20
    \\debug_type 22 union "number" size 8 { "i" 1 at 0, "l" 6 at 0 }
    \\debug_type 23 struct "opaque"
    \\debug_type 24 union "hidden"
    \\debug_type 25 enum "color" 1 { "red" = -1, "green" = 5 }
    \\func @identity(%n: i32) -> i32 {
    \\debug_function 1 loc 0:10:5 prototyped
    \\debug_variable "n" 25 loc 0:10:20 parameter 1 %slot
    \\entry:
    \\  %slot = alloca.i32, align 4
    \\  store.i32 %slot, %n, loc 0:10:5
    \\  ret %n, loc 0:11:3
    \\}
    \\
;

const type_count = 25;
const signature_node = type_count + 2;

fn readU32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn sectionSlice(bytes: []const u8, kind: SectionKind) []const u8 {
    const entry = readU32(bytes, 12) + @as(usize, @backingInt(kind)) * rdi_format.section_entry_size;
    const offset: usize = @intCast(std.mem.readInt(u64, bytes[entry + 8 ..][0..8], .little));
    const size: usize = @intCast(std.mem.readInt(u64, bytes[entry + 24 ..][0..8], .little));
    if (size == 0) return &.{};
    return bytes[offset..][0..size];
}

fn stringAt(bytes: []const u8, index: u32) []const u8 {
    const table = sectionSlice(bytes, .string_table);
    const data = sectionSlice(bytes, .string_data);
    const start = readU32(table, @as(usize, index) * 4);
    const next = (@as(usize, index) + 1) * 4;
    const end = if (next < table.len) readU32(table, next) else data.len;
    return data[start..end];
}

const Node = struct {
    kind: u16,
    flags: u16,
    size: u32,
    fields: [3]u32,
};

fn nodeAt(bytes: []const u8, index: usize) Node {
    const data = sectionSlice(bytes, .type_nodes)[index * rdi_format.sizes.type_node ..];
    return .{
        .kind = std.mem.readInt(u16, data[0..2], .little),
        .flags = std.mem.readInt(u16, data[2..4], .little),
        .size = readU32(data, 4),
        .fields = .{ readU32(data, 8), readU32(data, 12), readU32(data, 16) },
    };
}

fn expectNode(bytes: []const u8, index: usize, kind: TypeKind, size: u32) !Node {
    const node = nodeAt(bytes, index);
    try std.testing.expectEqual(@as(u16, @backingInt(kind)), node.kind);
    try std.testing.expectEqual(size, node.size);
    return node;
}

// NOTE: type `n` of the IR is node `n + 1`.
fn expectDirect(bytes: []const u8, ref: usize, kind: TypeKind, size: u32, direct: u32) !void {
    const node = try expectNode(bytes, ref + 1, kind, size);
    try std.testing.expectEqual(direct + 1, node.fields[0]);
}

fn expectNamed(bytes: []const u8, ref: usize, kind: TypeKind, size: u32, name: []const u8) !Node {
    const node = try expectNode(bytes, ref + 1, kind, size);
    try std.testing.expectEqualStrings(name, stringAt(bytes, node.fields[0]));
    return node;
}

const Udt = struct {
    self_type: u32,
    flags: u8,
    member_first: u32,
    member_count: u32,
};

fn udtAt(bytes: []const u8, index: u32) Udt {
    const data = sectionSlice(bytes, .udts)[index * rdi_format.sizes.udt ..];
    return .{
        .self_type = readU32(data, 0),
        .flags = data[4],
        .member_first = readU32(data, 8),
        .member_count = readU32(data, 12),
    };
}

fn expectMember(bytes: []const u8, index: u32, name: []const u8, type_node: u32, offset: u32) !void {
    const data = sectionSlice(bytes, .members)[index * rdi_format.sizes.member ..];
    try std.testing.expectEqualStrings(name, stringAt(bytes, readU32(data, 4)));
    try std.testing.expectEqual(type_node, readU32(data, 8));
    try std.testing.expectEqual(offset, readU32(data, 12));
}

fn expectEnumerator(bytes: []const u8, index: u32, name: []const u8, value: i64) !void {
    const data = sectionSlice(bytes, .enum_members)[index * rdi_format.sizes.enum_member ..];
    try std.testing.expectEqualStrings(name, stringAt(bytes, readU32(data, 0)));
    try std.testing.expectEqual(value, std.mem.readInt(i64, data[8..16], .little));
}

fn emit(alloc: std.mem.Allocator, ctx: *ir.Context) ![]u8 {
    const module = try text.parseModule(alloc, ctx, types_source);
    return object.emitRdiBytes(alloc, module, .{});
}

test "RDI type nodes for scalars, modifiers, arrays and functions" {
    const alloc = std.testing.allocator;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const bytes = try emit(alloc, &ctx);
    defer alloc.free(bytes);

    _ = try expectNamed(bytes, 1, .s32, 4, "int");
    _ = try expectNamed(bytes, 2, .char8, 1, "char");
    _ = try expectNamed(bytes, 3, .uchar8, 1, "unsigned char");
    _ = try expectNamed(bytes, 4, .boolean, 1, "_Bool");
    _ = try expectNamed(bytes, 5, .f32, 4, "float");
    _ = try expectNamed(bytes, 6, .u64, 8, "unsigned long");
    _ = try expectNamed(bytes, 7, .u16, 2, "char16_t");
    _ = try expectNamed(bytes, 8, .f80, 16, "long double");
    // NOTE: a size RDI has no builtin for becomes an alias of `void`.
    const odd = try expectNamed(bytes, 9, .alias, 3, "int24");
    try std.testing.expectEqual(@as(u32, 1), odd.fields[1]);

    try expectDirect(bytes, 10, .ptr, 8, 0);
    try expectDirect(bytes, 11, .modifier, 1, 2);
    try expectDirect(bytes, 12, .modifier, 4, 1);
    try expectDirect(bytes, 13, .modifier, 8, 10);
    try expectDirect(bytes, 14, .modifier, 4, 1);
    for ([_]u16{ 1, 2, 4, 0 }, 11..) |flags, ref| {
        try std.testing.expectEqual(flags, nodeAt(bytes, ref + 1).flags);
    }

    const size_type = try expectNamed(bytes, 15, .alias, 8, "size_t");
    try std.testing.expectEqual(@as(u32, 7), size_type.fields[1]);

    for ([_]struct { ref: usize, size: u32, element: u32, count: u32 }{
        .{ .ref = 16, .size = 12, .element = 1, .count = 3 },
        .{ .ref = 17, .size = 0, .element = 2, .count = 0 },
        .{ .ref = 18, .size = 16, .element = 5, .count = 4 },
    }) |array| {
        const node = try expectNode(bytes, array.ref + 1, .array, array.size);
        try std.testing.expectEqual(array.element + 1, node.fields[0]);
        try std.testing.expectEqual(array.count, node.fields[1]);
    }

    const runs = sectionSlice(bytes, .index_runs);
    const signature = try expectNode(bytes, 19 + 1, .function, 8);
    try std.testing.expectEqual(@as(u32, 2), signature.fields[0]);
    try std.testing.expectEqual(@as(u32, 2), signature.fields[1]);
    try std.testing.expectEqual(@as(u32, 2), readU32(runs, signature.fields[2] * 4));
    try std.testing.expectEqual(@as(u32, 11), readU32(runs, (signature.fields[2] + 1) * 4));

    const own = try expectNode(bytes, signature_node, .function, 8);
    try std.testing.expectEqual(@as(u32, 2), own.fields[0]);
    try std.testing.expectEqual(@as(u32, 1), own.fields[1]);
    try std.testing.expectEqual(@as(u32, 26), readU32(runs, own.fields[2] * 4));
}

test "RDI type nodes for records, unions, bit fields and enumerations" {
    const alloc = std.testing.allocator;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const bytes = try emit(alloc, &ctx);
    defer alloc.free(bytes);

    const node = nodeAt(bytes, 21);
    try std.testing.expectEqual(@as(u16, @backingInt(TypeKind.structure)), node.kind);
    try std.testing.expectEqual(@as(u32, 24), node.size);
    try std.testing.expectEqualStrings("node", stringAt(bytes, node.fields[0]));
    const record = udtAt(bytes, node.fields[2]);
    try std.testing.expectEqual(@as(u32, 21), record.self_type);
    try std.testing.expectEqual(@as(u32, 4), record.member_count);

    // NOTE: the bit field nodes follow the signature of the one function.
    const low: u32 = signature_node + 1;
    const high: u32 = signature_node + 2;
    try expectMember(bytes, record.member_first, "next", 22, 0);
    try expectMember(bytes, record.member_first + 1, "low", low, 8);
    try expectMember(bytes, record.member_first + 2, "high", high, 8);
    try expectMember(bytes, record.member_first + 3, "v", 17, 12);
    const low_field = try expectNode(bytes, low, .bit_field, 4);
    try std.testing.expectEqualSlices(u32, &.{ 2, 0, 3 }, &low_field.fields);
    const high_field = try expectNode(bytes, high, .bit_field, 4);
    try std.testing.expectEqualSlices(u32, &.{ 2, 3, 5 }, &high_field.fields);
    try expectDirect(bytes, 21, .ptr, 8, 20);

    const number = nodeAt(bytes, 23);
    try std.testing.expectEqual(@as(u16, @backingInt(TypeKind.union_type)), number.kind);
    try std.testing.expectEqual(@as(u32, 8), number.size);
    const alternatives = udtAt(bytes, number.fields[2]);
    try std.testing.expectEqual(@as(u32, 2), alternatives.member_count);
    try expectMember(bytes, alternatives.member_first + 1, "l", 7, 0);

    _ = try expectNamed(bytes, 23, .incomplete_structure, 0, "opaque");
    _ = try expectNamed(bytes, 24, .incomplete_union, 0, "hidden");

    const color = try expectNamed(bytes, 25, .enumeration, 4, "color");
    try std.testing.expectEqual(@as(u32, 2), color.fields[1]);
    const values = udtAt(bytes, color.fields[2]);
    try std.testing.expectEqual(@as(u32, 26), values.self_type);
    try std.testing.expectEqual(@as(u8, 1), values.flags);
    try std.testing.expectEqual(@as(u32, 2), values.member_count);
    try expectEnumerator(bytes, values.member_first, "red", -1);
    try expectEnumerator(bytes, values.member_first + 1, "green", 5);

    // NOTE: the parameter refers to the enumeration by its node.
    const locals = sectionSlice(bytes, .local_variables);
    try std.testing.expectEqual(@as(u32, 26), readU32(locals, rdi_format.sizes.symbol + 20));
}
