const std = @import("std");
const object = @import("../../../../src/emit/mod.zig");
const ir = @import("../../../../src/ir/mod.zig");
const text_mod = @import("../../../../src/ir/text/mod.zig");

fn readU16(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn readU32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn readU64(bytes: []const u8, offset: usize) u64 {
    return std.mem.readInt(u64, bytes[offset..][0..8], .little);
}

fn coffSectionName(bytes: []const u8, index: usize) []const u8 {
    const base = 20 + index * 40;
    const raw = bytes[base..][0..8];
    const end = std.mem.indexOfScalar(u8, raw, 0) orelse raw.len;
    if (raw[0] != '/') return raw[0..end];
    const symtab_offset = readU32(bytes, 8);
    const symtab_count = readU32(bytes, 12);
    const strtab_offset = symtab_offset + symtab_count * 18;
    const offset = std.fmt.parseInt(u32, raw[1..end], 10) catch return "";
    const start = strtab_offset + @as(usize, offset);
    const name_end = std.mem.indexOfScalarPos(u8, bytes, start, 0) orelse bytes.len;
    return bytes[start..name_end];
}

fn toolAvailable(io: std.Io, argv: []const []const u8) !bool {
    const result = std.process.run(std.testing.allocator, io, .{ .argv = argv }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    return result.term.success();
}

const link_source =
    \\global @counter: i64 = 7
    \\extern @external_fn: i64
    \\func @answer() -> i64 {
    \\entry:
    \\  %v = const.i64 42
    \\  ret %v
    \\}
    \\func @caller(%x: i64) -> i64 {
    \\entry:
    \\  %p = global.addr @counter
    \\  %v = load.i64 %p, align 8
    \\  %s = add.i64 %v, %x
    \\  %e = call.i64 @external_fn(%s)
    \\  store.i64 %p, %e, align 8
    \\  ret %e
    \\}
    \\func @sites(%p: ptr, %i: i64, %len: i64) -> void {
    \\entry:
    \\  check.null %p, trap 2
    \\  check.bounds %i, %len, trap 1
    \\  trap 42
    \\}
;

fn emitLinkObjectForArch(alloc: std.mem.Allocator, arch: object.Arch) ![]u8 {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const mod = try text_mod.parseModule(alloc, &ctx, link_source);
    return object.emitObjectBytesForArchFormat(alloc, mod, .{}, arch, .coff);
}

fn emitLinkObject(alloc: std.mem.Allocator) ![]u8 {
    return emitLinkObjectForArch(alloc, .x86_64);
}

test "COFF object is accepted by llvm-readobj and llvm-objdump" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    if (!try toolAvailable(io, &.{ "llvm-readobj", "--version" })) return;

    const bytes = try emitLinkObject(alloc);
    defer alloc.free(bytes);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "case.obj", .data = bytes });
    const object_path = try tmp.dir.realPathFileAlloc(io, "case.obj", alloc);
    defer alloc.free(object_path);

    const readobj = try std.process.run(alloc, io, .{
        .argv = &.{
            "llvm-readobj",
            "--file-headers",
            "--sections",
            "--symbols",
            "--relocations",
            object_path,
        },
    });
    defer alloc.free(readobj.stdout);
    defer alloc.free(readobj.stderr);
    if (!readobj.term.success()) {
        std.debug.print("llvm-readobj failed: {s}\n", .{readobj.stderr});
        return error.TestUnexpectedResult;
    }
    const expected = [_][]const u8{
        "Format: COFF-x86-64",
        "IMAGE_FILE_MACHINE_AMD64",
        ".ingot_traps",
        "IMAGE_REL_AMD64_REL32",
        "IMAGE_REL_AMD64_ADDR64",
        "external_fn",
        "counter",
    };
    for (expected) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, readobj.stdout, needle) != null);
    }

    if (!try toolAvailable(io, &.{ "llvm-objdump", "--version" })) return;

    const objdump = try std.process.run(alloc, io, .{
        .argv = &.{ "llvm-objdump", "-d", "-r", object_path },
    });
    defer alloc.free(objdump.stdout);
    defer alloc.free(objdump.stderr);
    if (!objdump.term.success()) {
        std.debug.print("llvm-objdump failed: {s}\n", .{objdump.stderr});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(std.mem.indexOf(u8, objdump.stdout, "IMAGE_REL_AMD64_REL32") != null);
    try std.testing.expect(std.mem.indexOf(u8, objdump.stdout, "callq") != null);
}

