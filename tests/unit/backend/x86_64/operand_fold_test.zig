const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const types = @import("../../../../src/ir/types.zig");
const builder_mod = @import("../../../../src/ir/builder.zig");
const codegen = @import("../../../../src/backend/x86_64/mod.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");

const Jit = jit_mod.Jit;
const FunctionBuilder = builder_mod.FunctionBuilder;
const Type = types.Type;

fn release(compiled: codegen.CompiledModule) void {
    std.testing.allocator.free(compiled.text);
    std.testing.allocator.free(compiled.functions);
    std.testing.allocator.free(compiled.relocs);
    std.testing.allocator.free(compiled.data);
    std.testing.allocator.free(compiled.globals);
    std.testing.allocator.free(compiled.traps);
}

fn textOf(compiled: codegen.CompiledModule, name: []const u8) ![]const u8 {
    for (compiled.functions) |func| {
        if (std.mem.eql(u8, func.name, name)) return compiled.text[func.offset..][0..func.size];
    }
    return error.TestUnexpectedResult;
}

test "a returned constant is made in rax" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("returned_constant");
    const i32_ty = try ctx.typeInt(32);

    const ten = try mod.createFunction("ten", .c, &.{}, i32_ty);
    {
        var fb = try FunctionBuilder.init(ten);
        _ = try fb.ret(try fb.constInt(i32_ty, 10));
    }

    const compiled = try codegen.compileModule(std.testing.allocator, mod, .{ .opt_level = 2 });
    defer release(compiled);

    try std.testing.expect(std.mem.endsWith(u8, try textOf(compiled, "ten"), &.{ 0xB8, 10, 0, 0, 0, 0xC3 }));
}

test "constants are stored to globals and locals without a register" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("stored_constants");

    const i8_ty = try ctx.typeInt(8);
    const i16_ty = try ctx.typeInt(16);
    const i32_ty = try ctx.typeInt(32);
    const i64_ty = try ctx.typeInt(64);
    const void_ty = try ctx.typeVoid();

    const bytes: [8]u8 = @splat(0);
    const widths = [_]*const Type{ i8_ty, i16_ty, i32_ty, i64_ty };
    const names = [_][]const u8{ "g8", "g16", "g32", "g64" };
    var globals: [widths.len]*ir.Global = undefined;
    for (&globals, widths, names) |*global, ty, name| {
        global.* = try mod.createGlobal(name, ty, false);
        global.*.init = bytes[0 .. ty.bits / 8];
    }

    const fill = try mod.createFunction("fill", .c, &.{}, void_ty);
    {
        var fb = try FunctionBuilder.init(fill);
        for (globals, widths) |global, ty| {
            const value = try fb.constInt(ty, -2);
            _ = try fb.store(try fb.globalAddr(global), value, .{ .alignment = 1 });
        }
        _ = try fb.ret(null);
    }

    const sum = try mod.createFunction("sum", .c, &.{}, i64_ty);
    {
        var fb = try FunctionBuilder.init(sum);
        var total = try fb.constInt(i64_ty, 0);
        for (globals, widths) |global, ty| {
            var value = try fb.load(ty, try fb.globalAddr(global), .{ .alignment = 1 });
            if (ty.bits < 64) value = try fb.convert(.sext, value, i64_ty);
            total = try fb.binary(.add, total, value, .{});
        }
        _ = try fb.ret(total);
    }

    const compiled = try codegen.compileModule(std.testing.allocator, mod, .{ .opt_level = 2 });
    defer release(compiled);

    // NOTE: each addend steps back over the immediate that follows the displacement.
    var seen: usize = 0;
    const addends = [_]i64{ -5, -6, -8, -8 };
    for (compiled.relocs) |reloc| {
        if (seen == addends.len) break;
        try std.testing.expectEqualStrings(names[seen], reloc.symbol);
        try std.testing.expectEqual(addends[seen], reloc.addend);
        seen += 1;
    }
    try std.testing.expectEqual(addends.len, seen);

    var jit = Jit.init(std.testing.allocator);
    defer jit.deinit();
    try jit.addModule(mod, .{ .opt_level = 2 });
    const fill_fn: *const fn () callconv(.c) void = @ptrCast(@alignCast(jit.lookup("fill").?));
    const sum_fn: *const fn () callconv(.c) i64 = @ptrCast(@alignCast(jit.lookup("sum").?));

    fill_fn();
    try std.testing.expectEqual(@as(i64, -8), sum_fn());
}
