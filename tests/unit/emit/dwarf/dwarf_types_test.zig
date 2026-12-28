const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const object = @import("../../../../src/emit/mod.zig");
const object_types = @import("../../../../src/emit/types.zig");
const die = @import("../../../../src/emit/dwarf/die.zig");
const reader = @import("dwarf_reader.zig");

const tag = die.tag;
const at = die.at;
const Unit = reader.Unit;

const types_source =
    \\file @0 "src/types.c"
    \\debug_type 1 base "int" 4 signed
    \\debug_type 2 base "char" 1 signed_char
    \\debug_type 3 base "unsigned char" 1 unsigned_char
    \\debug_type 4 base "_Bool" 1 boolean
    \\debug_type 5 base "float" 4 float
    \\debug_type 6 base "unsigned long" 8 unsigned
    \\debug_type 7 base "char16_t" 2 utf
    \\debug_type 8 pointer 0
    \\debug_type 9 qualified constant 2
    \\debug_type 10 pointer 9
    \\debug_type 11 qualified volatile 1
    \\debug_type 12 qualified restrict 8
    \\debug_type 13 qualified atomic 1
    \\debug_type 14 typedef "size_t" 6
    \\debug_type 15 array 1 count 3
    \\debug_type 16 array 2
    \\debug_type 17 vector 5 count 4
    \\debug_type 18 function 1 (1, 10) variadic prototyped
    \\debug_type 19 pointer 18
    \\debug_type 20 struct "node" size 24 { "next" 21 at 0, "low" 1 at 64 bits 3, "high" 1 at 67 bits 5, "v" 15 at 96 }
    \\debug_type 21 pointer 20
    \\debug_type 22 union "number" size 8 { "i" 1 at 0, "l" 6 at 0 }
    \\debug_type 23 struct "opaque"
    \\debug_type 24 enum "color" 1 { "red" = -1, "green" = 5 }
    \\debug_type 25 enum "mask" 6 { "all" = -1 }
    \\debug_type 26 function 0 ()
    \\debug_global "counter" 14 @counter loc 0:1:8
    \\debug_global "hidden" 1 @hidden loc 0:2:12
    \\debug_global "remote" 21 @remote loc 0:3:21
    \\debug_global "per_thread" 1 @per_thread loc 0:4:19
    \\global @counter: i64 = 7
    \\local global @hidden: i32 = 1
    \\extern @remote: i64
    \\thread_local global @per_thread: i32 = 1
    \\local global @calls: i32 = 0
    \\func @variadic(%n: i32, ...) -> void {
    \\debug_function 0 loc 0:10:6 variadic prototyped
    \\debug_variable "n" 1 loc 0:10:19 parameter 1 %slot
    \\debug_variable "calls" 1 loc 0:11:14 @calls
    \\debug_variable "vanished" 1 loc 0:12:14 @nowhere
    \\entry:
    \\  %slot = alloca.i32, align 4
    \\  store.i32 %slot, %n, loc 0:10:19
    \\  %a = global.addr @counter, loc 0:13:3
    \\  %b = global.addr @hidden, loc 0:13:3
    \\  ret, loc 0:14:1
    \\}
    \\
;

const type_count = 26;

const encoding_float: u64 = 0x04;
const encoding_boolean: u64 = 0x02;
const encoding_signed: u64 = 0x05;
const encoding_signed_char: u64 = 0x06;
const encoding_unsigned: u64 = 0x07;
const encoding_unsigned_char: u64 = 0x08;
const encoding_utf: u64 = 0x10;

// NOTE: the entries of the types are the first children of the unit, in the order of the IR.
fn typeEntries(unit: *const Unit) ![type_count + 1]usize {
    var entries: [type_count + 1]usize = @splat(0);
    var ref: usize = 1;
    for (unit.dies, 0..) |entry, index| {
        if (entry.parent != 0) continue;
        entries[ref] = index;
        ref += 1;
        if (ref > type_count) return entries;
    }
    return error.MissingEntry;
}

