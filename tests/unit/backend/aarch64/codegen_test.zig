const std = @import("std");
const ir = @import("../../../../src/ir/ir.zig");
const types = @import("../../../../src/ir/types.zig");
const builder_mod = @import("../../../../src/ir/builder.zig");
const text = @import("../../../../src/ir/text.zig");
const codegen = @import("../../../../src/backend/aarch64/codegen.zig");

const FunctionBuilder = builder_mod.FunctionBuilder;
const Type = types.Type;

fn freeCompiled(compiled: codegen.CompiledModule) void {
    std.testing.allocator.free(compiled.text);
    std.testing.allocator.free(compiled.functions);
    std.testing.allocator.free(compiled.relocs);
    std.testing.allocator.free(compiled.data);
    std.testing.allocator.free(compiled.globals);
    std.testing.allocator.free(compiled.traps);
}

fn buildAdd(ctx: *ir.Context) !*ir.Function {
    const mod = try ctx.createModule("add_mod");
    const i64_ty = try ctx.typeInt(64);
    const params = [_]*const Type{ i64_ty, i64_ty };
    const func = try mod.createFunction("add", .c, &params, i64_ty);
    var fb = try FunctionBuilder.init(func);
    const a = try fb.paramVar(0, "a");
    const b = try fb.paramVar(1, "b");
    const sum = try fb.binary(.add, try fb.use(a), try fb.use(b), .{});
    _ = try fb.ret(sum);
    return func;
}

test "aarch64 compile add function" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const func = try buildAdd(&ctx);
    const mod = func.module;

    const compiled = try codegen.compileModule(std.testing.allocator, mod, .{});
    defer freeCompiled(compiled);

    try std.testing.expect(compiled.text.len > 0);
    try std.testing.expectEqual(@as(usize, 1), compiled.functions.len);
    try std.testing.expectEqual(@as(u32, 0), compiled.functions[0].offset);
    try std.testing.expect(compiled.functions[0].size > 0);
    try std.testing.expectEqual(@as(usize, 0), compiled.relocs.len);
    try std.testing.expectEqual(@as(usize, 0), compiled.text.len % 4);
    try std.testing.expect(!std.mem.eql(u8, &.{ 0xFD, 0x7B, 0xBF, 0xA9 }, compiled.text[0..4]));
    const end = compiled.functions[0].offset + compiled.functions[0].size;
    try std.testing.expectEqualSlices(u8, &.{ 0xC0, 0x03, 0x5F, 0xD6 }, compiled.text[end - 4 .. end]);
}

test "aarch64 compile emits call and global relocations" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const source =
        \\global @counter: i64 = 7
        \\extern @external_fn: i64
        \\func @caller(%x: i64) -> i64 {
        \\entry:
        \\  %p = global.addr @counter
        \\  %v = load.i64 %p, align 8
        \\  %s = add.i64 %v, %x
        \\  %r = call.i64 @helper(%s)
        \\  %e = call.i64 @external_fn(%r)
        \\  ret %e
        \\}
        \\func @helper(%x: i64) -> i64 {
        \\entry:
        \\  ret %x
        \\}
    ;
    const mod = try text.parseModule(std.testing.allocator, &ctx, source);

    const compiled = try codegen.compileModule(std.testing.allocator, mod, .{});
    defer freeCompiled(compiled);

    try std.testing.expectEqual(@as(usize, 2), compiled.functions.len);
    for (compiled.functions) |func| {
        try std.testing.expectEqual(@as(u32, 0), func.offset % 16);
        try std.testing.expect(func.size > 0);
    }
    try std.testing.expectEqual(@as(usize, 4), compiled.relocs.len);

    const kinds = [_]codegen.RelocKind{ .adr_prel_pg_hi21, .add_abs_lo12_nc, .call26, .call26 };
    const symbols = [_][]const u8{ "counter", "counter", "helper", "external_fn" };
    for (compiled.relocs, 0..) |reloc, i| {
        try std.testing.expectEqual(kinds[i], reloc.kind);
        try std.testing.expectEqualStrings(symbols[i], reloc.symbol);
        try std.testing.expectEqual(@as(i64, 0), reloc.addend);
        try std.testing.expectEqual(@as(u32, 0), reloc.offset % 4);
    }

    const adrp_offset: usize = compiled.relocs[0].offset;
    const add_offset: usize = compiled.relocs[1].offset;
    const call_offset: usize = compiled.relocs[2].offset;
    try std.testing.expectEqual(add_offset, adrp_offset + 4);
    try std.testing.expectEqualSlices(u8, &.{ 0x09, 0x00, 0x00, 0x90 }, compiled.text[adrp_offset..][0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0x29, 0x01, 0x00, 0x91 }, compiled.text[add_offset..][0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x00, 0x00, 0x94 }, compiled.text[call_offset..][0..4]);
}

