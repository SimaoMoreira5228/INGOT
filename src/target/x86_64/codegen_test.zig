const std = @import("std");
const ir = @import("../../ir/ir.zig");
const types = @import("../../ir/types.zig");
const verifier = @import("../../ir/verifier.zig");
const builder_mod = @import("../../ir/builder.zig");
const FunctionBuilder = builder_mod.FunctionBuilder;
const Type = types.Type;
const RelocKind = codegen.RelocKind;
const codegen = @import("codegen.zig");
const encode = @import("encode.zig");
const elf = @import("../../emit/elf.zig");
const object = @import("../../emit/object.zig");

fn buildAdd(ctx: *ir.Context) !*ir.Function {
    const mod = try ctx.createModule("add_mod");
    const i64_ty = try ctx.typeInt(64);
    const params = [_]*const types.Type{ i64_ty, i64_ty };
    const func = try mod.createFunction("add", .c, &params, i64_ty);
    var fb = try builder_mod.FunctionBuilder.init(func);
    const a = try fb.paramVar(0, "a");
    const b = try fb.paramVar(1, "b");
    const sum = try fb.binary(.add, try fb.use(a), try fb.use(b), .{});
    _ = try fb.ret(sum);
    return func;
}

test "compile add to text and ELF object" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const func = try buildAdd(&ctx);
    const mod = func.module;

    const compiled = try codegen.compileModule(std.testing.allocator, mod, .{});
    defer {
        std.testing.allocator.free(compiled.text);
        std.testing.allocator.free(compiled.functions);
        std.testing.allocator.free(compiled.relocs);
        std.testing.allocator.free(compiled.data);
        std.testing.allocator.free(compiled.globals);
    }
    try std.testing.expect(compiled.text.len > 0);
    try std.testing.expectEqual(@as(usize, 1), compiled.functions.len);
    try std.testing.expectEqual(@as(u32, 0), compiled.functions[0].offset);
    try std.testing.expectEqual(@as(usize, 0), compiled.relocs.len);

    const object_file = try elf.emitElf64(std.testing.allocator, compiled.text, compiled.functions, compiled.relocs, compiled.data, compiled.globals);
    defer std.testing.allocator.free(object_file);
    try std.testing.expect(object_file.len >= 64);
    try std.testing.expectEqualSlices(u8, "\x7fELF", object_file[0..4]);
    try std.testing.expectEqual(@as(u8, 2), object_file[4]);
    try std.testing.expectEqual(@as(u8, 1), object_file[5]);
}

test "compile direct and external call relocations" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("relocs");
    const i64_ty = try ctx.typeInt(64);

    const helper = try mod.createFunction("helper", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(helper);
        const x = try fb.paramVar(0, "x");
        const one = try fb.constInt(i64_ty, 1);
        _ = try fb.ret(try fb.binary(.add, try fb.use(x), one, .{}));
    }
    const caller = try mod.createFunction("caller", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(caller);
        const x = try fb.paramVar(0, "x");
        const result = try fb.call(.{ .function = helper }, &.{try fb.use(x)}, i64_ty, .c);
        _ = try fb.ret(result);
    }
    const extern_caller = try mod.createFunction("extern_caller", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(extern_caller);
        const x = try fb.paramVar(0, "x");
        const result = try fb.call(.{ .symbol = "external_fn" }, &.{try fb.use(x)}, i64_ty, .c);
        _ = try fb.ret(result);
    }

    const compiled = try codegen.compileModule(std.testing.allocator, mod, .{});
    defer {
        std.testing.allocator.free(compiled.text);
        std.testing.allocator.free(compiled.functions);
        std.testing.allocator.free(compiled.relocs);
        std.testing.allocator.free(compiled.data);
        std.testing.allocator.free(compiled.globals);
    }

    try std.testing.expectEqual(@as(usize, 3), compiled.functions.len);
    for (compiled.functions, 0..) |func, i| {
        try std.testing.expectEqual(@as(u32, 0), func.offset % 16);
        try std.testing.expect(func.size > 0);
        if (i > 0) {
            try std.testing.expect(func.offset >= compiled.functions[i - 1].offset + compiled.functions[i - 1].size);
        }
    }
    try std.testing.expectEqualStrings("helper", compiled.functions[0].name);
    try std.testing.expectEqualStrings("caller", compiled.functions[1].name);
    try std.testing.expectEqualStrings("extern_caller", compiled.functions[2].name);

    const expected_symbols = [_][]const u8{ "helper", "external_fn" };
    try std.testing.expectEqual(expected_symbols.len, compiled.relocs.len);
    for (compiled.relocs, expected_symbols) |reloc, symbol| {
        try std.testing.expectEqual(RelocKind.call32, reloc.kind);
        try std.testing.expectEqual(@as(i64, -4), reloc.addend);
        try std.testing.expectEqualStrings(symbol, reloc.symbol);
        const field: usize = reloc.offset;
        try std.testing.expect(field >= 1);
        try std.testing.expect(field + 4 <= compiled.text.len);
        try std.testing.expectEqual(@as(u8, 0xE8), compiled.text[field - 1]);
        try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, compiled.text[field..][0..4]);
    }

    const object_bytes = try object.emitObjectBytes(std.testing.allocator, mod, .{});
    defer std.testing.allocator.free(object_bytes);
    try std.testing.expectEqualSlices(u8, "\x7fELF", object_bytes[0..4]);
    try std.testing.expect(std.mem.indexOf(u8, object_bytes, "helper") != null);
    try std.testing.expect(std.mem.indexOf(u8, object_bytes, "external_fn") != null);
}

