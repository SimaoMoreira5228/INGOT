const std = @import("std");
const elf = @import("../../../src/emit/elf/elf.zig");
const object = @import("../../../src/emit/object.zig");
const object_types = @import("../../../src/emit/object_types.zig");
const ir = @import("../../../src/ir/ir.zig");
const text_mod = @import("../../../src/ir/text.zig");

const Arch = object.Arch;

fn readU16(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn readU32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn readU64(bytes: []const u8, offset: usize) u64 {
    return std.mem.readInt(u64, bytes[offset..][0..8], .little);
}

fn readI64(bytes: []const u8, offset: usize) i64 {
    return std.mem.readInt(i64, bytes[offset..][0..8], .little);
}

fn relaOffset(bytes: []const u8) usize {
    const shoff: usize = @intCast(readU64(bytes, 40));
    return @intCast(readU64(bytes, shoff + 2 * 64 + 24));
}

test "aarch64 ELF object header and relocation types" {
    const text = [_]u8{
        0x09, 0x00, 0x00, 0x90, 0x29, 0x01, 0x00, 0x91,
        0x00, 0x00, 0x00, 0x94, 0x1F, 0x20, 0x03, 0xD5,
    };
    const functions = [_]object_types.FunctionInfo{
        .{ .name = "caller", .offset = 0, .size = 16 },
    };
    const globals = [_]object_types.GlobalInfo{
        .{ .name = "counter", .offset = 0, .size = 8, .alignment = 8 },
    };
    const relocs = [_]object_types.Reloc{
        .{ .offset = 0, .symbol = "counter", .kind = .adr_prel_pg_hi21, .addend = 0 },
        .{ .offset = 4, .symbol = "counter", .kind = .add_abs_lo12_nc, .addend = 0 },
        .{ .offset = 8, .symbol = "external_fn", .kind = .call26, .addend = 0 },
    };
    const data = [_]u8{ 7, 0, 0, 0, 0, 0, 0, 0 };

    const bytes = try elf.emitElf64ForArch(
        std.testing.allocator,
        .aarch64,
        &text,
        &functions,
        &relocs,
        &data,
        &globals,
        &.{},
    );
    defer std.testing.allocator.free(bytes);

    try std.testing.expectEqualSlices(u8, "\x7fELF", bytes[0..4]);
    try std.testing.expectEqual(@as(u8, 2), bytes[4]);
    try std.testing.expectEqual(@as(u8, 1), bytes[5]);
    try std.testing.expectEqual(@as(u16, 183), readU16(bytes, 18));
    try std.testing.expectEqual(@as(u32, 0), readU32(bytes, 48));
    try std.testing.expectEqual(@as(u16, 11), readU16(bytes, 60));
    try std.testing.expectEqual(@as(u16, 8), readU16(bytes, 62));

    const rela = relaOffset(bytes);
    const expected_types = [_]u64{ 275, 277, 283 };
    const expected_syms = [_]u64{ 3, 3, 4 };
    for (relocs, 0..) |reloc, i| {
        const base = rela + i * 24;
        try std.testing.expectEqual(@as(u64, reloc.offset), readU64(bytes, base));
        const info = readU64(bytes, base + 8);
        try std.testing.expectEqual(expected_types[i], info & 0xFFFFFFFF);
        try std.testing.expectEqual(expected_syms[i], info >> 32);
        try std.testing.expectEqual(@as(i64, 0), readI64(bytes, base + 16));
    }
    try std.testing.expect(std.mem.indexOf(u8, bytes, "counter") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "external_fn") != null);
}

test "aarch64 ELF maps jump26 relocation" {
    const text = [_]u8{ 0x00, 0x00, 0x00, 0x14 };
    const functions = [_]object_types.FunctionInfo{
        .{ .name = "caller", .offset = 0, .size = 4 },
    };
    const relocs = [_]object_types.Reloc{
        .{ .offset = 0, .symbol = "target", .kind = .jump26, .addend = 0 },
    };

    const bytes = try elf.emitElf64ForArch(
        std.testing.allocator,
        .aarch64,
        &text,
        &functions,
        &relocs,
        &.{},
        &.{},
        &.{},
    );
    defer std.testing.allocator.free(bytes);

    const rela = relaOffset(bytes);
    const info = readU64(bytes, rela + 8);
    try std.testing.expectEqual(@as(u64, 282), info & 0xffffffff);
    try std.testing.expectEqual(@as(u64, 3), info >> 32);
    try std.testing.expectEqual(@as(i64, 0), readI64(bytes, rela + 16));

    try std.testing.expectError(
        error.RelocationArchMismatch,
        elf.emitElf64ForArch(
            std.testing.allocator,
            .x86_64,
            &text,
            &functions,
            &relocs,
            &.{},
            &.{},
            &.{},
        ),
    );
}

test "ELF rejects relocation kinds for the wrong architecture" {
    const text = [_]u8{ 0, 0, 0, 0 };
    const functions = [_]object_types.FunctionInfo{
        .{ .name = "f", .offset = 0, .size = 4 },
    };
    const aarch64_reloc = [_]object_types.Reloc{
        .{ .offset = 0, .symbol = "f", .kind = .call26, .addend = 0 },
    };
    const x86_reloc = [_]object_types.Reloc{
        .{ .offset = 0, .symbol = "f", .kind = .call32, .addend = -4 },
    };

    try std.testing.expectError(
        error.RelocationArchMismatch,
        elf.emitElf64ForArch(std.testing.allocator, .x86_64, &text, &functions, &aarch64_reloc, &.{}, &.{}, &.{}),
    );
    try std.testing.expectError(
        error.RelocationArchMismatch,
        elf.emitElf64ForArch(std.testing.allocator, .aarch64, &text, &functions, &x86_reloc, &.{}, &.{}, &.{}),
    );
}