test "aarch64 compile accepts eight integer and float parameters" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const source =
        \\func @many(%a0: i64, %a1: i64, %a2: i64, %a3: i64, %a4: i64, %a5: i64, %a6: i64, %a7: i64, %f0: f64, %f1: f64, %f2: f64, %f3: f64, %f4: f64, %f5: f64, %f6: f64, %f7: f64) -> i64 {
        \\entry:
        \\  %s0 = add.i64 %a0, %a1
        \\  %s1 = add.i64 %a2, %a3
        \\  %s2 = add.i64 %a4, %a5
        \\  %s3 = add.i64 %a6, %a7
        \\  %t0 = add.i64 %s0, %s1
        \\  %t1 = add.i64 %s2, %s3
        \\  %r = add.i64 %t0, %t1
        \\  %f = fadd.f64 %f0, %f1
        \\  %g = fadd.f64 %f2, %f3
        \\  %h = fadd.f64 %f4, %f5
        \\  %i = fadd.f64 %f6, %f7
        \\  %j = fadd.f64 %f, %g
        \\  %k = fadd.f64 %h, %i
        \\  %l = fadd.f64 %j, %k
        \\  %m = fptosi.i64 %l
        \\  %o = add.i64 %r, %m
        \\  ret %o
        \\}
    ;
    const mod = try text.parseModule(std.testing.allocator, &ctx, source);
    const compiled = try codegen.compileModule(std.testing.allocator, mod, .{});
    defer freeCompiled(compiled);
    try std.testing.expectEqual(@as(usize, 1), compiled.functions.len);
    try std.testing.expect(compiled.text.len > 0);
}

fn expectUnsupported(module: *ir.Module) !void {
    const result = codegen.compileModule(std.testing.allocator, module, .{});
    if (result) |compiled| {
        freeCompiled(compiled);
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expectEqual(error.Unsupported, err);
    }
}

test "aarch64 compile supports trap and unreachable terminators" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("terminators");

    const unreachable_fn = try mod.createFunction("unreachable_fn", .c, &.{}, try ctx.typeVoid());
    {
        var fb = try FunctionBuilder.init(unreachable_fn);
        _ = try fb.unreachable_();
    }

    const trap_fn = try mod.createFunction("trap_fn", .c, &.{}, try ctx.typeVoid());
    {
        var fb = try FunctionBuilder.init(trap_fn);
        _ = try fb.trap(7);
    }

    const compiled = try codegen.compileModule(std.testing.allocator, mod, .{});
    defer freeCompiled(compiled);
    try std.testing.expectEqual(@as(usize, 2), compiled.functions.len);
    try std.testing.expect(std.mem.indexOf(u8, compiled.text, &.{ 0x00, 0x00, 0x20, 0xD4 }) != null);
    try std.testing.expect(std.mem.indexOf(u8, compiled.text, &.{ 0xE0, 0x00, 0x20, 0xD4 }) != null);
}

