const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const text = @import("../../../src/ir/text/mod.zig");
const binary = @import("../../../src/ir/binary/mod.zig");
const format = @import("../../../src/ir/binary/format.zig");

const alloc = std.testing.allocator;

const conv_source =
    \\module @conv {
    \\  callconv @vm_op on x86_64 {
    \\    args: r12 r13 r14 r15 rbx
    \\    fp_args: xmm0 xmm1
    \\    returns: rax rdx
    \\    preserved: none
    \\    stack: align 16, no red zone
    \\  }
    \\  callconv @vm_op on aarch64 {
    \\    args: x19 x20 x21 x22 x23
    \\    fp_args: d0 d1
    \\    returns: x0 x1
    \\    preserved: none
    \\    stack: align 16, red zone
    \\  }
    \\  func callconv @vm_op @vm_add(%a: i64, %b: i64) -> i64 {
    \\    entry:
    \\      %r = add.i64 %a, %b
    \\      ret %r
    \\  }
    \\  func @call_vm(%a: i64, %b: i64) -> i64 {
    \\    entry:
    \\      %r = call.i64 callconv @vm_op @vm_add(%a, %b)
    \\      ret %r
    \\  }
    \\  func @tail_vm(%a: i64, %b: i64) -> i64 {
    \\    entry:
    \\      %r = call.i64 callconv @vm_op tail @vm_add(%a, %b)
    \\      ret %r
    \\  }
    \\}
;

test "callconv declarations and custom calls print and parse canonically" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, conv_source);
    try verifier.verifyModule(alloc, module);

    try std.testing.expectEqual(@as(usize, 2), module.callconvs.items.len);
    const x86 = module.findCallConv("vm_op", .x86_64).?;
    try std.testing.expectEqual(@as(usize, 5), x86.args.len);
    try std.testing.expectEqualStrings("r12", x86.args[0]);
    try std.testing.expectEqualStrings("rbx", x86.args[4]);
    try std.testing.expectEqual(@as(usize, 2), x86.fp_args.len);
    try std.testing.expectEqualStrings("xmm1", x86.fp_args[1]);
    try std.testing.expectEqualStrings("rdx", x86.returns[1]);
    try std.testing.expectEqual(@as(usize, 0), x86.preserved.len);
    try std.testing.expectEqual(@as(u32, 16), x86.stack_align);
    try std.testing.expect(!x86.red_zone);

    const arm = module.findCallConv("vm_op", .aarch64).?;
    try std.testing.expectEqualStrings("x19", arm.args[0]);
    try std.testing.expect(arm.red_zone);

    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "callconv @vm_op on x86_64 {") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "args: r12 r13 r14 r15 rbx") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "fp_args: v0 v1") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "stack: align 16, no red zone") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "stack: align 16, red zone") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "func callconv @vm_op @vm_add") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "call.i64 callconv @vm_op @vm_add") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "call.i64 callconv @vm_op tail @vm_add") != null);

    const reparsed = try text.parseModule(alloc, &ctx, printed);
    const printed_again = try text.printModule(alloc, reparsed);
    defer alloc.free(printed_again);
    try std.testing.expectEqualStrings(printed, printed_again);

    const call_vm = reparsed.findFunction("call_vm").?;
    var saw_custom = false;
    for (call_vm.values.items) |value| {
        if (value.op != .call) continue;
        switch (value.extra.call.cc) {
            .custom => |name| {
                try std.testing.expectEqualStrings("vm_op", name);
                saw_custom = true;
            },
            else => {},
        }
    }
    try std.testing.expect(saw_custom);
}

test "callconv optional clauses default and parse" {
    const source =
        \\callconv @minimal on x86_64 {
        \\  args: rdi rsi
        \\  returns: rax
        \\}
        \\func callconv @minimal @id(%x: i64) -> i64 {
        \\  entry:
        \\    ret %x
        \\}
    ;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    const desc = module.findCallConv("minimal", .x86_64).?;
    try std.testing.expectEqual(@as(usize, 0), desc.fp_args.len);
    try std.testing.expectEqual(@as(usize, 0), desc.preserved.len);
    try std.testing.expectEqual(@as(u32, 16), desc.stack_align);
    try std.testing.expect(desc.red_zone);

    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "fp_args:") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "preserved: none") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "stack: align 16, red zone") != null);

    const reparsed = try text.parseModule(alloc, &ctx, printed);
    const again = try text.printModule(alloc, reparsed);
    defer alloc.free(again);
    try std.testing.expectEqualStrings(printed, again);
}