const Check = struct {
    unit: *const Unit,
    types: [type_count + 1]usize,

    fn expectTag(self: Check, ref: usize, expected: u64, name: []const u8) !usize {
        const index = self.types[ref];
        try std.testing.expectEqual(expected, self.unit.dies[index].tag);
        try std.testing.expectEqualStrings(name, self.unit.nameOf(index));
        return index;
    }

    fn expectTarget(self: Check, index: usize, ref: usize) !void {
        try std.testing.expectEqual(self.types[ref], try self.unit.target(index, at.type_));
    }

    fn expectBase(self: Check, ref: usize, name: []const u8, size: u64, encoding: u64) !void {
        const index = try self.expectTag(ref, tag.base_type, name);
        try std.testing.expectEqual(@as(?u64, size), self.unit.number(index, at.byte_size));
        try std.testing.expectEqual(@as(?u64, encoding), self.unit.number(index, at.encoding));
    }

    fn expectModifier(self: Check, ref: usize, expected: u64, inner: usize) !void {
        try self.expectTarget(try self.expectTag(ref, expected, ""), inner);
    }

    fn expectMember(
        self: Check,
        record: usize,
        name: []const u8,
        ref: usize,
        offset_attribute: u64,
        offset: u64,
    ) !usize {
        const member = try self.unit.child(record, tag.member, name);
        try self.expectTarget(member, ref);
        try std.testing.expectEqual(@as(?u64, offset), self.unit.number(member, offset_attribute));
        return member;
    }

    fn expectArray(self: Check, ref: usize, element: usize, count: ?u64) !usize {
        const index = try self.expectTag(ref, tag.array_type, "");
        try self.expectTarget(index, element);
        const range = try self.unit.child(index, tag.subrange_type, null);
        try std.testing.expectEqual(count, self.unit.number(range, at.count));
        return index;
    }
};

fn expectScalars(check: Check) !void {
    try check.expectBase(1, "int", 4, encoding_signed);
    try check.expectBase(2, "char", 1, encoding_signed_char);
    try check.expectBase(3, "unsigned char", 1, encoding_unsigned_char);
    try check.expectBase(4, "_Bool", 1, encoding_boolean);
    try check.expectBase(5, "float", 4, encoding_float);
    try check.expectBase(6, "unsigned long", 8, encoding_unsigned);
    try check.expectBase(7, "char16_t", 2, encoding_utf);

    const void_pointer = try check.expectTag(8, tag.pointer_type, "");
    try std.testing.expect(!check.unit.has(void_pointer, at.type_));
    try std.testing.expectEqual(@as(?u64, 8), check.unit.number(void_pointer, at.byte_size));

    try check.expectModifier(9, tag.const_type, 2);
    try check.expectModifier(10, tag.pointer_type, 9);
    try check.expectModifier(11, tag.volatile_type, 1);
    try check.expectModifier(12, tag.restrict_type, 8);
    try check.expectModifier(13, tag.atomic_type, 1);
    try check.expectTarget(try check.expectTag(14, tag.typedef, "size_t"), 6);

    const plain = try check.expectArray(15, 1, 3);
    try std.testing.expect(!check.unit.has(plain, at.gnu_vector));
    _ = try check.expectArray(16, 2, null);
    const vector = try check.expectArray(17, 5, 4);
    try std.testing.expect(check.unit.has(vector, at.gnu_vector));
}