fn buildOptimizable(ctx: *ir.Context) !*ir.Function {
    const mod = try ctx.createModule("opt_mod");
    const i64_ty = try ctx.typeInt(64);
    const params = [_]*const types.Type{i64_ty};
    const func = try mod.createFunction("opt", .c, &params, i64_ty);
    var fb = try builder_mod.FunctionBuilder.init(func);
    const x = try fb.paramVar(0, "x");
    const xv = try fb.use(x);
    _ = try fb.binary(.mul, xv, xv, .{});
    const one = try fb.constInt(i64_ty, 1);
    const two = try fb.constInt(i64_ty, 2);
    const three = try fb.binary(.add, one, two, .{});
    const result = try fb.binary(.add, xv, three, .{});
    _ = try fb.ret(result);
    return func;
}

fn countOp(func: *ir.Function, op: ir.Op) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |v| : (cur = v.next) {
            if (v.op == op) count += 1;
        }
    }
    return count;
}

test "compile options accept optimization levels" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const func = try buildOptimizable(&ctx);
    const mod = func.module;

    const first = try codegen.compileModule(std.testing.allocator, mod, .{});
    defer {
        std.testing.allocator.free(first.text);
        std.testing.allocator.free(first.functions);
        std.testing.allocator.free(first.relocs);
        std.testing.allocator.free(first.data);
        std.testing.allocator.free(first.globals);
    }
    const unoptimized = try codegen.compileModule(std.testing.allocator, mod, .{ .opt_level = 0 });
    defer {
        std.testing.allocator.free(unoptimized.text);
        std.testing.allocator.free(unoptimized.functions);
        std.testing.allocator.free(unoptimized.relocs);
        std.testing.allocator.free(unoptimized.data);
        std.testing.allocator.free(unoptimized.globals);
    }
    const second = try codegen.compileModule(std.testing.allocator, mod, .{ .opt_level = 2, .debug_info = true });
    defer {
        std.testing.allocator.free(second.text);
        std.testing.allocator.free(second.functions);
        std.testing.allocator.free(second.relocs);
        std.testing.allocator.free(second.data);
        std.testing.allocator.free(second.globals);
    }

    try verifier.verifyModule(std.testing.allocator, mod);
    try std.testing.expectEqualSlices(u8, first.text, unoptimized.text);
    try std.testing.expect(second.text.len < first.text.len);
    try std.testing.expectEqual(first.functions.len, second.functions.len);
    try std.testing.expectEqual(@as(usize, 0), countOp(func, .mul));
}

test "compile rejects invalid IR before emission" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("invalid");
    const i64_ty = try ctx.typeInt(64);
    const func = try mod.createFunction("f", .c, &.{i64_ty}, i64_ty);
    _ = try FunctionBuilder.init(func);
    try std.testing.expectError(error.MissingTerminator, codegen.compileModule(std.testing.allocator, mod, .{}));
}