test "object emitter selects x86_64 and aarch64 ELF machines" {
    var ctx = try ir.Context.init(std.testing.allocator);
    defer ctx.deinit();
    const source =
        \\global @counter: i64 = 7
        \\func @inc(%x: i64) -> i64 {
        \\entry:
        \\  %p = global.addr @counter
        \\  %v = load.i64 %p, align 8
        \\  %s = add.i64 %v, %x
        \\  store.i64 %p, %s, align 8
        \\  ret %s
        \\}
    ;
    const mod = try text_mod.parseModule(std.testing.allocator, &ctx, source);

    const x86_bytes = try object.emitObjectBytes(std.testing.allocator, mod, .{});
    defer std.testing.allocator.free(x86_bytes);
    try std.testing.expectEqual(@as(u16, 62), readU16(x86_bytes, 18));

    const aarch64_bytes = try object.emitObjectBytesForArch(std.testing.allocator, mod, .{}, Arch.aarch64);
    defer std.testing.allocator.free(aarch64_bytes);
    try std.testing.expectEqual(@as(u16, 183), readU16(aarch64_bytes, 18));
    try std.testing.expectEqual(@as(u32, 0), readU32(aarch64_bytes, 48));
    try std.testing.expect(std.mem.indexOf(u8, aarch64_bytes, "counter") != null);
}

test "aarch64 object emits trap table and absolute relocations" {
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
    const bytes = try object.emitObjectBytesForArch(std.testing.allocator, mod, .{}, Arch.aarch64);
    defer std.testing.allocator.free(bytes);

    try std.testing.expectEqual(@as(u16, 183), readU16(bytes, 18));
    try std.testing.expectEqual(@as(u16, 11), readU16(bytes, 60));
    try std.testing.expectEqual(@as(u16, 8), readU16(bytes, 62));
    try std.testing.expect(std.mem.indexOf(u8, bytes, ".ingot_traps") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, ".rela.ingot_traps") != null);

    const shoff: usize = @intCast(readU64(bytes, 40));
    const text_section = shoff + 1 * 64;
    const traps_section = shoff + 4 * 64;
    const rela_section = shoff + 5 * 64;

    const text_offset: usize = @intCast(readU64(bytes, text_section + 24));
    const traps_offset: usize = @intCast(readU64(bytes, traps_section + 24));
    const traps_size = readU64(bytes, traps_section + 32);
    const rela_offset: usize = @intCast(readU64(bytes, rela_section + 24));
    const rela_size_bytes = readU64(bytes, rela_section + 32);
    try std.testing.expectEqual(@as(u32, 1), readU32(bytes, traps_section + 4));
    try std.testing.expectEqual(@as(u64, 0x2), readU64(bytes, traps_section + 8));
    try std.testing.expectEqual(@as(u64, 0), traps_offset % 8);
    try std.testing.expectEqual(@as(u64, 72), traps_size);
    try std.testing.expectEqual(@as(u64, 8), readU64(bytes, traps_section + 48));
    try std.testing.expectEqual(@as(u64, 24), readU64(bytes, traps_section + 56));

    try std.testing.expectEqual(@as(u32, 4), readU32(bytes, rela_section + 4));
    try std.testing.expectEqual(@as(u64, 0x40), readU64(bytes, rela_section + 8));
    try std.testing.expectEqual(@as(u32, 6), readU32(bytes, rela_section + 40));
    try std.testing.expectEqual(@as(u32, 4), readU32(bytes, rela_section + 44));
    try std.testing.expectEqual(@as(u64, 72), rela_size_bytes);
    try std.testing.expectEqual(@as(u64, 8), readU64(bytes, rela_section + 48));
    try std.testing.expectEqual(@as(u64, 24), readU64(bytes, rela_section + 56));

    const expected_codes = [_]u16{ 2, 1, 42 };
    var previous_addend: i64 = -1;
    for (expected_codes, 0..) |code, i| {
        const entry = traps_offset + i * 24;
        try std.testing.expectEqual(@as(u64, 0), readU64(bytes, entry));
        try std.testing.expectEqual(code, readU16(bytes, entry + 8));
        try std.testing.expectEqual(@as(u16, 0), readU16(bytes, entry + 10));
        try std.testing.expectEqual(@as(u32, 0), readU32(bytes, entry + 12));
        try std.testing.expectEqual(@as(u32, 0), readU32(bytes, entry + 16));
        try std.testing.expectEqual(@as(u32, 0), readU32(bytes, entry + 20));

        const rela_entry = rela_offset + i * 24;
        try std.testing.expectEqual(@as(u64, i * 24), readU64(bytes, rela_entry));
        try std.testing.expectEqual((@as(u64, 1) << 32) | 257, readU64(bytes, rela_entry + 8));
        const addend = readI64(bytes, rela_entry + 16);
        try std.testing.expect(addend >= 0);
        try std.testing.expect(addend > previous_addend);
        previous_addend = addend;
        const site: usize = text_offset + @as(usize, @intCast(addend));
        const word = std.mem.readInt(u32, bytes[site..][0..4], .little);
        try std.testing.expectEqual(@as(u32, 0xD4200000) | (@as(u32, code) << 5), word);
    }
}