test "COFF object links with a Windows toolchain" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var link_argv: []const []const u8 = &.{};
    if (try toolAvailable(io, &.{ "x86_64-w64-mingw32-gcc", "--version" })) {
        link_argv = &.{"x86_64-w64-mingw32-gcc"};
    } else if (try toolAvailable(io, &.{ "zig", "version" })) {
        link_argv = &.{ "zig", "cc", "-target", "x86_64-windows-gnu" };
    } else {
        return;
    }

    const bytes = try emitLinkObject(alloc);
    defer alloc.free(bytes);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "case.obj", .data = bytes });
    const harness =
        \\long external_fn(long x) { return x; }
        \\long answer(void);
        \\long caller(long x);
        \\int main(void) {
        \\    return answer() == 42 && caller(2) == 9 ? 0 : 1;
        \\}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "harness.c", .data = harness });

    const object_path = try tmp.dir.realPathFileAlloc(io, "case.obj", alloc);
    defer alloc.free(object_path);
    const harness_path = try tmp.dir.realPathFileAlloc(io, "harness.c", alloc);
    defer alloc.free(harness_path);
    const exe_path = try std.fmt.allocPrint(alloc, "{s}.exe", .{object_path});
    defer alloc.free(exe_path);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    try argv.appendSlice(alloc, link_argv);
    try argv.appendSlice(alloc, &.{ harness_path, object_path, "-o", exe_path });

    const link = try std.process.run(alloc, io, .{ .argv = argv.items });
    defer alloc.free(link.stdout);
    defer alloc.free(link.stderr);
    if (!link.term.success()) {
        std.debug.print("Windows link failed: {s}\n", .{link.stderr});
        return error.TestUnexpectedResult;
    }

    const linked = try std.Io.Dir.cwd().readFileAlloc(io, exe_path, alloc, .limited(64 * 1024 * 1024));
    defer alloc.free(linked);
    try std.testing.expectEqualSlices(u8, "MZ", linked[0..2]);
}
test "object emitter selects COFF for x86_64 and aarch64 and keeps ELF default" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const source =
        \\global @counter: i64 = 7
        \\extern @external_fn: i64
        \\func @inc(%x: i64) -> i64 {
        \\entry:
        \\  %p = global.addr @counter
        \\  %v = load.i64 %p, align 8
        \\  %s = add.i64 %v, %x
        \\  %e = call.i64 @external_fn(%s)
        \\  store.i64 %p, %e, align 8
        \\  ret %e
        \\}
        \\func @sites(%p: ptr, %i: i64, %len: i64) -> void {
        \\entry:
        \\  check.null %p, trap 2
        \\  check.bounds %i, %len, trap 1
        \\  trap 42
        \\}
    ;
    const mod = try text_mod.parseModule(std.testing.allocator, &ctx, source);

    const coff_bytes = try object.emitObjectBytesForArchFormat(
        std.testing.allocator,
        mod,
        .{},
        .x86_64,
        .coff,
    );
    defer std.testing.allocator.free(coff_bytes);
    try std.testing.expectEqual(@as(u16, 0x8664), readU16(coff_bytes, 0));
    try std.testing.expectEqual(@as(u16, 5), readU16(coff_bytes, 2));
    try std.testing.expectEqualStrings(".ingot_traps", coffSectionName(coff_bytes, 2));
    try std.testing.expectEqualStrings(".xdata", coffSectionName(coff_bytes, 3));
    try std.testing.expectEqualStrings(".pdata", coffSectionName(coff_bytes, 4));
    try std.testing.expect(std.mem.indexOf(u8, coff_bytes, "external_fn") != null);

    try std.testing.expectError(error.Unsupported, object.emitObjectBytes(std.testing.allocator, mod, .{}));

    // NOTE: compiling consumes a module, so each ABI gets its own.
    var elf_ctx = try ir.Context.init(std.testing.allocator);
    defer elf_ctx.deinit();
    const elf_mod = try text_mod.parseModule(std.testing.allocator, &elf_ctx, source);
    const default_bytes = try object.emitObjectBytes(std.testing.allocator, elf_mod, .{});
    defer std.testing.allocator.free(default_bytes);
    try std.testing.expectEqualSlices(u8, "\x7fELF", default_bytes[0..4]);

    const elf_aarch64 = try object.emitObjectBytesForArchFormat(
        std.testing.allocator,
        elf_mod,
        .{},
        .aarch64,
        .elf,
    );
    defer std.testing.allocator.free(elf_aarch64);
    try std.testing.expectEqualSlices(u8, "\x7fELF", elf_aarch64[0..4]);
    try std.testing.expectEqual(@as(u16, 183), readU16(elf_aarch64, 18));

    const arm_coff_bytes = try object.emitObjectBytesForArchFormat(
        std.testing.allocator,
        elf_mod,
        .{},
        .aarch64,
        .coff,
    );
    defer std.testing.allocator.free(arm_coff_bytes);
    try std.testing.expectEqual(@as(u16, 0xAA64), readU16(arm_coff_bytes, 0));
    try std.testing.expectEqual(@as(u16, 3), readU16(arm_coff_bytes, 2));
    try std.testing.expectEqualStrings(".ingot_traps", coffSectionName(arm_coff_bytes, 2));
    try std.testing.expect(std.mem.indexOf(u8, arm_coff_bytes, "external_fn") != null);
    try std.testing.expect(std.mem.indexOf(u8, arm_coff_bytes, "counter") != null);

    try std.testing.expectError(
        error.Unsupported,
        object.emitObjectBytesForArchFormat(std.testing.allocator, elf_mod, .{}, .riscv64, .coff),
    );
}

