const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const binary = @import("../../../src/ir/binary/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");

const alloc = std.testing.allocator;

const metadata_source =
    \\file @0 "src/meta.c"
    \\file @1 "src/meta.h"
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
    \\debug_type 19 function 0 ()
    \\debug_type 20 struct "node" size 24 { "next" 21 at 0, "low" 1 at 64 bits 3, "high" 1 at 67 bits 5, "v" 15 at 96 }
    \\debug_type 21 pointer 20
    \\debug_type 22 union "" size 8 { "i" 1 at 0, "l" 6 at 0 }
    \\debug_type 23 struct "opaque"
    \\debug_type 24 union "hidden"
    \\debug_type 25 enum "color" 1 { "red" = -1, "green" = 5 }
    \\debug_type 26 struct "empty" size 0 { }
    \\debug_global "counter" 14 @counter loc 0:1:8
    \\debug_global "remote" 21 @remote loc 1:3:21
    \\global @counter: i64 = 7
    \\extern @remote: i64
    \\local global @calls: i32 = 0
    \\func @walk(%n: i32, ...) -> i32 {
    \\debug_function 1 loc 0:10:5 variadic prototyped
    \\debug_scope 1 in 0 loc 0:12:3
    \\debug_scope 2 in 1 loc 1:13:5
    \\debug_variable "n" 1 loc 0:10:14 parameter 1 %pn
    \\debug_variable "outer" 25 loc 0:12:9 in 1 %outer
    \\debug_variable "inner" 20 loc 1:13:12 in 2 realign 64 %inner
    \\debug_variable "calls" 1 loc 0:14:14 @calls
    \\debug_variable "gone" 21 loc 0:15:8
    \\entry:
    \\  %pn = alloca.i32, align 4
    \\  %outer = alloca.i32, align 4
    \\  %inner = alloca.i64 3, align 8
    \\  store.i32 %pn, %n, loc 0:10:14 prologue
    \\  store.i32 %outer, %n, loc 0:12:9 scope 1
    \\  store.i32 %inner, %n, loc 1:13:12 scope 2
    \\  ret %n, loc 0:16:3
    \\}
    \\func @bare() -> void {
    \\entry:
    \\  ret
    \\}
    \\
;

fn expectEqualMetadata(expected: *const ir.Module, actual: *const ir.Module) !void {
    try std.testing.expectEqualDeep(expected.debug.types.items, actual.debug.types.items);
    try std.testing.expectEqualDeep(expected.debug.globals.items, actual.debug.globals.items);
    try std.testing.expectEqual(expected.functions.items.len, actual.functions.items.len);
    try std.testing.expect(actual.functions.items[1].debug == null);

    const before = expected.functions.items[0].debug.?;
    const after = actual.functions.items[0].debug.?;
    try std.testing.expectEqualDeep(before.loc, after.loc);
    try std.testing.expectEqual(before.result, after.result);
    try std.testing.expectEqual(before.variadic, after.variadic);
    try std.testing.expectEqual(before.prototyped, after.prototyped);
    try std.testing.expectEqualDeep(before.scopes.items, after.scopes.items);
    try std.testing.expectEqual(before.variables.items.len, after.variables.items.len);

    for (before.variables.items, after.variables.items) |variable, copy| {
        try std.testing.expectEqualStrings(variable.name, copy.name);
        try std.testing.expectEqual(variable.type, copy.type);
        try std.testing.expectEqualDeep(variable.loc, copy.loc);
        try std.testing.expectEqual(variable.scope, copy.scope);
        try std.testing.expectEqual(variable.parameter, copy.parameter);
        try std.testing.expectEqual(variable.realign, copy.realign);
        try std.testing.expectEqual(std.meta.activeTag(variable.storage), std.meta.activeTag(copy.storage));
        switch (variable.storage) {
            .none => {},
            .symbol => |symbol| try std.testing.expectEqualStrings(symbol, copy.storage.symbol),
            .address => |value| {
                const found = copy.storage.address;
                try std.testing.expectEqual(ir.Op.alloca, found.op);
                try std.testing.expect(found.block.?.func == actual.functions.items[0]);
                try std.testing.expectEqual(value.id, found.id);
            },
        }
    }

    var instruction = expected.functions.items[0].blocks.items[0].first;
    var copied = actual.functions.items[0].blocks.items[0].first;
    while (instruction) |value| : (instruction = value.next) {
        try std.testing.expectEqualDeep(value.source_loc, copied.?.source_loc);
        copied = copied.?.next;
    }
}

test "debug metadata survives a text round trip" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, metadata_source);
    try verifier.verifyModule(alloc, module);
    try std.testing.expectEqual(@as(usize, 26), module.debug.types.items.len);

    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);
    const reparsed = try text.parseModule(alloc, &ctx, printed);
    try verifier.verifyModule(alloc, reparsed);
    try expectEqualMetadata(module, reparsed);

    const printed_again = try text.printModule(alloc, reparsed);
    defer alloc.free(printed_again);
    try std.testing.expectEqualStrings(printed, printed_again);
}

test "debug metadata survives a binary round trip" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, metadata_source);

    const bytes = try binary.encodeModule(alloc, module);
    defer alloc.free(bytes);
    const decoded = try binary.decodeModule(alloc, &ctx, bytes);
    try verifier.verifyModule(alloc, decoded);
    try expectEqualMetadata(module, decoded);

    const encoded_again = try binary.encodeModule(alloc, decoded);
    defer alloc.free(encoded_again);
    try std.testing.expectEqualSlices(u8, bytes, encoded_again);
}

