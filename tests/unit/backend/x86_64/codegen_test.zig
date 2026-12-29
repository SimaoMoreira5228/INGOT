const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const types = @import("../../../../src/ir/types.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const builder_mod = @import("../../../../src/ir/builder.zig");
const FunctionBuilder = builder_mod.FunctionBuilder;
const Type = types.Type;
const RelocKind = codegen.RelocKind;
const codegen = @import("../../../../src/backend/x86_64/mod.zig");
const encode = @import("x86_64_gen");
const elf = @import("../../../../src/emit/elf/mod.zig");
const object = @import("../../../../src/emit/mod.zig");
const text_mod = @import("../../../../src/ir/text/mod.zig");
const debug_info = @import("../../../../src/emit/dwarf/debug_info.zig");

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
        std.testing.allocator.free(compiled.traps);
    }
    try std.testing.expect(compiled.text.len > 0);
    try std.testing.expectEqual(@as(usize, 1), compiled.functions.len);
    try std.testing.expectEqual(@as(u32, 0), compiled.functions[0].offset);
    try std.testing.expectEqual(@as(usize, 0), compiled.relocs.len);

    const object_file = try elf.emitElf64(
        std.testing.allocator,
        compiled.text,
        compiled.functions,
        compiled.relocs,
        compiled.data,
        compiled.globals,
        compiled.traps,
    );
    defer std.testing.allocator.free(object_file);
    try std.testing.expect(object_file.len >= 64);
    try std.testing.expectEqualSlices(u8, "\x7fELF", object_file[0..4]);
    try std.testing.expectEqual(@as(u8, 2), object_file[4]);
    try std.testing.expectEqual(@as(u8, 1), object_file[5]);
}

test "dynamic x64 COFF objects include unwind data" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("dynamic_windows");
    const i64_ty = try ctx.typeInt(64);
    const func = try mod.createFunction("dynamic_windows", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(func);
        const count_var = try fb.paramVar(0, "count");
        const count = try fb.use(count_var);
        const buffer = try fb.alloca(i64_ty, count, 8);
        _ = try fb.store(buffer, count, .{ .alignment = 8 });
        _ = try fb.ret(try fb.load(i64_ty, buffer, .{ .alignment = 8 }));
    }

    const coff_bytes = try object.emitObjectBytesForArchFormat(
        std.testing.allocator,
        mod,
        .{},
        .x86_64,
        .coff,
    );
    defer std.testing.allocator.free(coff_bytes);
    try std.testing.expect(std.mem.indexOf(u8, coff_bytes, ".xdata") != null);
    try std.testing.expect(std.mem.indexOf(u8, coff_bytes, ".pdata") != null);
}