test "ARM64 COFF object is accepted by llvm-readobj and llvm-objdump" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    if (!try toolAvailable(io, &.{ "llvm-readobj", "--version" })) return;

    const bytes = try emitLinkObjectForArch(alloc, .aarch64);
    defer alloc.free(bytes);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "case.obj", .data = bytes });
    const object_path = try tmp.dir.realPathFileAlloc(io, "case.obj", alloc);
    defer alloc.free(object_path);

    const readobj = try std.process.run(alloc, io, .{
        .argv = &.{
            "llvm-readobj",
            "--file-headers",
            "--sections",
            "--symbols",
            "--relocations",
            object_path,
        },
    });
    defer alloc.free(readobj.stdout);
    defer alloc.free(readobj.stderr);
    if (!readobj.term.success()) {
        std.debug.print("llvm-readobj failed: {s}\n", .{readobj.stderr});
        return error.TestUnexpectedResult;
    }
    const expected = [_][]const u8{
        "Format: COFF-ARM64",
        "IMAGE_FILE_MACHINE_ARM64",
        ".ingot_traps",
        "IMAGE_REL_ARM64_BRANCH26",
        "IMAGE_REL_ARM64_PAGEBASE_REL21",
        "IMAGE_REL_ARM64_PAGEOFFSET_12A",
        "IMAGE_REL_ARM64_ADDR64",
        "IMAGE_SCN_ALIGN_4BYTES",
        "external_fn",
        "counter",
    };
    for (expected) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, readobj.stdout, needle) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, readobj.stdout, "IMAGE_REL_ARM64_PAGEOFFSET_12L") == null);

    if (!try toolAvailable(io, &.{ "llvm-objdump", "--version" })) return;

    const objdump = try std.process.run(alloc, io, .{
        .argv = &.{ "llvm-objdump", "-d", "-r", object_path },
    });
    defer alloc.free(objdump.stdout);
    defer alloc.free(objdump.stderr);
    if (!objdump.term.success()) {
        std.debug.print("llvm-objdump failed: {s}\n", .{objdump.stderr});
        return error.TestUnexpectedResult;
    }
    const expected_objdump = [_][]const u8{
        "IMAGE_REL_ARM64_BRANCH26",
        "IMAGE_REL_ARM64_PAGEBASE_REL21",
        "IMAGE_REL_ARM64_PAGEOFFSET_12A",
        "bl",
        "adrp",
        "add",
    };
    for (expected_objdump) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, objdump.stdout, needle) != null);
    }
}

