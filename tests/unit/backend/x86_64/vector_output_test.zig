const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const debug_info = @import("../../../../src/emit/dwarf/debug_info.zig");
const jit_mod = @import("../../../../src/jit/mod.zig");
const codegen = @import("../../../../src/backend/x86_64/mod.zig");
const encode = @import("x86_64_gen");
const gpa = std.testing.allocator;
const Jit = jit_mod.Jit;
const vector_codegen_test = @import("vector_codegen_test.zig");
const lookupFunction = vector_codegen_test.lookupFunction;
const parseValid = vector_codegen_test.parseValid;
const pointer_vector_source = vector_codegen_test.pointer_vector_source;

test "x86 vector codegen records debug lines and encodes new instructions" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const source =
        \\func @vec_debug(%x: i32) -> i32 {
        \\  entry:
        \\    %a = splat.v4xi32 %x
        \\    %sum = add.v4xi32 %a, %a
        \\    %lane = extract.1 %sum
        \\    ret %lane
        \\}
    ;
    const module = try text.parseModuleWithSource(gpa, &ctx, source, "vector.ig");
    try verifier.verifyModule(gpa, module);
    const compiled = try codegen.compileModule(gpa, module, .{ .debug_info = true });
    defer {
        gpa.free(compiled.text);
        gpa.free(compiled.functions);
        gpa.free(compiled.relocs);
        gpa.free(compiled.data);
        gpa.free(compiled.globals);
        gpa.free(compiled.traps);
        if (compiled.debug_lines.len > 0) gpa.free(compiled.debug_lines);
        if (compiled.source_files.len > 0) {
            for (compiled.source_files) |path| gpa.free(path);
            gpa.free(compiled.source_files);
        }
        debug_info.freeDebug(gpa, &compiled.debug);
    }
    try std.testing.expect(compiled.debug_lines.len > 0);

    var enc = encode.Encoder.init(gpa);
    defer enc.deinit();
    try encode.encode_PADDD(&enc, 9, 10);
    try std.testing.expectEqualSlices(u8, &.{ 0x66, 0x45, 0x0F, 0xFE, 0xCA }, enc.code.items);
    enc.code.clearRetainingCapacity();
    try encode.encode_PMULLD(&enc, 9, 10);
    try std.testing.expectEqualSlices(u8, &.{ 0x66, 0x45, 0x0F, 0x38, 0x40, 0xCA }, enc.code.items);
    enc.code.clearRetainingCapacity();
    try encode.encode_PSHUFD(&enc, 9, 10, 0);
    try std.testing.expectEqualSlices(u8, &.{ 0x66, 0x45, 0x0F, 0x70, 0xCA, 0x00 }, enc.code.items);
    enc.code.clearRetainingCapacity();
    try encode.encode_PSLLDimm(&enc, 9, 1);
    try std.testing.expectEqualSlices(u8, &.{ 0x66, 0x41, 0x0F, 0x72, 0xF1, 0x01 }, enc.code.items);
    enc.code.clearRetainingCapacity();
    try encode.encode_ADDPDrr(&enc, 9, 10);
    try std.testing.expectEqualSlices(u8, &.{ 0x66, 0x45, 0x0F, 0x58, 0xCA }, enc.code.items);
}

test "x86 vector pointer load store widths" {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try parseValid(&ctx, pointer_vector_source);

    var jit = Jit.init(gpa);
    defer jit.deinit();
    try jit.addModule(module, .{});

    const Ptr32Fn = *const fn ([*]i32, [*]i32, i32) callconv(.c) i32;
    const ptr_round = try lookupFunction(Ptr32Fn, &jit, "ptr_round");
    var input32 = [_]i32{ 10, 20, 30, 40 };
    var output32 = [_]i32{ -1, -1, -1, -1 };
    const got_round = ptr_round(&input32, &output32, 5);
    try std.testing.expectEqual(@as(i32, 35), got_round);
    try std.testing.expectEqualSlices(i32, &[_]i32{ 15, 25, 35, 45 }, &output32);

    const ptr_v2_int = try lookupFunction(Ptr32Fn, &jit, "ptr_v2_int");
    var input_v2 = [_]i32{ 100, 200, 77 };
    var output_v2 = [_]i32{ -1, -1, 12345 };
    const got_v2 = ptr_v2_int(&input_v2, &output_v2, 7);
    try std.testing.expectEqual(@as(i32, 93), got_v2);
    try std.testing.expectEqualSlices(i32, &[_]i32{ 93, 193, 12345 }, &output_v2);

    const PtrF32Fn = *const fn ([*]f32, [*]f32, f32) callconv(.c) f32;
    const ptr_v2_float = try lookupFunction(PtrF32Fn, &jit, "ptr_v2_float");
    var input_f = [_]f32{ 1.5, -2.25, 99.0 };
    var output_f = [_]f32{ -1.0, -1.0, 42.0 };
    const got_f = ptr_v2_float(&input_f, &output_f, 0.5);
    try std.testing.expectEqual(@as(f32, -1.75), got_f);
    try std.testing.expectEqualSlices(f32, &[_]f32{ 2.0, -1.75, 42.0 }, &output_f);
}

test "x86 SLP vectorization uses generated VecUnit and executes through SSE codegen" {
    const source =
        \\func @slp_kernel(%in: ptr, %out: ptr, %x: i32) -> i32 {
        \\  entry:
        \\    %i0 = ptradd %in, 0
        \\    %i1 = ptradd %in, 4
        \\    %i2 = ptradd %in, 8
        \\    %i3 = ptradd %in, 12
        \\    %v0 = load.i32 %i0, align 4
        \\    %v1 = load.i32 %i1, align 4
        \\    %v2 = load.i32 %i2, align 4
        \\    %v3 = load.i32 %i3, align 4
        \\    %a0 = add.i32 %v0, %x
        \\    %a1 = add.i32 %v1, %x
        \\    %a2 = add.i32 %v2, %x
        \\    %a3 = add.i32 %v3, %x
        \\    %o0 = ptradd %out, 0
        \\    %o1 = ptradd %out, 4
        \\    %o2 = ptradd %out, 8
        \\    %o3 = ptradd %out, 12
        \\    store.i32 %o0, %a0, align 4
        \\    store.i32 %o1, %a1, align 4
        \\    store.i32 %o2, %a2, align 4
        \\    store.i32 %o3, %a3, align 4
        \\    %r = load.i32 %o0, align 4
        \\    ret %r
        \\}
        \\
    ;
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try parseValid(&ctx, source);

    var jit = Jit.init(gpa);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = 3 });

    const kernel = module.findFunction("slp_kernel").?;
    var saw_vector_store = false;
    for (kernel.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op == .store and value.operands[1].ty.isVector()) saw_vector_store = true;
        }
    }
    try std.testing.expect(saw_vector_store);

    const KernelFn = *const fn ([*]i32, [*]i32, i32) callconv(.c) i32;
    const kernel_fn = try lookupFunction(KernelFn, &jit, "slp_kernel");
    var input = [_]i32{ 1, 2, 3, 4 };
    var output = [_]i32{ 0, 0, 0, 0 };
    const result = kernel_fn(&input, &output, 10);
    try std.testing.expectEqual(@as(i32, 11), result);
    try std.testing.expectEqualSlices(i32, &[_]i32{ 11, 12, 13, 14 }, &output);
}