test "callconv binary round-trip version 13" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, conv_source);
    const original_text = try text.printModule(alloc, module);
    defer alloc.free(original_text);

    const bytes = try binary.encodeModule(alloc, module);
    defer alloc.free(bytes);
    try std.testing.expectEqual(@as(u8, 13), bytes[4]);

    const decoded = try binary.decodeModule(alloc, &ctx, bytes);
    try verifier.verifyModule(alloc, decoded);
    try std.testing.expectEqual(@as(usize, 2), decoded.callconvs.items.len);

    const x86 = decoded.findCallConv("vm_op", .x86_64).?;
    try std.testing.expectEqual(@as(usize, 5), x86.args.len);
    try std.testing.expectEqualStrings("r14", x86.args[2]);
    try std.testing.expectEqualStrings("rdx", x86.returns[1]);
    try std.testing.expect(!x86.red_zone);
    const arm = decoded.findCallConv("vm_op", .aarch64).?;
    try std.testing.expectEqualStrings("x23", arm.args[4]);
    try std.testing.expectEqualStrings("v0", arm.fp_args[0]);
    try std.testing.expectEqualStrings("v1", arm.fp_args[1]);
    try std.testing.expect(arm.red_zone);

    const vm_add = decoded.findFunction("vm_add").?;
    switch (vm_add.cc) {
        .custom => |name| try std.testing.expectEqualStrings("vm_op", name),
        else => return error.TestUnexpectedResult,
    }

    const decoded_text = try text.printModule(alloc, decoded);
    defer alloc.free(decoded_text);
    try std.testing.expectEqualStrings(original_text, decoded_text);

    const reencoded = try binary.encodeModule(alloc, decoded);
    defer alloc.free(reencoded);
    try std.testing.expectEqualSlices(u8, bytes, reencoded);
    _ = format.version;
}

fn expectParseError(expected: anyerror, source: []const u8) !void {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    try std.testing.expectError(expected, text.parseModule(alloc, &ctx, source));
}

test "verifier rejects invalid callconv declarations" {
    try expectParseError(error.InvalidCallConv,
        \\callconv @bad on x86_64 {
        \\  args: rax rax
        \\}
    );
    try expectParseError(error.InvalidCallConv,
        \\callconv @bad on x86_64 {
        \\  args: r99
        \\}
    );
    try expectParseError(error.InvalidCallConv,
        \\callconv @bad on x86_64 {
        \\  args: rsp
        \\}
    );
    try expectParseError(error.InvalidCallConv,
        \\callconv @bad on x86_64 {
        \\  returns: rbp
        \\}
    );
    try expectParseError(error.InvalidCallConv,
        \\callconv @bad on x86_64 {
        \\  preserved: rsp
        \\}
    );
    try expectParseError(error.InvalidCallConv,
        \\callconv @bad on x86_64 {
        \\  fp_args: rax
        \\}
    );
    try expectParseError(error.InvalidCallConv,
        \\callconv @bad on x86_64 {
        \\  stack: align 3
        \\}
    );
    try expectParseError(error.InvalidCallConv,
        \\callconv @bad on sparc {
        \\  args: rax
        \\}
    );
    try expectParseError(error.DuplicateCallConv,
        \\callconv @dup on x86_64 {
        \\}
        \\callconv @dup on x86_64 {
        \\}
    );
    try expectParseError(error.UndefinedCallConv,
        \\func callconv @missing @f() -> void {
        \\  entry:
        \\    ret
        \\}
    );
    try expectParseError(error.UndefinedCallConv,
        \\func @f() -> void {
        \\  entry:
        \\    call.void callconv @missing @ext()
        \\    ret
        \\}
    );
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const ok =
        \\callconv @only_arm on aarch64 {
        \\  args: x19 x20
        \\}
        \\func callconv @only_arm @f(%x: i64) -> i64 {
        \\  entry:
        \\    ret %x
        \\}
    ;
    const module = try text.parseModule(alloc, &ctx, ok);
    try verifier.verifyModule(alloc, module);
}