const PeLayout = struct {
    image_base: u64,
    text_virtual_address: u32,
    text_virtual_size: u32,
    data_virtual_address: u32,
};

fn parsePeLayout(bytes: []const u8) !PeLayout {
    if (bytes.len < 0x40) return error.InvalidPe;
    const pe_offset = readU32(bytes, 0x3C);
    if (pe_offset + 24 > bytes.len) return error.InvalidPe;
    if (!std.mem.eql(u8, bytes[pe_offset..][0..4], "PE\x00\x00")) return error.InvalidPe;
    const coff_offset = pe_offset + 4;
    const section_count = readU16(bytes, coff_offset + 2);
    const optional_size = readU16(bytes, coff_offset + 16);
    const optional_offset = coff_offset + 20;
    if (optional_offset + optional_size > bytes.len) return error.InvalidPe;
    const image_base = readU64(bytes, optional_offset + 24);
    const section_offset = optional_offset + optional_size;

    var layout: PeLayout = .{
        .image_base = image_base,
        .text_virtual_address = 0,
        .text_virtual_size = 0,
        .data_virtual_address = 0,
    };
    var found_text = false;
    var found_data = false;
    for (0..section_count) |i| {
        const base = section_offset + i * 40;
        if (base + 40 > bytes.len) return error.InvalidPe;
        const raw_name = bytes[base..][0..8];
        const end = std.mem.indexOfScalar(u8, raw_name, 0) orelse raw_name.len;
        const name = raw_name[0..end];
        const virtual_size = readU32(bytes, base + 8);
        const virtual_address = readU32(bytes, base + 12);
        if (std.mem.eql(u8, name, ".text")) {
            layout.text_virtual_address = virtual_address;
            layout.text_virtual_size = virtual_size;
            found_text = true;
        } else if (std.mem.eql(u8, name, ".data")) {
            layout.data_virtual_address = virtual_address;
            found_data = true;
        }
    }
    if (!found_text or !found_data) return error.InvalidPe;
    return layout;
}

fn findMnemonicTarget(disasm: []const u8, mnemonic: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, disasm, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        var tokens = std.mem.tokenizeAny(u8, trimmed, " \t");
        _ = tokens.next() orelse continue;
        _ = tokens.next() orelse continue;
        const op = tokens.next() orelse continue;
        if (!std.mem.eql(u8, op, mnemonic)) continue;
        while (tokens.next()) |token| {
            const cleaned = std.mem.trimEnd(u8, token, ",");
            if (!std.mem.startsWith(u8, cleaned, "0x")) continue;
            return std.fmt.parseInt(u64, cleaned[2..], 16) catch null;
        }
    }
    return null;
}

fn parseAdrpAddTarget(disasm: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, disasm, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        var tokens = std.mem.tokenizeAny(u8, trimmed, " \t");
        _ = tokens.next() orelse continue;
        _ = tokens.next() orelse continue;
        const op = tokens.next() orelse continue;
        if (!std.mem.eql(u8, op, "adrp")) continue;
        const reg_token = tokens.next() orelse continue;
        const reg = std.mem.trimEnd(u8, reg_token, ",");
        const target_token = tokens.next() orelse continue;
        if (!std.mem.startsWith(u8, target_token, "0x")) continue;
        const target = std.fmt.parseInt(u64, target_token[2..], 16) catch continue;

        const next_line = lines.next() orelse return null;
        var next_tokens = std.mem.tokenizeAny(u8, next_line, " \t\r");
        _ = next_tokens.next() orelse continue;
        _ = next_tokens.next() orelse continue;
        const next_op = next_tokens.next() orelse continue;
        if (!std.mem.eql(u8, next_op, "add")) continue;
        const add_dst_token = next_tokens.next() orelse continue;
        const add_dst = std.mem.trimEnd(u8, add_dst_token, ",");
        if (!std.mem.eql(u8, add_dst, reg)) continue;
        const add_src_token = next_tokens.next() orelse continue;
        const add_src = std.mem.trimEnd(u8, add_src_token, ",");
        if (!std.mem.eql(u8, add_src, reg)) continue;
        const imm_token = next_tokens.next() orelse continue;
        if (!std.mem.startsWith(u8, imm_token, "#0x")) continue;
        const immediate = std.fmt.parseInt(u64, imm_token[3..], 16) catch continue;
        return (target & ~@as(u64, 0xFFF)) | immediate;
    }
    return null;
}