test "dynamic x64 frames record the frame register and its prologue point" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try ctx.createModule("dynamic_frame");
    const i64_ty = try ctx.typeInt(64);
    const func = try mod.createFunction("dynamic_frame", .c, &.{i64_ty}, i64_ty);
    {
        var fb = try FunctionBuilder.init(func);
        const count_var = try fb.paramVar(0, "count");
        const count = try fb.use(count_var);
        const buffer = try fb.alloca(i64_ty, count, 8);
        _ = try fb.store(buffer, count, .{ .alignment = 8 });
        _ = try fb.ret(try fb.load(i64_ty, buffer, .{ .alignment = 8 }));
    }

    const compiled = try codegen.compileModule(std.testing.allocator, mod, .{});
    defer {
        std.testing.allocator.free(compiled.text);
        std.testing.allocator.free(compiled.functions);
        std.testing.allocator.free(compiled.relocs);
        std.testing.allocator.free(compiled.data);
        std.testing.allocator.free(compiled.globals);
        std.testing.allocator.free(compiled.traps);
    }
    try std.testing.expectEqual(@as(usize, 1), compiled.functions.len);
    try std.testing.expect(compiled.functions[0].unwind.cfa_register != null);
    try std.testing.expect(compiled.functions[0].unwind.cfa_register_end > 0);
    try std.testing.expect(
        compiled.functions[0].unwind.cfa_register_end < compiled.functions[0].unwind.prologue_end,
    );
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
        std.testing.allocator.free(compiled.traps);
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

    const small = try codegen.compileModule(std.testing.allocator, mod, .{ .optimize_size = true });
    defer {
        std.testing.allocator.free(small.text);
        std.testing.allocator.free(small.functions);
        std.testing.allocator.free(small.relocs);
        std.testing.allocator.free(small.data);
        std.testing.allocator.free(small.globals);
        std.testing.allocator.free(small.traps);
    }
    var end: u32 = 0;
    for (small.functions) |func| {
        try std.testing.expectEqual(end, func.offset);
        end = func.offset + func.size;
    }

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
        std.testing.allocator.free(first.traps);
    }
    const unoptimized = try codegen.compileModule(std.testing.allocator, mod, .{ .opt_level = 0 });
    defer {
        std.testing.allocator.free(unoptimized.text);
        std.testing.allocator.free(unoptimized.functions);
        std.testing.allocator.free(unoptimized.relocs);
        std.testing.allocator.free(unoptimized.data);
        std.testing.allocator.free(unoptimized.globals);
        std.testing.allocator.free(unoptimized.traps);
    }
    const second = try codegen.compileModule(std.testing.allocator, mod, .{ .opt_level = 2, .debug_info = true });
    defer {
        std.testing.allocator.free(second.text);
        std.testing.allocator.free(second.functions);
        std.testing.allocator.free(second.relocs);
        std.testing.allocator.free(second.data);
        std.testing.allocator.free(second.globals);
        std.testing.allocator.free(second.traps);
        debug_info.freeDebug(std.testing.allocator, &second.debug);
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
        const f16_ty = try ctx.typeFloat(16);
        const vec_ty = try ctx.typeVector(8, f16_ty, false);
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

test "x86 codegen records trap sites and emits trap table" {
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
    const mod = try text_mod.parseModule(std.testing.allocator, &ctx, source);

    const compiled = try codegen.compileModule(std.testing.allocator, mod, .{});
    defer {
        std.testing.allocator.free(compiled.text);
        std.testing.allocator.free(compiled.functions);
        std.testing.allocator.free(compiled.relocs);
        std.testing.allocator.free(compiled.data);
        std.testing.allocator.free(compiled.globals);
        std.testing.allocator.free(compiled.traps);
    }

    const expected_codes = [_]u16{ 2, 1, 42 };
    try std.testing.expectEqual(expected_codes.len, compiled.traps.len);
    for (compiled.traps, expected_codes, 0..) |trap, code, i| {
        try std.testing.expectEqual(code, trap.code);
        try std.testing.expectEqual(@as(u32, 0), trap.line);
        try std.testing.expectEqual(@as(u32, 0), trap.column);
        try std.testing.expect(trap.offset + 2 <= compiled.text.len);
        try std.testing.expectEqualSlices(u8, &.{ 0x0F, 0x0B }, compiled.text[trap.offset..][0..2]);
        if (i > 0) {
            try std.testing.expect(trap.offset > compiled.traps[i - 1].offset);
        }
    }

    const bytes = try elf.emitElf64(
        std.testing.allocator,
        compiled.text,
        compiled.functions,
        compiled.relocs,
        compiled.data,
        compiled.globals,
        compiled.traps,
    );
    defer std.testing.allocator.free(bytes);

    const shoff: usize = @intCast(std.mem.readInt(u64, bytes[40..48], .little));
    const traps_section = shoff + 4 * 64;
    const rela_section = shoff + 5 * 64;
    const traps_offset: usize = @intCast(std.mem.readInt(u64, bytes[traps_section + 24 ..][0..8], .little));
    const rela_offset: usize = @intCast(std.mem.readInt(u64, bytes[rela_section + 24 ..][0..8], .little));
    try std.testing.expectEqual(@as(u64, 60), std.mem.readInt(u64, bytes[traps_section + 32 ..][0..8], .little));
    try std.testing.expectEqual(@as(u64, 72), std.mem.readInt(u64, bytes[rela_section + 32 ..][0..8], .little));
    try std.testing.expectEqual(@as(u32, 6), std.mem.readInt(u32, bytes[rela_section + 40 ..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, bytes[rela_section + 44 ..][0..4], .little));

    for (compiled.traps, 0..) |trap, i| {
        const entry = traps_offset + i * 20;
        try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, bytes[entry..][0..4], .little));
        try std.testing.expectEqual(trap.code, std.mem.readInt(u16, bytes[entry + 4 ..][0..2], .little));
        const rela_entry = rela_offset + i * 24;
        const rela_r_offset = std.mem.readInt(u64, bytes[rela_entry..][0..8], .little);
        const rela_info = std.mem.readInt(u64, bytes[rela_entry + 8 ..][0..8], .little);
        const rela_addend = std.mem.readInt(i64, bytes[rela_entry + 16 ..][0..8], .little);
        try std.testing.expectEqual(@as(u64, i * 20), rela_r_offset);
        try std.testing.expectEqual((@as(u64, 1) << 32) | 2, rela_info);
        try std.testing.expectEqual(@as(i64, trap.offset), rela_addend);
    }

    const object_bytes = try object.emitObjectBytes(std.testing.allocator, mod, .{});
    defer std.testing.allocator.free(object_bytes);
    const object_shoff: usize = @intCast(std.mem.readInt(u64, object_bytes[40..48], .little));
    const object_traps = object_shoff + 4 * 64;
    const object_traps_size = std.mem.readInt(u64, object_bytes[object_traps + 32 ..][0..8], .little);
    try std.testing.expectEqual(@as(u64, 60), object_traps_size);
    const object_traps_offset: usize = @intCast(std.mem.readInt(u64, object_bytes[object_traps + 24 ..][0..8], .little));
    const first_code = std.mem.readInt(u16, object_bytes[object_traps_offset + 4 ..][0..2], .little);
    try std.testing.expectEqual(@as(u16, 2), first_code);
}