test "aarch64 codegen records trap sites and brk encodings" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const source =
        \\func @sites(%p: ptr, %i: i64, %len: i64) -> void {
        \\entry:
        \\  check.null %p, trap 2
        \\  check.bounds %i, %len, trap 1
        \\  trap 42
        \\}
    ;
    const mod = try text.parseModule(std.testing.allocator, &ctx, source);
    const compiled = try codegen.compileModule(std.testing.allocator, mod, .{});
    defer freeCompiled(compiled);

    const expected_codes = [_]u16{ 2, 1, 42 };
    try std.testing.expectEqual(expected_codes.len, compiled.traps.len);
    for (compiled.traps, expected_codes, 0..) |trap, code, i| {
        try std.testing.expectEqual(code, trap.code);
        try std.testing.expectEqual(@as(u32, 0), trap.line);
        try std.testing.expectEqual(@as(u32, 0), trap.column);
        try std.testing.expectEqual(@as(u32, 0), trap.offset % 4);
        try std.testing.expect(trap.offset + 4 <= compiled.text.len);
        const word = std.mem.readInt(u32, compiled.text[trap.offset..][0..4], .little);
        try std.testing.expectEqual(@as(u32, 0xD4200000) | (@as(u32, code) << 5), word);
        if (i > 0) {
            try std.testing.expect(trap.offset > compiled.traps[i - 1].offset);
        }
    }
}

test "aarch64 compile rejects unsupported signatures and constructs" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const i64_ty = try ctx.typeInt(64);
    const f64_ty = try ctx.typeFloat(64);
    const void_ty = try ctx.typeVoid();

    {
        const mod = try ctx.createModule("fast_cc");
        const func = try mod.createFunction("f", .fast, &.{}, void_ty);
        var fb = try FunctionBuilder.init(func);
        _ = try fb.ret(null);
        try expectUnsupported(mod);
    }

    {
        const mod = try ctx.createModule("nine_int");
        const params = [_]*const Type{ i64_ty, i64_ty, i64_ty, i64_ty, i64_ty, i64_ty, i64_ty, i64_ty, i64_ty };
        const func = try mod.createFunction("f", .c, &params, i64_ty);
        var fb = try FunctionBuilder.init(func);
        const zero = try fb.constInt(i64_ty, 0);
        _ = try fb.ret(zero);
        try expectUnsupported(mod);
    }

    {
        const mod = try ctx.createModule("nine_float");
        const params = [_]*const Type{ f64_ty, f64_ty, f64_ty, f64_ty, f64_ty, f64_ty, f64_ty, f64_ty, f64_ty };
        const func = try mod.createFunction("f", .c, &params, f64_ty);
        var fb = try FunctionBuilder.init(func);
        const zero = try fb.constFloat(f64_ty, 0);
        _ = try fb.ret(zero);
        try expectUnsupported(mod);
    }

    {
        const mod = try ctx.createModule("dynamic_alloca");
        const params = [_]*const Type{i64_ty};
        const func = try mod.createFunction("f", .c, &params, i64_ty);
        var fb = try FunctionBuilder.init(func);
        const n = try fb.paramVar(0, "n");
        _ = try fb.alloca(i64_ty, try fb.use(n), 8);
        const one = try fb.constInt(i64_ty, 1);
        _ = try fb.ret(one);
        try expectUnsupported(mod);
    }

    {
        const mod = try ctx.createModule("overaligned_alloca");
        const func = try mod.createFunction("f", .c, &.{}, i64_ty);
        var fb = try FunctionBuilder.init(func);
        _ = try fb.alloca(i64_ty, null, 32);
        const one = try fb.constInt(i64_ty, 1);
        _ = try fb.ret(one);
        try expectUnsupported(mod);
    }

    {
        const mod = try ctx.createModule("non_c_call");
        const helper = try mod.createFunction("helper", .c, &.{i64_ty}, i64_ty);
        {
            var fb = try FunctionBuilder.init(helper);
            _ = try fb.ret(helper.params.items[0]);
        }
        const func = try mod.createFunction("f", .c, &.{i64_ty}, i64_ty);
        var fb = try FunctionBuilder.init(func);
        const x = try fb.paramVar(0, "x");
        const call = try fb.call(.{ .function = helper }, &.{try fb.use(x)}, i64_ty, .fast);
        _ = try fb.ret(call);
        try expectUnsupported(mod);
    }

    {
        const mod = try ctx.createModule("wide_int");
        const i128_ty = try ctx.typeInt(128);
        const func = try mod.createFunction("f", .c, &.{}, i128_ty);
        var fb = try FunctionBuilder.init(func);
        const value = try fb.constInt(i128_ty, 1);
        _ = try fb.ret(value);
        try expectUnsupported(mod);
    }

    {
        const mod = try ctx.createModule("half_float");
        const f16_ty = try ctx.typeFloat(16);
        const func = try mod.createFunction("f", .c, &.{}, f16_ty);
        var fb = try FunctionBuilder.init(func);
        const value = try fb.constFloat(f16_ty, 0);
        _ = try fb.ret(value);
        try expectUnsupported(mod);
    }

    {
        const mod = try ctx.createModule("bf16_value");
        const bf16_ty = try ctx.typeBf16();
        const func = try mod.createFunction("f", .c, &.{}, bf16_ty);
        var fb = try FunctionBuilder.init(func);
        const value = try fb.constFloat(bf16_ty, 0);
        _ = try fb.ret(value);
        try expectUnsupported(mod);
    }

    {
        const mod = try ctx.createModule("vector_param");
        const i32_ty = try ctx.typeInt(32);
        const vec_ty = try ctx.typeVector(4, i32_ty, false);
        const func = try mod.createFunction("f", .c, &.{}, vec_ty);
        var fb = try FunctionBuilder.init(func);
        _ = try fb.unreachable_();
        try expectUnsupported(mod);
    }

    {
        const mod = try ctx.createModule("checked_ovf");
        const func = try mod.createFunction("f", .c, &.{ i64_ty, i64_ty }, i64_ty);
        var fb = try FunctionBuilder.init(func);
        const a = try fb.paramVar(0, "a");
        const b = try fb.paramVar(1, "b");
        _ = try fb.ovfBinary(.add_ovf_s, try fb.use(a), try fb.use(b));
        const zero = try fb.constInt(i64_ty, 0);
        _ = try fb.ret(zero);
        try expectUnsupported(mod);
    }
}

