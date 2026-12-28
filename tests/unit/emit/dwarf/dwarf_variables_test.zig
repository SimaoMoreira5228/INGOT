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

const vars_source =
    \\file @0 "src/vars.c"
    \\debug_type 1 base "long" 8 signed
    \\debug_type 2 base "double" 8 float
    \\func @simple(%sa: i64, %sb: i64) -> i64 {
    \\debug_function 1 loc 0:3:6 prototyped
    \\debug_variable "sb" 1 loc 0:3:26 parameter 2 %b
    \\debug_variable "sa" 1 loc 0:3:18 parameter 1 %a
    \\debug_variable "st" 1 loc 0:4:8 %st
    \\entry:
    \\  %a = alloca.i64, align 8
    \\  %b = alloca.i64, align 8
    \\  %st = alloca.i64, align 8
    \\  store.i64 %a, %sa, loc 0:3:18
    \\  store.i64 %b, %sb, loc 0:3:26
    \\  %va = load.i64 %a, loc 0:4:13
    \\  %vb = load.i64 %b, loc 0:4:17
    \\  %sum = add.i64 %va, %vb, loc 0:4:15
    \\  store.i64 %st, %sum, loc 0:4:8
    \\  ret %sum, loc 0:5:3
    \\}
    \\func @pressure(%xa: i64, %xb: i64) -> i64 {
    \\debug_function 1 loc 0:10:6 prototyped
    \\debug_scope 1 in 0 loc 0:13:3
    \\debug_variable "pa" 1 loc 0:10:20 parameter 1 %a
    \\debug_variable "pb" 1 loc 0:10:28 parameter 2 %b
    \\debug_variable "big" 1 loc 0:11:8 %big
    \\debug_variable "pcall" 1 loc 0:12:8 %pcall
    \\debug_variable "total" 1 loc 0:14:10 in 1 %total
    \\debug_variable "gone" 1 loc 0:15:8
    \\entry:
    \\  %a = alloca.i64, align 8
    \\  %b = alloca.i64, align 8
    \\  %big = alloca.i64 40, align 8
    \\  %pcall = alloca.i64, align 8
    \\  %total = alloca.i64, align 8
    \\  store.i64 %a, %xa, loc 0:10:20
    \\  store.i64 %b, %xb, loc 0:10:28
    \\  %pv0 = add.i64 %xa, %xb, loc 0:12:3
    \\  %pv1 = add.i64 %pv0, %xa, loc 0:12:3
    \\  %pv2 = add.i64 %pv1, %xb, loc 0:12:3
    \\  %pv3 = add.i64 %pv2, %xa, loc 0:12:3
    \\  %pv4 = add.i64 %pv3, %xb, loc 0:12:3
    \\  %pv5 = add.i64 %pv4, %xa, loc 0:12:3
    \\  %pv6 = add.i64 %pv5, %xb, loc 0:12:3
    \\  %pv7 = add.i64 %pv6, %xa, loc 0:12:3
    \\  %call = call.i64 @helper(%pv0), loc 0:12:14
    \\  store.i64 %pcall, %call, loc 0:12:8
    \\  %s0 = add.i64 %pv0, %call, loc 0:14:3 scope 1
    \\  %s1 = add.i64 %s0, %pv1, loc 0:14:3 scope 1
    \\  store.i64 %total, %s1, loc 0:14:10 scope 1
    \\  %s2 = add.i64 %s1, %pv2, loc 0:16:3
    \\  %s3 = add.i64 %s2, %pv3, loc 0:16:3
    \\  %s4 = add.i64 %s3, %pv4, loc 0:16:3
    \\  %s5 = add.i64 %s4, %pv5, loc 0:17:5 scope 1
    \\  %s6 = add.i64 %s5, %pv6, loc 0:17:5 scope 1
    \\  store.i64 %total, %s6, loc 0:17:5 scope 1
    \\  %s7 = add.i64 %s6, %pv7, loc 0:18:3
    \\  ret %s7, loc 0:19:3
    \\}
    \\func @helper(%hx: i64) -> i64 {
    \\debug_function 1 loc 0:30:6 prototyped
    \\debug_variable "hx" 1 loc 0:30:18 parameter 1 %h
    \\entry:
    \\  %h = alloca.i64, align 8
    \\  store.i64 %h, %hx, loc 0:30:18
    \\  %v = load.i64 %h, loc 0:31:10
    \\  %r = add.i64 %v, %v, loc 0:31:12
    \\  ret %r, loc 0:31:3
    \\}
    \\func @floats(%xa: f64, %xb: f64) -> f64 {
    \\debug_function 2 loc 0:40:8 prototyped
    \\debug_variable "fa" 2 loc 0:40:22 parameter 1 %a
    \\debug_variable "fb" 2 loc 0:40:32 parameter 2 %b
    \\debug_variable "fr" 2 loc 0:41:10 %r
    \\entry:
    \\  %a = alloca.f64, align 8
    \\  %b = alloca.f64, align 8
    \\  %r = alloca.f64, align 8
    \\  store.f64 %a, %xa, loc 0:40:22
    \\  store.f64 %b, %xb, loc 0:40:32
    \\  %va = load.f64 %a, loc 0:41:15
    \\  %vb = load.f64 %b, loc 0:41:20
    \\  %s = fadd.f64 %va, %vb, loc 0:41:18
    \\  store.f64 %r, %s, loc 0:41:10
    \\  ret %s, loc 0:42:3
    \\}
    \\func @bare(%named: i64) -> i64 {
    \\entry:
    \\  %local = alloca.i64, align 8
    \\  store.i64 %local, %named
    \\  %value = load.i64 %local
    \\  ret %value
    \\}
    \\