test "x86 trap table object links and runs" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const source =
        \\func @sites(%p: ptr, %i: i64, %len: i64) -> void {
        \\entry:
        \\  check.null %p, trap 2
        \\  check.bounds %i, %len, trap 1
        \\  trap 42
        \\}
        \\func @answer() -> i64 {
        \\entry:
        \\  %x = const.i64 42
        \\  ret %x
        \\}
    ;
    const mod = try text_mod.parseModule(std.testing.allocator, &ctx, source);
    const object_bytes = try object.emitObjectBytes(std.testing.allocator, mod, .{});
    defer std.testing.allocator.free(object_bytes);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    try tmp.dir.writeFile(io, .{ .sub_path = "traps.o", .data = object_bytes });
    const object_path = try tmp.dir.realPathFileAlloc(io, "traps.o", std.testing.allocator);
    defer std.testing.allocator.free(object_path);

    const harness =
        \\long answer(void);
        \\int main(void) {
        \\    return answer() == 42 ? 0 : 1;
        \\}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "harness.c", .data = harness });
    const harness_path = try tmp.dir.realPathFileAlloc(io, "harness.c", std.testing.allocator);
    defer std.testing.allocator.free(harness_path);
    const exe_path = try std.fmt.allocPrint(std.testing.allocator, "{s}.exe", .{object_path});
    defer std.testing.allocator.free(exe_path);

    const link = try std.process.run(std.testing.allocator, io, .{
        .argv = &.{ "gcc", "-no-pie", "-Wl,-z,noexecstack", object_path, harness_path, "-o", exe_path },
    });
    defer std.testing.allocator.free(link.stdout);
    defer std.testing.allocator.free(link.stderr);
    if (!link.term.success()) {
        std.debug.print("gcc failed: {s}\n", .{link.stderr});
        return error.TestUnexpectedResult;
    }

    const run = try std.process.run(std.testing.allocator, io, .{
        .argv = &.{exe_path},
    });
    defer std.testing.allocator.free(run.stdout);
    defer std.testing.allocator.free(run.stderr);
    if (!run.term.success()) {
        std.debug.print("harness failed: {s}\n", .{run.stderr});
        return error.TestUnexpectedResult;
    }
}

