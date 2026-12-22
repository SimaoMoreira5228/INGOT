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

fn sectionOffset(bytes: []const u8, index: usize) usize {
    const shoff: usize = @intCast(readU64(bytes, 40));
    return @intCast(readU64(bytes, shoff + index * 64 + 24));
}

fn sectionSize(bytes: []const u8, index: usize) usize {
    const shoff: usize = @intCast(readU64(bytes, 40));
    return @intCast(readU64(bytes, shoff + index * 64 + 32));
}

fn sectionInfo(bytes: []const u8, index: usize) u32 {
    const shoff: usize = @intCast(readU64(bytes, 40));
    return readU32(bytes, shoff + index * 64 + 44);
}

test "riscv64 ELF object header, flags, anchor symbols, and relocation types" {
    const text = [_]u8{
        0x97, 0x05, 0x00, 0x00, 0x13, 0x85, 0x05, 0x00,
        0x97, 0x00, 0x00, 0x00, 0x67, 0x80, 0x00, 0x00,
    };
    const functions = [_]object_types.FunctionInfo{
        .{ .name = "caller", .offset = 0, .size = 16 },
    };
    const globals = [_]object_types.GlobalInfo{
        .{ .name = "counter", .offset = 0, .size = 8, .alignment = 8 },
    };
    const relocs = [_]object_types.Reloc{
        .{ .offset = 0, .symbol = "counter", .kind = .riscv_pcrel_hi20, .addend = 0 },
        .{ .offset = 4, .symbol = "counter", .kind = .riscv_pcrel_lo12_i, .addend = 0, .anchor = 0 },
        .{ .offset = 8, .symbol = "external_fn", .kind = .riscv_call_plt, .addend = 0 },
    };
    const data = [_]u8{ 7, 0, 0, 0, 0, 0, 0, 0 };

    const bytes = try elf.emitElf64ForArch(
        std.testing.allocator,
        .riscv64,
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
    try std.testing.expectEqual(@as(u16, 243), readU16(bytes, 18));
    try std.testing.expectEqual(@as(u32, 4), readU32(bytes, 48));
    try std.testing.expectEqual(@as(u16, 11), readU16(bytes, 60));
    try std.testing.expectEqual(@as(u16, 8), readU16(bytes, 62));

    const rela = sectionOffset(bytes, 2);
    const symtab = sectionOffset(bytes, 6);
    try std.testing.expectEqual(@as(u32, 3), sectionInfo(bytes, 6));
    const anchor = symtab + 2 * 24;
    try std.testing.expectEqual(@as(u32, 0), readU32(bytes, anchor));
    try std.testing.expectEqual(@as(u8, 0x00), bytes[anchor + 4]);
    try std.testing.expectEqual(@as(u16, 1), readU16(bytes, anchor + 6));
    try std.testing.expectEqual(@as(u64, 0), readU64(bytes, anchor + 8));
    try std.testing.expectEqual(@as(u64, 0), readU64(bytes, anchor + 16));

    const expected_types = [_]u64{ 23, 24, 19 };
    const expected_syms = [_]u64{ 4, 2, 5 };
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

test "riscv64 ELF maps branch, jal, absolute, and call relocation kinds" {
    const text = [_]u8{
        0x97, 0x00, 0x00, 0x00, 0x67, 0x80, 0x00, 0x00,
        0x63, 0x00, 0x00, 0x00, 0x6F, 0x00, 0x00, 0x00,
    };
    const functions = [_]object_types.FunctionInfo{
        .{ .name = "caller", .offset = 0, .size = 16 },
    };
    const relocs = [_]object_types.Reloc{
        .{ .offset = 0, .symbol = "target", .kind = .riscv_call_plt, .addend = 0 },
        .{ .offset = 8, .symbol = "target", .kind = .riscv_branch, .addend = 0 },
        .{ .offset = 12, .symbol = "target", .kind = .riscv_jal, .addend = 0 },
        .{ .offset = 4, .symbol = "target", .kind = .riscv_64, .addend = 0 },
    };

    const bytes = try elf.emitElf64ForArch(
        std.testing.allocator,
        .riscv64,
        &text,
        &functions,
        &relocs,
        &.{},
        &.{},
        &.{},
    );
    defer std.testing.allocator.free(bytes);

    const rela = sectionOffset(bytes, 2);
    const expected_types = [_]u64{ 19, 16, 17, 2 };
    for (relocs, 0..) |reloc, i| {
        const base = rela + i * 24;
        try std.testing.expectEqual(@as(u64, reloc.offset), readU64(bytes, base));
        const info = readU64(bytes, base + 8);
        try std.testing.expectEqual(expected_types[i], info & 0xFFFFFFFF);
        try std.testing.expectEqual(@as(u64, 3), info >> 32);
        try std.testing.expectEqual(@as(i64, 0), readI64(bytes, base + 16));
    }
}

test "riscv64 ELF emits trap table entries with absolute relocations" {
    const text = [_]u8{ 0x13, 0x73, 0x00, 0x10, 0x73, 0x00, 0x10, 0x00 };
    const functions = [_]object_types.FunctionInfo{
        .{ .name = "guarded", .offset = 0, .size = text.len },
    };
    const traps = [_]object_types.TrapInfo{
        .{ .offset = 1, .code = 42, .line = 7, .column = 9 },
        .{ .offset = 5, .code = 3 },
    };

    const bytes = try elf.emitElf64ForArch(
        std.testing.allocator,
        .riscv64,
        &text,
        &functions,
        &.{},
        &.{},
        &.{},
        &traps,
    );
    defer std.testing.allocator.free(bytes);

    try std.testing.expectEqual(@as(u16, 243), readU16(bytes, 18));
    try std.testing.expectEqual(@as(u32, 4), readU32(bytes, 48));
    const traps_section = sectionOffset(bytes, 4);
    const rela_offset = sectionOffset(bytes, 5);
    try std.testing.expectEqual(@as(usize, 48), sectionSize(bytes, 4));
    try std.testing.expectEqual(@as(usize, 48), sectionSize(bytes, 5));
    for (traps, 0..) |trap, i| {
        const entry = traps_section + i * 24;
        try std.testing.expectEqual(@as(u64, 0), readU64(bytes, entry));
        try std.testing.expectEqual(trap.code, readU16(bytes, entry + 8));
        try std.testing.expectEqual(trap.line, readU32(bytes, entry + 12));
        try std.testing.expectEqual(trap.column, readU32(bytes, entry + 16));

        const rela_entry = rela_offset + i * 24;
        try std.testing.expectEqual(@as(u64, i * 24), readU64(bytes, rela_entry));
        try std.testing.expectEqual((@as(u64, 1) << 32) | 2, readU64(bytes, rela_entry + 8));
        try std.testing.expectEqual(@as(i64, trap.offset), readI64(bytes, rela_entry + 16));
    }
}

test "riscv64 ELF rejects relocation kinds from other architectures" {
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
    const riscv_reloc = [_]object_types.Reloc{
        .{ .offset = 0, .symbol = "f", .kind = .riscv_call_plt, .addend = 0 },
    };

    try std.testing.expectError(
        error.RelocationArchMismatch,
        elf.emitElf64ForArch(std.testing.allocator, .riscv64, &text, &functions, &aarch64_reloc, &.{}, &.{}, &.{}),
    );
    try std.testing.expectError(
        error.RelocationArchMismatch,
        elf.emitElf64ForArch(std.testing.allocator, .riscv64, &text, &functions, &x86_reloc, &.{}, &.{}, &.{}),
    );
    try std.testing.expectError(
        error.RelocationArchMismatch,
        elf.emitElf64ForArch(std.testing.allocator, .x86_64, &text, &functions, &riscv_reloc, &.{}, &.{}, &.{}),
    );
    try std.testing.expectError(
        error.RelocationArchMismatch,
        elf.emitElf64ForArch(std.testing.allocator, .aarch64, &text, &functions, &riscv_reloc, &.{}, &.{}, &.{}),
    );
}

test "riscv64 object emitter selects riscv64 ELF with globals and traps" {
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
        \\func @dead() -> void {
        \\entry:
        \\  unreachable
        \\}
    ;
    const mod = try text_mod.parseModule(std.testing.allocator, &ctx, source);

    const bytes = try object.emitObjectBytesForArch(std.testing.allocator, mod, .{}, Arch.riscv64);
    defer std.testing.allocator.free(bytes);

    try std.testing.expectEqual(@as(u16, 243), readU16(bytes, 18));
    try std.testing.expectEqual(@as(u32, 4), readU32(bytes, 48));
    try std.testing.expect(std.mem.indexOf(u8, bytes, "counter") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, ".ingot_traps") != null);
    const rela = sectionOffset(bytes, 2);
    const rela_size = sectionSize(bytes, 2);
    try std.testing.expectEqual(@as(usize, 48), rela_size);
    try std.testing.expectEqual(@as(u64, 23), readU64(bytes, rela + 8) & 0xFFFFFFFF);
    try std.testing.expectEqual(@as(u64, 24), readU64(bytes, rela + 24 + 8) & 0xFFFFFFFF);
    const traps_rela = sectionOffset(bytes, 5);
    try std.testing.expectEqual(@as(u64, 2), readU64(bytes, traps_rela + 8) & 0xFFFFFFFF);
}