fn expectAggregates(check: Check) !void {
    const unit = check.unit;

    const signature = try check.expectTag(18, tag.subroutine_type, "");
    try check.expectTarget(signature, 1);
    try std.testing.expect(unit.has(signature, at.prototyped));
    try std.testing.expectEqual(@as(usize, 2), unit.childCount(signature, tag.formal_parameter));
    try std.testing.expectEqual(@as(usize, 1), unit.childCount(signature, tag.unspecified_parameters));
    try check.expectModifier(19, tag.pointer_type, 18);

    const node = try check.expectTag(20, tag.structure_type, "node");
    try std.testing.expectEqual(@as(?u64, 24), unit.number(node, at.byte_size));
    _ = try check.expectMember(node, "next", 21, at.data_member_location, 0);
    const low = try check.expectMember(node, "low", 1, at.data_bit_offset, 64);
    try std.testing.expectEqual(@as(?u64, 3), unit.number(low, at.bit_size));
    const high = try check.expectMember(node, "high", 1, at.data_bit_offset, 67);
    try std.testing.expectEqual(@as(?u64, 5), unit.number(high, at.bit_size));
    _ = try check.expectMember(node, "v", 15, at.data_member_location, 12);
    try check.expectModifier(21, tag.pointer_type, 20);

    const number = try check.expectTag(22, tag.union_type, "number");
    try std.testing.expectEqual(@as(usize, 2), unit.childCount(number, tag.member));
    _ = try check.expectMember(number, "l", 6, at.data_member_location, 0);

    const incomplete = try check.expectTag(23, tag.structure_type, "opaque");
    try std.testing.expect(unit.has(incomplete, at.declaration));
    try std.testing.expect(!unit.has(incomplete, at.byte_size));

    const color = try check.expectTag(24, tag.enumeration_type, "color");
    try check.expectTarget(color, 1);
    try std.testing.expectEqual(@as(?u64, 4), unit.number(color, at.byte_size));
    const red = try unit.child(color, tag.enumerator, "red");
    try std.testing.expectEqual(@as(i64, -1), unit.attribute(red, at.const_value).?.signed);
    const green = try unit.child(color, tag.enumerator, "green");
    try std.testing.expectEqual(@as(i64, 5), unit.attribute(green, at.const_value).?.signed);

    const mask = try check.expectTag(25, tag.enumeration_type, "mask");
    const all = try unit.child(mask, tag.enumerator, "all");
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), unit.number(all, at.const_value));

    const unprototyped = try check.expectTag(26, tag.subroutine_type, "");
    try std.testing.expect(!unit.has(unprototyped, at.type_));
    try std.testing.expect(!unit.has(unprototyped, at.prototyped));
}

fn expectSymbols(check: Check) !void {
    const unit = check.unit;

    const counter = try unit.child(0, tag.variable, "counter");
    try check.expectTarget(counter, 14);
    try std.testing.expect(unit.has(counter, at.external));
    try std.testing.expectEqualStrings("counter", try unit.symbolOf(counter, at.location));

    const hidden = try unit.child(0, tag.variable, "hidden");
    try std.testing.expect(!unit.has(hidden, at.external));
    try std.testing.expectEqualStrings("hidden", try unit.symbolOf(hidden, at.location));

    for ([_][]const u8{ "remote", "per_thread" }) |name| {
        const global = try unit.child(0, tag.variable, name);
        try std.testing.expect(!unit.has(global, at.location));
    }

    const function = try unit.child(0, tag.subprogram, "variadic");
    try std.testing.expect(!unit.has(function, at.type_));
    try std.testing.expect(unit.has(function, at.prototyped));
    try std.testing.expectEqual(@as(usize, 1), unit.childCount(function, tag.unspecified_parameters));

    const calls = try unit.child(function, tag.variable, "calls");
    try std.testing.expectEqualStrings("calls", try unit.symbolOf(calls, at.location));
    const vanished = try unit.child(function, tag.variable, "vanished");
    try std.testing.expect(!unit.has(vanished, at.location));
}

test "debug types and static variables are described on all targets" {
    const alloc = std.testing.allocator;

    for ([_]object_types.Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const module = try text.parseModule(alloc, &ctx, types_source);

        const obj = try object.emitObjectBytesForArchFormat(alloc, module, .{ .debug_info = true }, arch, .elf);
        defer alloc.free(obj);

        var unit = try Unit.parse(alloc, obj);
        defer unit.deinit();
        const check = Check{ .unit = &unit, .types = try typeEntries(&unit) };

        try expectScalars(check);
        try expectAggregates(check);
        try expectSymbols(check);
        try reader.expectVerified(alloc, obj);
    }
}
