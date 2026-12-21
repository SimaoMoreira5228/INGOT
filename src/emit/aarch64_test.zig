const std = @import("std");
const elf = @import("elf.zig");
const object = @import("object.zig");
const object_types = @import("object_types.zig");
const ir = @import("../ir/ir.zig");
const text_mod = @import("../ir/text.zig");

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
    );
    defer std.testing.allocator.free(bytes);

    try std.testing.expectEqualSlices(u8, "\x7fELF", bytes[0..4]);
    try std.testing.expectEqual(@as(u8, 2), bytes[4]);
    try std.testing.expectEqual(@as(u8, 1), bytes[5]);
    try std.testing.expectEqual(@as(u16, 183), readU16(bytes, 18));
    try std.testing.expectEqual(@as(u32, 0), readU32(bytes, 48));
    try std.testing.expectEqual(@as(u16, 7), readU16(bytes, 60));
    try std.testing.expectEqual(@as(u16, 6), readU16(bytes, 62));

    const rela = relaOffset(bytes);
    const expected_types = [_]u64{ 275, 277, 283 };
    const expected_syms = [_]u64{ 2, 2, 3 };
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
    );
    defer std.testing.allocator.free(bytes);

    const rela = relaOffset(bytes);
    const info = readU64(bytes, rela + 8);
    try std.testing.expectEqual(@as(u64, 282), info & 0xffffffff);
    try std.testing.expectEqual(@as(u64, 2), info >> 32);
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
        elf.emitElf64ForArch(std.testing.allocator, .x86_64, &text, &functions, &aarch64_reloc, &.{}, &.{}),
    );
    try std.testing.expectError(
        error.RelocationArchMismatch,
        elf.emitElf64ForArch(std.testing.allocator, .aarch64, &text, &functions, &x86_reloc, &.{}, &.{}),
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