test "aarch64 compile custom convention functions, calls, and indirect calls" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const source =
        \\callconv @vm on aarch64 {
        \\  args: x9 x10 x11
        \\  fp_args: v2 v3
        \\  returns: x1 x2 v1
        \\  preserved: none
        \\  stack: align 32, no red zone
        \\}
        \\func callconv @vm @vm_add(%a: i64, %b: i64) -> i64 {
        \\  entry:
        \\    %r = add.i64 %a, %b
        \\    ret %r
        \\}
        \\func callconv @vm @vm_fpx(%x: f64, %y: f64, %k: i64) -> f64 {
        \\  entry:
        \\    %s = fadd.f64 %x, %y
        \\    %kf = sitofp.f64 %k
        \\    %r = fadd.f64 %s, %kf
        \\    ret %r
        \\}
        \\func callconv @vm @vm_indirect(%fn: ptr, %a: i64, %b: i64) -> i64 {
        \\  entry:
        \\    %r = call.i64 callconv @vm %fn(%a, %b)
        \\    ret %r
        \\}
        \\func @call_vm(%a: i64, %b: i64) -> i64 {
        \\  entry:
        \\    %r = call.i64 callconv @vm @vm_add(%a, %b)
        \\    ret %r
        \\}
        \\func @call_fpx(%x: f64, %y: f64, %k: i64) -> f64 {
        \\  entry:
        \\    %r = call.f64 callconv @vm @vm_fpx(%x, %y, %k)
        \\    ret %r
        \\}
        \\func @call_vm_indirect(%fn: ptr, %a: i64, %b: i64) -> i64 {
        \\  entry:
        \\    %r = call.i64 callconv @vm @vm_indirect(%fn, %a, %b)
        \\    ret %r
        \\}
    ;
    const mod = try text.parseModule(std.testing.allocator, &ctx, source);
    const compiled = try codegen.compileModule(std.testing.allocator, mod, .{});
    defer freeCompiled(compiled);

    try std.testing.expectEqual(@as(usize, 6), compiled.functions.len);
    try std.testing.expectEqual(@as(usize, 3), compiled.relocs.len);
    const symbols = [_][]const u8{ "vm_add", "vm_fpx", "vm_indirect" };
    for (compiled.relocs, 0..) |reloc, i| {
        try std.testing.expectEqual(codegen.RelocKind.call26, reloc.kind);
        try std.testing.expectEqualStrings(symbols[i], reloc.symbol);
    }
    try std.testing.expect(std.mem.indexOf(u8, compiled.text, &.{ 0xDE, 0xEB, 0x7B, 0x92 }) != null);
}