test "ARM64 COFF object links with a Windows toolchain" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    if (!try toolAvailable(io, &.{ "zig", "version" })) return;

    const bytes = try emitLinkObjectForArch(alloc, .aarch64);
    defer alloc.free(bytes);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "case.obj", .data = bytes });
    const harness =
        \\long external_fn(long x) { return x; }
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "harness.c", .data = harness });

    const object_path = try tmp.dir.realPathFileAlloc(io, "case.obj", alloc);
    defer alloc.free(object_path);
    const harness_path = try tmp.dir.realPathFileAlloc(io, "harness.c", alloc);
    defer alloc.free(harness_path);
    const harness_obj_path = try std.fmt.allocPrint(alloc, "{s}.obj", .{harness_path});
    defer alloc.free(harness_obj_path);
    const exe_path = try std.fmt.allocPrint(alloc, "{s}.exe", .{object_path});
    defer alloc.free(exe_path);

    const compile = try std.process.run(alloc, io, .{
        .argv = &.{
            "zig",
            "cc",
            "-target",
            "aarch64-windows-gnu",
            "-O2",
            "-c",
            harness_path,
            "-o",
            harness_obj_path,
        },
    });
    defer alloc.free(compile.stdout);
    defer alloc.free(compile.stderr);
    if (!compile.term.success()) {
        std.debug.print("ARM64 harness compile failed: {s}\n", .{compile.stderr});
        return error.TestUnexpectedResult;
    }

    const link = try std.process.run(alloc, io, .{
        .argv = &.{
            "zig",
            "cc",
            "-target",
            "aarch64-windows-gnu",
            "-nostdlib",
            "-Wl,-e,answer",
            "-Wl,--subsystem,console",
            object_path,
            harness_obj_path,
            "-o",
            exe_path,
        },
    });
    defer alloc.free(link.stdout);
    defer alloc.free(link.stderr);
    if (!link.term.success()) {
        std.debug.print("ARM64 Windows link failed: {s}\n", .{link.stderr});
        return error.TestUnexpectedResult;
    }

    const linked = try std.Io.Dir.cwd().readFileAlloc(io, exe_path, alloc, .limited(64 * 1024 * 1024));
    defer alloc.free(linked);
    try std.testing.expectEqualSlices(u8, "MZ", linked[0..2]);

    if (!try toolAvailable(io, &.{ "llvm-objdump", "--version" })) return;

    const layout = try parsePeLayout(linked);
    const objdump = try std.process.run(alloc, io, .{
        .argv = &.{ "llvm-objdump", "-d", exe_path },
    });
    defer alloc.free(objdump.stdout);
    defer alloc.free(objdump.stderr);
    if (!objdump.term.success()) {
        std.debug.print("ARM64 llvm-objdump failed: {s}\n", .{objdump.stderr});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(std.mem.indexOf(u8, objdump.stdout, "bl") != null);
    try std.testing.expect(std.mem.indexOf(u8, objdump.stdout, "adrp") != null);

    const text_size = readU32(bytes, 20 + 16);
    const bl_target = findMnemonicTarget(objdump.stdout, "bl") orelse return error.TestUnexpectedResult;
    const expected_external = layout.image_base +
        @as(u64, layout.text_virtual_address) +
        @as(u64, text_size);
    try std.testing.expectEqual(expected_external, bl_target);

    const global_target = parseAdrpAddTarget(objdump.stdout) orelse return error.TestUnexpectedResult;
    const expected_counter = layout.image_base + @as(u64, layout.data_virtual_address);
    try std.testing.expectEqual(expected_counter, global_target);
}