test "malformed debug metadata text is rejected" {
    const cases = [_]struct {
        source: []const u8,
        expected: anyerror,
    }{
        .{
            .source = "debug_type 2 pointer 0\n",
            .expected = error.InvalidDebugInfo,
        },
        .{
            .source = "debug_global \"g\" 0 @g loc 0:1:1\n",
            .expected = error.InvalidSourceFile,
        },
        .{
            .source = "file @0 \"a.c\"\nfunc @f() -> void {\ndebug_scope 1 in 0 loc 0:1:1\nentry:\n  ret\n}\n",
            .expected = error.InvalidDebugInfo,
        },
        .{
            .source =
            \\file @0 "a.c"
            \\debug_type 1 base "int" 4 signed
            \\func @f() -> void {
            \\debug_function 0 loc 0:1:1
            \\debug_variable "x" 1 loc 0:2:1 %nothing
            \\entry:
            \\  ret
            \\}
            \\
            ,
            .expected = error.UndefinedValue,
        },
    };

    for (cases) |case| {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        try std.testing.expectError(case.expected, text.parseModule(alloc, &ctx, case.source));
    }
}

const Corruption = *const fn (module: *ir.Module) void;

fn typeOf(module: *ir.Module, ref: ir.debug.TypeRef) *ir.debug.Type {
    return module.debug.get(ref).?;
}

fn described(module: *ir.Module) *ir.debug.Function {
    return module.functions.items[0].debug.?;
}

fn variableAt(module: *ir.Module, index: usize) *ir.debug.Variable {
    return &described(module).variables.items[index];
}

const corruptions = struct {
    fn emptyBase(module: *ir.Module) void {
        typeOf(module, 1).base.size = 0;
    }

    fn hugeBase(module: *ir.Module) void {
        typeOf(module, 1).base.size = 65;
    }

    fn quotedName(module: *ir.Module) void {
        typeOf(module, 1).base.name = "a\"b";
    }

    fn danglingPointer(module: *ir.Module) void {
        typeOf(module, 8).pointer = 1000;
    }

    fn arrayOfVoid(module: *ir.Module) void {
        typeOf(module, 15).array.element = 0;
    }

    fn voidParameterType(module: *ir.Module) void {
        typeOf(module, 18).function.params = &.{0};
    }

    fn membersWithoutBody(module: *ir.Module) void {
        typeOf(module, 20).record.complete = false;
    }

    fn voidMember(module: *ir.Module) void {
        typeOf(module, 26).record.members = &.{.{ .type = 0, .bit_offset = 0 }};
    }

    fn memberPastEnd(module: *ir.Module) void {
        typeOf(module, 20).record.size = 8;
    }

    fn wideBitField(module: *ir.Module) void {
        typeOf(module, 26).record.size = 16;
        typeOf(module, 26).record.members = &.{.{ .type = 1, .bit_offset = 0, .bit_size = 33 }};
    }

    fn enumOfPointer(module: *ir.Module) void {
        typeOf(module, 25).enumeration.underlying = 8;
    }

    fn selfTypedef(module: *ir.Module) void {
        typeOf(module, 14).typedef.type = 14;
    }

    fn selfContainingRecord(module: *ir.Module) void {
        typeOf(module, 26).record.size = 64;
        typeOf(module, 26).record.members = &.{.{ .type = 26, .bit_offset = 0 }};
    }

    fn globalType(module: *ir.Module) void {
        module.debug.globals.items[0].type = 1000;
    }

    fn globalFile(module: *ir.Module) void {
        module.debug.globals.items[0].loc.file = 2;
    }

    fn functionResult(module: *ir.Module) void {
        described(module).result = 1000;
    }

    fn scopeParent(module: *ir.Module) void {
        described(module).scopes.items[0].parent = 1;
    }

    fn variableName(module: *ir.Module) void {
        variableAt(module, 0).name = "";
    }

    fn variableType(module: *ir.Module) void {
        variableAt(module, 0).type = 0;
    }

    fn variableScope(module: *ir.Module) void {
        variableAt(module, 1).scope = 3;
    }

    fn variableRealign(module: *ir.Module) void {
        variableAt(module, 2).realign = 24;
    }

    fn storageNotAlloca(module: *ir.Module) void {
        var instruction = module.functions.items[0].blocks.items[0].first;
        while (instruction) |value| : (instruction = value.next) {
            if (value.op == .store) break;
        }
        variableAt(module, 0).storage = .{ .address = instruction.? };
    }

    fn storageOfOtherFunction(module: *ir.Module) void {
        const other = &module.functions.items[1].debug;
        other.* = described(module);
    }

    fn instructionScope(module: *ir.Module) void {
        module.functions.items[0].blocks.items[0].last.?.source_loc.?.scope = 3;
    }
};

test "the verifier rejects malformed debug metadata" {
    const cases = @typeInfo(corruptions).@"struct".decl_names;
    inline for (cases) |name| {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const module = try text.parseModule(alloc, &ctx, metadata_source);
        try verifier.verifyModule(alloc, module);

        const corrupt: Corruption = @field(corruptions, name);
        corrupt(module);
        std.testing.expectError(error.InvalidDebugInfo, verifier.verifyModule(alloc, module)) catch |err| {
            std.debug.print("accepted corruption: {s}\n", .{name});
            return err;
        };
    }
}