test "aarch64 compile tail call relocations and register limits" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const source =
        \\callconv @vm on aarch64 {
        \\  args: x9 x10
        \\  returns: x1
        \\  preserved: none
        \\}
        \\func @callee(%x: i64) -> i64 {
        \\  entry:
        \\    ret %x
        \\}
        \\func @tail_c(%x: i64) -> i64 {
        \\  entry:
        \\    %r = call.i64 tail @callee(%x)
        \\    ret %r
        \\}
        \\func callconv @vm @vm_tail(%x: i64) -> i64 {
        \\  entry:
        \\    %r = call.i64 callconv @vm tail @vm_tail(%x)
        \\    ret %r
        \\}
        \\func @tail_ext(%x: i64) -> i64 {
        \\  entry:
        \\    %r = call.i64 tail @external_fn(%x)
        \\    ret %r
        \\}
        \\func @tail_max(%a0: i64, %a1: i64, %a2: i64, %a3: i64, %a4: i64, %a5: i64, %a6: i64, %a7: i64, %f0: f64, %f1: f64, %f2: f64, %f3: f64, %f4: f64, %f5: f64, %f6: f64, %f7: f64) -> f64 {
        \\  entry:
        \\    %r = call.f64 tail @external_fn(%a0, %a1, %a2, %a3, %a4, %a5, %a6, %a7, %f0, %f1, %f2, %f3, %f4, %f5, %f6, %f7)
        \\    ret %r
        \\}
    ;
    const mod = try text.parseModule(std.testing.allocator, &ctx, source);
    const compiled = try codegen.compileModule(std.testing.allocator, mod, .{});
    defer freeCompiled(compiled);

    try std.testing.expectEqual(@as(usize, 4), compiled.relocs.len);
    const symbols = [_][]const u8{ "callee", "vm_tail", "external_fn", "external_fn" };
    for (compiled.relocs, 0..) |reloc, i| {
        try std.testing.expectEqual(codegen.RelocKind.jump26, reloc.kind);
        try std.testing.expectEqual(@as(i64, 0), reloc.addend);
        try std.testing.expectEqualStrings(symbols[i], reloc.symbol);
        try std.testing.expectEqual(@as(u32, 0), reloc.offset % 4);
        const offset: usize = reloc.offset;
        try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x00, 0x00, 0x14 }, compiled.text[offset..][0..4]);
    }
}

fn expectCompileUnsupported(source: []const u8) !void {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try text.parseModule(std.testing.allocator, &ctx, source);
    const result = codegen.compileModule(std.testing.allocator, mod, .{});
    if (result) |compiled| {
        freeCompiled(compiled);
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expectEqual(error.Unsupported, err);
    }
}