;

const cfa_expression = [_]u8{0x9c};

const Expected = struct {
    function: []const u8,
    name: []const u8,
    type_name: []const u8,
    line: u64,
    column: u64,
    parameter: bool,
    // NOTE: for x86-64, AArch64 and RISC-V in turn.
    offsets: [3]i64,
};

fn param(function: []const u8, name: []const u8, line: u64, column: u64, offsets: [3]i64) Expected {
    return .{
        .function = function,
        .name = name,
        .type_name = "long",
        .line = line,
        .column = column,
        .parameter = true,
        .offsets = offsets,
    };
}

fn local(function: []const u8, name: []const u8, line: u64, column: u64, offsets: [3]i64) Expected {
    var expected = param(function, name, line, column, offsets);
    expected.parameter = false;
    return expected;
}

fn float(expected: Expected) Expected {
    var out = expected;
    out.type_name = "double";
    return out;
}

const expected_variables = [_]Expected{
    param("simple", "sa", 3, 18, .{ -40, -48, -48 }),
    param("simple", "sb", 3, 26, .{ -32, -40, -40 }),
    local("simple", "st", 4, 8, .{ -24, -32, -32 }),
    param("pressure", "pa", 10, 20, .{ -432, -448, -448 }),
    param("pressure", "pb", 10, 28, .{ -424, -440, -440 }),
    local("pressure", "big", 11, 8, .{ -416, -432, -432 }),
    local("pressure", "pcall", 12, 8, .{ -96, -112, -112 }),
    param("helper", "hx", 30, 18, .{ -24, -32, -32 }),
    float(param("floats", "fa", 40, 22, .{ -40, -48, -48 })),
    float(param("floats", "fb", 40, 32, .{ -32, -40, -40 })),
    float(local("floats", "fr", 41, 10, .{ -24, -32, -32 })),
};

const total_offsets = [3]i64{ -88, -104, -104 };

const arches = [_]object_types.Arch{ .x86_64, .aarch64, .riscv64 };

fn subprogram(unit: *const Unit, name: []const u8) !usize {
    return unit.child(0, tag.subprogram, name);
}

