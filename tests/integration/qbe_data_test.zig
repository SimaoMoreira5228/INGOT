const std = @import("std");
const ir = @import("../../src/ir/mod.zig");
const qbe = @import("../../src/frontend/qbe/mod.zig");
const qbe_test = @import("qbe_test.zig");
const importErr = qbe_test.importErr;

test "malformed input errors" {
    try std.testing.expectError(error.InvalidToken, importErr("%"));
    try std.testing.expectError(error.UnterminatedString, importErr("data $x = { b \"abc }"));
    try std.testing.expectError(error.UnexpectedEof, importErr("function w $f() { @start ret 1"));
    try std.testing.expectError(error.UnknownOp, importErr("function w $f() {\n@start\n%x =w frobnicate 1\nret 1\n}"));
    try std.testing.expectError(error.UndefinedValue, importErr("function w $f() {\n@start\nret %nope\n}"));
    try std.testing.expectError(error.UndefinedBlock, importErr("function w $f() {\n@start\njmp @missing\n}"));
    try std.testing.expectError(error.DuplicateBlock, importErr("function w $f() {\n@a\nret 1\n@a\nret 2\n}"));
    try std.testing.expectError(error.DuplicateValue, importErr("function w $f() {\n@start\n%x =w copy 1\n%x =w copy 2\nret %x\n}"));
    try std.testing.expectError(error.MissingTerminator, importErr("function w $f() {\n@start\n%x =w copy 1\n}"));
    try std.testing.expectError(error.MissingPhiIncoming, importErr(
        "function w $f(w %c) {\n@start\njnz %c, @a, @b\n@a\njmp @end\n@b\njmp @end\n@end\n%x =w phi @a 1\nret %x\n}",
    ));
    try std.testing.expectError(error.DuplicatePhiPredecessor, importErr(
        "function w $f() {\n@start\njmp @end\n@end\n%x =w phi @start 1, @start 2\nret %x\n}",
    ));
    try std.testing.expectError(error.InvalidReturn, importErr("function w $f() {\n@start\nret\n}"));
    try std.testing.expectError(error.InvalidReturn, importErr("function $f() {\n@start\nret 1\n}"));
    try std.testing.expectError(error.UnsupportedAggregateType, importErr("function :t $f() {\n@start\nret\n}"));
    try std.testing.expectError(error.UnsupportedEnvParameter, importErr("function w $f(env %e) {\n@start\nret 0\n}"));
    try std.testing.expectError(error.UnsupportedDataRelocation, importErr("data $a = { l 0 }\ndata $b = { w $a }"));
    try std.testing.expectError(error.InvalidAlignment, importErr("data $x = align 3 { b 1 }"));
    try std.testing.expectError(error.InvalidAlignment, importErr("data $x = { align 6, b 1 }"));
    try std.testing.expectError(error.InvalidNumber, importErr("function w $f() {\n@start\n%x =w copy 0xzz\nret %x\n}"));
    try std.testing.expectError(error.InvalidEscape, importErr("data $x = { b \"\\q\" }"));
    try std.testing.expectError(error.EmptyData, importErr("data $x = {}"));
    try std.testing.expectError(error.BlockTerminated, importErr(
        "function w $f() {\n@start\nret 1\njmp @start\n}",
    ));
}

test "data references to symbols become global relocations" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const module = try qbe.importModule(std.testing.allocator, &ctx,
        \\data $text = { b "hi", b 0 }
        \\data $table = { l $text, l $text + 1, w 7 }
    );
    const table = module.global_map.get("table").?;
    try std.testing.expectEqual(@as(usize, 2), table.relocs.len);
    try std.testing.expectEqual(@as(u32, 8), table.relocs[1].offset);
    try std.testing.expectEqual(@as(i64, 1), table.relocs[1].addend);
    try std.testing.expectEqualStrings("text", table.relocs[1].symbol);
}

test "a variadic call keeps the position of its ellipsis" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const module = try qbe.importModule(std.testing.allocator, &ctx,
        \\export function w $main() {
        \\@start
        \\  %r =w call $printf(l 0, ..., d d_1.5)
        \\  ret %r
        \\}
    );
    const entry = module.findFunction("main").?.entry.?;
    var current = entry.first;
    while (current) |value| : (current = value.next) {
        if (value.op != .call) continue;
        try std.testing.expectEqual(@as(?u32, 1), value.extra.call.named_args);
        return;
    }
    return error.TestUnexpectedResult;
}

test "variadic definitions import with their va instructions" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const module = try qbe.importModule(std.testing.allocator, &ctx,
        \\export function l $first(w %n, ...) {
        \\@start
        \\  %ap =l alloc8 32
        \\  vastart %ap
        \\  %x =l vaarg %ap
        \\  ret %x
        \\}
    );
    try std.testing.expect(module.findFunction("first").?.variadic);
}

test "symbols without export are local" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const module = try qbe.importModule(std.testing.allocator, &ctx,
        \\data $hidden = { w 1 }
        \\export data $shown = { w 2 }
        \\function $helper() {
        \\@start
        \\  ret
        \\}
        \\export function $entry() {
        \\@start
        \\  ret
        \\}
    );
    try std.testing.expectEqual(ir.Linkage.local, module.global_map.get("hidden").?.linkage);
    try std.testing.expectEqual(ir.Linkage.exported, module.global_map.get("shown").?.linkage);
    try std.testing.expectEqual(ir.Linkage.local, module.findFunction("helper").?.linkage);
    try std.testing.expectEqual(ir.Linkage.exported, module.findFunction("entry").?.linkage);
}

test "thread data and thread operands mark globals thread-local" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const module = try qbe.importModule(std.testing.allocator, &ctx,
        \\thread export data $mine = { w 1 }
        \\export function w $read() {
        \\@start
        \\  %x =w loadw thread $theirs
        \\  ret %x
        \\}
    );
    try std.testing.expect(module.global_map.get("mine").?.thread_local);
    try std.testing.expect(module.global_map.get("theirs").?.thread_local);
    try std.testing.expect(module.global_map.get("theirs").?.is_extern);
}