test "encoder emits direct and indirect jump bytes" {
    var enc = encode.Encoder.init(std.testing.allocator);
    defer enc.deinit();

    try encode.encode_JMPrel32(&enc, 0);
    const field = enc.len() - 4;
    try encode.encode_JMP64r(&enc, .rax);
    try encode.encode_JMP64r(&enc, .r11);
    encode.patchRel32(&enc, field, 7);

    const expected = [_]u8{ 0xE9, 7, 0, 0, 0, 0xFF, 0xE0, 0x41, 0xFF, 0xE3 };
    try std.testing.expectEqualSlices(u8, &expected, enc.code.items);
}

// NOTE: the near-jump opcodes, which the short forms replace.
fn hasLongJcc(code: []const u8) bool {
    for (code[0 .. code.len - 1], code[1..]) |first, second| {
        if (first == 0x0F and second & 0xF0 == 0x80) return true;
    }
    return false;
}

fn guardedStores(comptime count: usize) []const u8 {
    const stores = comptime joined: {
        var text: []const u8 = "";
        for (0..count) |_| text = text ++ "  store.i64 %slot, %x, align 8, volatile\n";
        break :joined text;
    };
    return "global @slot: i64 = 0\n\n" ++
        "func @guarded(%x: i64) -> i64 {\n" ++
        "entry:\n" ++
        "  %slot = global.addr @slot\n" ++
        "  %z = const.i64 0\n" ++
        "  %c = icmp.eq.i64 %x, %z\n" ++
        "  brif %c, out, work\n" ++
        "work:\n" ++ stores ++
        "  br out\n" ++
        "out:\n" ++
        "  ret %x\n" ++
        "}\n";
}

test "branches take the long form only when the short one does not reach" {
    const cases = [_]struct { source: []const u8, long: bool }{
        .{ .source = guardedStores(2), .long = false },
        .{ .source = guardedStores(100), .long = true },
    };
    for (cases) |case| {
        var ctx = try ir.Context.init(std.testing.allocator);
        defer ctx.deinit();
        const mod = try text_mod.parseModule(std.testing.allocator, &ctx, case.source);
        const compiled = try codegen.compileModule(std.testing.allocator, mod, .{});
        defer {
            std.testing.allocator.free(compiled.text);
            std.testing.allocator.free(compiled.functions);
            std.testing.allocator.free(compiled.relocs);
            std.testing.allocator.free(compiled.data);
            std.testing.allocator.free(compiled.globals);
            std.testing.allocator.free(compiled.traps);
        }
        try std.testing.expectEqual(case.long, hasLongJcc(compiled.text));
    }
}

test "a signed 32-bit compare with a small constant compares the register as it is" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const mod = try text_mod.parseModule(std.testing.allocator, &ctx,
        \\func @below(%x: i32) -> i32 {
        \\entry:
        \\  %limit = const.i32 -5
        \\  %c = icmp.slt.i32 %x, %limit
        \\  %r = zext.i32 %c
        \\  ret %r
        \\}
    );
    const compiled = try codegen.compileModule(std.testing.allocator, mod, .{});
    defer {
        std.testing.allocator.free(compiled.text);
        std.testing.allocator.free(compiled.functions);
        std.testing.allocator.free(compiled.relocs);
        std.testing.allocator.free(compiled.data);
        std.testing.allocator.free(compiled.globals);
        std.testing.allocator.free(compiled.traps);
    }
    var found = false;
    for (compiled.text[0 .. compiled.text.len - 2], 0..) |opcode, at| {
        const names_cmp = compiled.text[at + 1] & 0xF8 == 0xF8;
        if (opcode == 0x83 and names_cmp and compiled.text[at + 2] == 0xFB) found = true;
    }
    try std.testing.expect(found);
}