test "aarch64 compile rejects invalid custom conventions and tail call cases" {
    try expectCompileUnsupported(
        \\callconv @conflict on aarch64 {
        \\  args: x9
        \\  returns: x9
        \\  preserved: x9
        \\}
        \\func callconv @conflict @f(%x: i64) -> i64 {
        \\  entry:
        \\    ret %x
        \\}
    );
    try expectCompileUnsupported(
        \\callconv @x86_only on x86_64 {
        \\  args: rdi
        \\  returns: rax
        \\}
        \\func callconv @x86_only @f(%x: i64) -> i64 {
        \\  entry:
        \\    ret %x
        \\}
    );
    try expectCompileUnsupported(
        \\callconv @one on aarch64 {
        \\  args: x0
        \\  returns: x1
        \\}
        \\func callconv @one @f(%a: i64, %b: i64) -> i64 {
        \\  entry:
        \\    %r = add.i64 %a, %b
        \\    ret %r
        \\}
    );
    try expectCompileUnsupported(
        \\callconv @intret on aarch64 {
        \\  args: x0 x1
        \\  returns: x1
        \\}
        \\func callconv @intret @f(%x: f64) -> f64 {
        \\  entry:
        \\    ret %x
        \\}
    );
    try expectCompileUnsupported(
        \\callconv @wide on aarch64 {
        \\  args: x0
        \\  returns: x1
        \\}
        \\func callconv @wide @f(%x: i128) -> i128 {
        \\  entry:
        \\    ret %x
        \\}
    );
    try expectCompileUnsupported(
        \\callconv @tail_pres on aarch64 {
        \\  args: x9
        \\  returns: x1
        \\  preserved: x9
        \\}
        \\func callconv @tail_pres @loop(%x: i64) -> i64 {
        \\  entry:
        \\    %r = call.i64 callconv @tail_pres tail @loop(%x)
        \\    ret %r
        \\}
    );
    try expectCompileUnsupported(
        \\callconv @big on aarch64 {
        \\  args: x0
        \\  returns: x1
        \\  stack: align 2097152
        \\}
        \\func callconv @big @f(%x: i64) -> i64 {
        \\  entry:
        \\    ret %x
        \\}
    );
    try expectCompileUnsupported(
        \\func @helper(%x: i64) -> i64 {
        \\  entry:
        \\    ret %x
        \\}
        \\func @alloca_tail(%x: i64) -> i64 {
        \\  entry:
        \\    %p = alloca.i64 1, align 8
        \\    %r = call.i64 tail @helper(%x)
        \\    ret %r
        \\}
    );
    try expectCompileUnsupported(
        \\callconv @vm on aarch64 {
        \\  args: x9 x10
        \\  returns: x1
        \\}
        \\func callconv @vm @f(%x: i64) -> i64 {
        \\  entry:
        \\    %r = add.i64 %x, %x
        \\    ret %r
        \\}
        \\func @call_too_many(%x: i64) -> i64 {
        \\  entry:
        \\    %r = call.i64 callconv @vm @ext(%x, %x, %x)
        \\    ret %r
        \\}
    );
}

test "aarch64 compile rejects calls with stack-passed arguments" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const i64_ty = try ctx.typeInt(64);
    const f64_ty = try ctx.typeFloat(64);

    {
        const mod = try ctx.createModule("nine_call_int_args");
        const func = try mod.createFunction("f", .c, &.{i64_ty}, i64_ty);
        var fb = try FunctionBuilder.init(func);
        const x = try fb.paramVar(0, "x");
        const xv = try fb.use(x);
        const args = [_]*ir.Value{ xv, xv, xv, xv, xv, xv, xv, xv, xv };
        const result = try fb.call(.{ .symbol = "external_fn" }, &args, i64_ty, .c);
        _ = try fb.ret(result);
        try expectUnsupported(mod);
    }

    {
        const mod = try ctx.createModule("nine_call_float_args");
        const func = try mod.createFunction("f", .c, &.{f64_ty}, f64_ty);
        var fb = try FunctionBuilder.init(func);
        const x = try fb.paramVar(0, "x");
        const xv = try fb.use(x);
        const args = [_]*ir.Value{ xv, xv, xv, xv, xv, xv, xv, xv, xv };
        const result = try fb.call(.{ .symbol = "external_fn" }, &args, f64_ty, .c);
        _ = try fb.ret(result);
        try expectUnsupported(mod);
    }
}