fn expectVariable(unit: *const Unit, parent: usize, expected: Expected, offset: i64) !void {
    const kind = if (expected.parameter) tag.formal_parameter else tag.variable;
    const entry = try unit.child(parent, kind, expected.name);
    const described = try unit.target(entry, at.type_);
    try std.testing.expectEqualStrings(expected.type_name, unit.nameOf(described));
    try std.testing.expectEqual(@as(?u64, expected.line), unit.number(entry, at.decl_line));
    try std.testing.expectEqual(@as(?u64, expected.column), unit.number(entry, at.decl_column));
    try std.testing.expectEqual(offset, try reader.frameOffset(try unit.expression(entry, at.location)));
}

// NOTE: a scope split into two runs of code is one block for each, and each lists its variables.
fn expectSplitScope(unit: *const Unit, function: usize, offset: i64) !void {
    try std.testing.expectEqual(@as(usize, 2), unit.childCount(function, tag.lexical_block));
    const low = unit.number(function, at.low_pc).?;
    const high = low + unit.number(function, at.high_pc).?;

    var previous_end = low;
    for (unit.dies, 0..) |entry, block| {
        if (entry.parent != function or entry.tag != tag.lexical_block) continue;
        const start = unit.number(block, at.low_pc).?;
        const length = unit.number(block, at.high_pc).?;
        try std.testing.expect(start > previous_end);
        try std.testing.expect(length > 0);
        previous_end = start + length;

        const total = try unit.child(block, tag.variable, "total");
        try std.testing.expectEqual(offset, try reader.frameOffset(try unit.expression(total, at.location)));
    }
    try std.testing.expect(previous_end <= high);
    try std.testing.expectError(error.MissingEntry, unit.child(function, tag.variable, "total"));
}

test "debug variables have frame locations on all targets" {
    const alloc = std.testing.allocator;

    for (arches, 0..) |arch, arch_index| {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const module = try text.parseModule(alloc, &ctx, vars_source);

        const plain = try object.emitObjectBytesForArchFormat(alloc, module, .{}, arch, .elf);
        defer alloc.free(plain);
        const debug = try object.emitObjectBytesForArchFormat(alloc, module, .{ .debug_info = true }, arch, .elf);
        defer alloc.free(debug);

        try std.testing.expectEqualSlices(
            u8,
            reader.sectionBytes(plain, ".text").?,
            reader.sectionBytes(debug, ".text").?,
        );
        for ([_][]const u8{ ".debug_info", ".debug_abbrev", ".debug_str" }) |name| {
            try std.testing.expect(reader.findSection(plain, name) == null);
            try std.testing.expect(reader.findSection(debug, name) != null);
        }

        var unit = try Unit.parse(alloc, debug);
        defer unit.deinit();

        for ([_][]const u8{ "simple", "pressure", "helper", "floats", "bare" }) |name| {
            const function = try subprogram(&unit, name);
            try std.testing.expectEqualSlices(u8, &cfa_expression, try unit.expression(function, at.frame_base));
        }
        for (expected_variables) |expected| {
            const function = try subprogram(&unit, expected.function);
            try expectVariable(&unit, function, expected, expected.offsets[arch_index]);
        }

        const pressure = try subprogram(&unit, "pressure");
        try expectSplitScope(&unit, pressure, total_offsets[arch_index]);

        const gone = try unit.child(pressure, tag.variable, "gone");
        try std.testing.expect(!unit.has(gone, at.location));

        const bare = try subprogram(&unit, "bare");
        for (unit.dies) |entry| {
            try std.testing.expect(entry.parent != bare);
        }
        try std.testing.expect(!unit.has(bare, at.type_));
        try std.testing.expect(!unit.has(bare, at.decl_line));

        // NOTE: parameters are listed by position, whatever order they were described in.
        const simple = try subprogram(&unit, "simple");
        const first = try unit.child(simple, tag.formal_parameter, null);
        try std.testing.expectEqualStrings("sa", unit.nameOf(first));

        try reader.expectVerified(alloc, debug);
    }
}