test "aarch64 callconv registers canonicalize and validate" {
    const source =
        \\callconv @arm on aarch64 {
        \\  args: x0 x28
        \\  fp_args: d0 s1 v2
        \\  returns: x1 x2 d3
        \\  preserved: x29 x30 x9 v8
        \\  stack: align 32, no red zone
        \\}
    ;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    try verifier.verifyModule(alloc, module);
    const desc = module.findCallConv("arm", .aarch64).?;
    try std.testing.expectEqualStrings("v0", desc.fp_args[0]);
    try std.testing.expectEqualStrings("v1", desc.fp_args[1]);
    try std.testing.expectEqualStrings("v2", desc.fp_args[2]);
    try std.testing.expectEqualStrings("v3", desc.returns[2]);
    try std.testing.expectEqual(@as(usize, 4), desc.preserved.len);
    try std.testing.expectEqual(@as(u32, 32), desc.stack_align);
    try std.testing.expect(!desc.red_zone);

    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "args: x0 x28") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "fp_args: v0 v1 v2") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "returns: x1 x2 v3") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "preserved: x29 x30 x9 v8") != null);

    try expectInvalidAarch64Conv("args: x29");
    try expectInvalidAarch64Conv("args: x30");
    try expectInvalidAarch64Conv("args: sp");
    try expectInvalidAarch64Conv("args: xzr");
    try expectInvalidAarch64Conv("args: wzr");
    try expectInvalidAarch64Conv("args: x31");
    try expectInvalidAarch64Conv("args: x01");
    try expectInvalidAarch64Conv("args: v0");
    try expectInvalidAarch64Conv("args: rax");
    try expectInvalidAarch64Conv("args: x0 x0");
    try expectInvalidAarch64Conv("fp_args: x0");
    try expectInvalidAarch64Conv("fp_args: v32");
    try expectInvalidAarch64Conv("fp_args: d0 v0");
    try expectInvalidAarch64Conv("fp_args: s0 d0 v0");
    try expectInvalidAarch64Conv("returns: x29");
    try expectInvalidAarch64Conv("returns: x30");
    try expectInvalidAarch64Conv("returns: sp");
    try expectInvalidAarch64Conv("returns: d1 v1");
    try expectInvalidAarch64Conv("preserved: sp");
    try expectInvalidAarch64Conv("preserved: xzr");
    try expectInvalidAarch64Conv("preserved: d2 v2");
    try expectInvalidAarch64Conv("stack: align 3");
}

fn expectInvalidAarch64Conv(clause: []const u8) !void {
    const source = try std.fmt.allocPrint(alloc,
        \\callconv @bad on aarch64 {{
        \\  {s}
        \\}}
    , .{clause});
    defer alloc.free(source);
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    try std.testing.expectError(error.InvalidCallConv, text.parseModule(alloc, &ctx, source));
}
test "riscv64 callconv registers canonicalize and validate" {
    const source =
        \\callconv @rv on riscv64 {
        \\  args: a0 s1 t0
        \\  fp_args: fa0 ft1
        \\  returns: a1 f10
        \\  preserved: t3 fs0
        \\  stack: align 32, no red zone
        \\}
    ;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    try verifier.verifyModule(alloc, module);
    const desc = module.findCallConv("rv", .riscv64).?;
    try std.testing.expectEqualStrings("x10", desc.args[0]);
    try std.testing.expectEqualStrings("x9", desc.args[1]);
    try std.testing.expectEqualStrings("x5", desc.args[2]);
    try std.testing.expectEqualStrings("f10", desc.fp_args[0]);
    try std.testing.expectEqualStrings("f1", desc.fp_args[1]);
    try std.testing.expectEqualStrings("x11", desc.returns[0]);
    try std.testing.expectEqualStrings("f10", desc.returns[1]);
    try std.testing.expectEqualStrings("x28", desc.preserved[0]);
    try std.testing.expectEqualStrings("f8", desc.preserved[1]);
    try std.testing.expectEqual(@as(u32, 32), desc.stack_align);
    try std.testing.expect(!desc.red_zone);

    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "args: x10 x9 x5") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "fp_args: f10 f1") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "returns: x11 f10") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "preserved: x28 f8") != null);

    try expectInvalidRiscv64Conv("args: zero");
    try expectInvalidRiscv64Conv("args: ra");
    try expectInvalidRiscv64Conv("args: sp");
    try expectInvalidRiscv64Conv("args: gp");
    try expectInvalidRiscv64Conv("args: tp");
    try expectInvalidRiscv64Conv("args: s0");
    try expectInvalidRiscv64Conv("args: fp");
    try expectInvalidRiscv64Conv("args: x32");
    try expectInvalidRiscv64Conv("args: x01");
    try expectInvalidRiscv64Conv("args: f0");
    try expectInvalidRiscv64Conv("args: t0 t0");
    try expectInvalidRiscv64Conv("fp_args: t0");
    try expectInvalidRiscv64Conv("fp_args: f32");
    try expectInvalidRiscv64Conv("returns: sp");
    try expectInvalidRiscv64Conv("returns: a0 a0");
    try expectInvalidRiscv64Conv("preserved: sp");
    try expectInvalidRiscv64Conv("args: t0\n  preserved: t0");
    try expectInvalidRiscv64Conv("returns: t0\n  preserved: t0");
    try expectInvalidRiscv64Conv("stack: align 3");
}

fn expectInvalidRiscv64Conv(clause_raw: []const u8) !void {
    const source = try std.fmt.allocPrint(alloc,
        \\callconv @bad on riscv64 {{
        \\  {s}
        \\}}
    , .{clause_raw});
    defer alloc.free(source);
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    try std.testing.expectError(error.InvalidCallConv, text.parseModule(alloc, &ctx, source));
}