test "jit unsupported constructs return errors" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const i64_ty = try ctx.typeInt(64);

    {
        const mod = try ctx.createModule("too_many_int");
        const params = [_]*const Type{ i64_ty, i64_ty, i64_ty, i64_ty, i64_ty, i64_ty, i64_ty };
        const func = try mod.createFunction("f", .c, &params, i64_ty);
        var fb = try FunctionBuilder.init(func);
        const zero = try fb.constInt(i64_ty, 0);
        _ = try fb.ret(zero);
        try std.testing.expectError(error.Unsupported, codegen.compileModule(std.testing.allocator, mod, .{}));
    }

    {
        const mod = try ctx.createModule("too_many_float");
        const f64_ty = try ctx.typeFloat(64);
        const params = [_]*const Type{ f64_ty, f64_ty, f64_ty, f64_ty, f64_ty, f64_ty, f64_ty, f64_ty, f64_ty };
        const func = try mod.createFunction("f", .c, &params, f64_ty);
        var fb = try FunctionBuilder.init(func);
        const zero = try fb.constFloat(f64_ty, 0);
        _ = try fb.ret(zero);
        try std.testing.expectError(error.Unsupported, codegen.compileModule(std.testing.allocator, mod, .{}));
    }

    {
        const mod = try ctx.createModule("dynamic_alloca");
        const params = [_]*const Type{i64_ty};
        const func = try mod.createFunction("f", .c, &params, i64_ty);
        var fb = try FunctionBuilder.init(func);
        const n = try fb.paramVar(0, "n");
        const buf = try fb.alloca(i64_ty, try fb.use(n), 8);
        const one = try fb.constInt(i64_ty, 1);
        _ = try fb.ret(one);
        _ = buf;
        try std.testing.expectError(error.Unsupported, codegen.compileModule(std.testing.allocator, mod, .{}));
    }

    {
        const mod = try ctx.createModule("i128_op");
        const i128_ty = try ctx.typeInt(128);
        const func = try mod.createFunction("f", .c, &.{}, i128_ty);
        var fb = try FunctionBuilder.init(func);
        const value = try fb.constInt(i128_ty, 1);
        _ = try fb.ret(value);
        try std.testing.expectError(error.Unsupported, codegen.compileModule(std.testing.allocator, mod, .{}));
    }

    {
        const mod = try ctx.createModule("f16_op");
        const f16_ty = try ctx.typeFloat(16);
        const func = try mod.createFunction("f", .c, &.{}, f16_ty);
        var fb = try FunctionBuilder.init(func);
        const value = try fb.constFloat(f16_ty, 0);
        _ = try fb.ret(value);
        try std.testing.expectError(error.Unsupported, codegen.compileModule(std.testing.allocator, mod, .{}));
    }

    {
        const mod = try ctx.createModule("vector_op");
        const i32_ty = try ctx.typeInt(32);
        const vec_ty = try ctx.typeVector(4, i32_ty, false);
        const func = try mod.createFunction("f", .c, &.{}, vec_ty);
        var fb = try FunctionBuilder.init(func);
        _ = try fb.unreachable_();
        try std.testing.expectError(error.Unsupported, codegen.compileModule(std.testing.allocator, mod, .{}));
    }
}

test "x86 codegen rejects seven integer argument C tail calls" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const i64_ty = try ctx.typeInt(64);
    const mod = try ctx.createModule("seven_int_tail");
    const params = [_]*const Type{ i64_ty, i64_ty, i64_ty, i64_ty, i64_ty, i64_ty, i64_ty };
    const func = try mod.createFunction("f", .c, &params, i64_ty);
    var fb = try FunctionBuilder.init(func);
    const args = try std.testing.allocator.alloc(*ir.Value, params.len);
    defer std.testing.allocator.free(args);
    for (0..params.len) |i| {
        const param = try fb.paramVar(@intCast(i), null);
        args[i] = try fb.use(param);
    }
    const result = try fb.callWithTail(.{ .symbol = "external_fn" }, args, i64_ty, .c, true);
    _ = try fb.ret(result);
    try verifier.verifyModule(std.testing.allocator, mod);
    try std.testing.expectError(error.Unsupported, codegen.compileModule(std.testing.allocator, mod, .{}));
}

test "encoder emits direct and indirect jump bytes" {
    var enc = encode.Encoder.init(std.testing.allocator);
    defer enc.deinit();

    const field = try enc.jmpRel32Placeholder();
    try enc.jmpReg(.rax);
    try enc.jmpReg(.r11);
    enc.patchRel32(field, 7);

    const expected = [_]u8{ 0xE9, 7, 0, 0, 0, 0xFF, 0xE0, 0x41, 0xFF, 0xE3 };
    try std.testing.expectEqualSlices(u8, &expected, enc.code.items);
}
