const std = @import("std");
const object_types = @import("../types.zig");

const Arch = object_types.Arch;
const FunctionInfo = object_types.FunctionInfo;

pub const Reloc = struct {
    offset: u32,
    addend: i64,
};

const cfa_def: u8 = 0x0c;
const cfa_def_expression: u8 = 0x0f;
const op_breg0: u8 = 0x70;
const op_deref: u8 = 0x06;
const op_plus_uconst: u8 = 0x23;
const cfa_offset: u8 = 0x0e;
const def_cfa: u8 = 0x0c;
const offset_extended: u8 = 0x05;
const advance_loc1: u8 = 0x02;
const advance_loc2: u8 = 0x03;
const advance_loc4: u8 = 0x04;
const aarch64_negate_ra_state: u8 = 0x2d;
const nop: u8 = 0x00;
const pcrel_sdata4: u8 = 0x1b;

fn appendU8(out: *std.ArrayList(u8), alloc: std.mem.Allocator, value: u8) !void {
    try out.append(alloc, value);
}

fn appendU16(out: *std.ArrayList(u8), alloc: std.mem.Allocator, value: u16) !void {
    var bytes: [2]u8 = undefined;
    std.mem.writeInt(u16, &bytes, value, .little);
    try out.appendSlice(alloc, &bytes);
}

fn appendU32(out: *std.ArrayList(u8), alloc: std.mem.Allocator, value: u32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    try out.appendSlice(alloc, &bytes);
}

fn appendUleb(out: *std.ArrayList(u8), alloc: std.mem.Allocator, value: u32) !void {
    var remaining = value;
    while (true) {
        var byte: u8 = @truncate(remaining & 0x7f);
        remaining >>= 7;
        if (remaining != 0) byte |= 0x80;
        try out.append(alloc, byte);
        if (remaining == 0) break;
    }
}

fn appendSleb(out: *std.ArrayList(u8), alloc: std.mem.Allocator, value: i32) !void {
    var remaining = value;
    while (true) {
        var byte: u8 = @truncate(@as(u32, @bitCast(remaining)) & 0x7f);
        remaining >>= 7;
        const sign = (byte & 0x40) != 0;
        if ((remaining == 0 and !sign) or (remaining == -1 and sign)) {
            try out.append(alloc, byte);
            break;
        }
        byte |= 0x80;
        try out.append(alloc, byte);
    }
}

fn patchU32(out: *std.ArrayList(u8), offset: usize, value: u32) void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    @memcpy(out.items[offset..][0..4], &bytes);
}

fn padTo8(out: *std.ArrayList(u8), alloc: std.mem.Allocator, start: usize) !void {
    while ((out.items.len - start) % 8 != 0) {
        try out.append(alloc, nop);
    }
}

fn dataAlign(arch: Arch) i32 {
    return switch (arch) {
        .x86_64 => -8,
        .aarch64 => -4,
        .riscv64 => -8,
    };
}

fn cfaRegister(arch: Arch) u32 {
    return switch (arch) {
        .x86_64 => 7,
        .aarch64 => 31,
        .riscv64 => 2,
    };
}

fn returnColumn(arch: Arch) u32 {
    return switch (arch) {
        .x86_64 => 16,
        .aarch64 => 30,
        .riscv64 => 1,
    };
}

fn entryCfaOffset(arch: Arch) u32 {
    return switch (arch) {
        .x86_64 => 8,
        .aarch64 => 0,
        .riscv64 => 0,
    };
}

fn emitAdvanceLoc(out: *std.ArrayList(u8), alloc: std.mem.Allocator, delta: u32) !void {
    if (delta == 0) return;
    if (delta < 64) {
        try appendU8(out, alloc, 0x40 | @as(u8, @intCast(delta)));
        return;
    }
    if (delta <= std.math.maxInt(u8)) {
        try appendU8(out, alloc, advance_loc1);
        try appendU8(out, alloc, @intCast(delta));
        return;
    }
    if (delta <= std.math.maxInt(u16)) {
        try appendU8(out, alloc, advance_loc2);
        try appendU16(out, alloc, @intCast(delta));
        return;
    }
    try appendU8(out, alloc, advance_loc4);
    try appendU32(out, alloc, delta);
}

// NOTE: a DWARF expression for `*(sp + slot) + bias`.
fn appendAnchoredCfa(out: *std.ArrayList(u8), alloc: std.mem.Allocator, arch: Arch, slot: u32, bias: u32) !void {
    var expression: std.ArrayList(u8) = .empty;
    defer expression.deinit(alloc);
    try appendU8(&expression, alloc, op_breg0 + @as(u8, @intCast(cfaRegister(arch))));
    try appendSleb(&expression, alloc, std.math.cast(i32, slot) orelse return error.OutputTooLarge);
    try appendU8(&expression, alloc, op_deref);
    try appendU8(&expression, alloc, op_plus_uconst);
    try appendUleb(&expression, alloc, bias);

    try appendU8(out, alloc, cfa_def_expression);
    try appendUleb(out, alloc, @intCast(expression.items.len));
    try out.appendSlice(alloc, expression.items);
}

fn writeCie(out: *std.ArrayList(u8), alloc: std.mem.Allocator, arch: Arch) !void {
    const start = out.items.len;
    try appendU32(out, alloc, 0);
    try appendU32(out, alloc, 0);
    try appendU8(out, alloc, 1);
    try out.appendSlice(alloc, "zR\x00");
    try appendUleb(out, alloc, 1);
    try appendSleb(out, alloc, dataAlign(arch));
    try appendU8(out, alloc, @intCast(returnColumn(arch)));
    try appendUleb(out, alloc, 1);
    try appendU8(out, alloc, pcrel_sdata4);
    try appendU8(out, alloc, cfa_def);
    try appendUleb(out, alloc, cfaRegister(arch));
    try appendUleb(out, alloc, entryCfaOffset(arch));
    if (arch == .x86_64) {
        try appendU8(out, alloc, 0x80 | 16);
        try appendUleb(out, alloc, 1);
    }
    try padTo8(out, alloc, start);
    if (out.items.len - start - 4 > std.math.maxInt(u32)) return error.OutputTooLarge;
    patchU32(out, start, @intCast(out.items.len - start - 4));
}

pub fn build(
    alloc: std.mem.Allocator,
    arch: Arch,
    functions: []const FunctionInfo,
    out: *std.ArrayList(u8),
) ![]Reloc {
    var relocs: std.ArrayList(Reloc) = .empty;
    try writeCie(out, alloc, arch);

    const align_abs: i32 = -dataAlign(arch);
    const entry_offset = entryCfaOffset(arch);

    for (functions) |func| {
        if (func.linkage == .available) continue;
        const start = out.items.len;
        try appendU32(out, alloc, 0);
        try appendU32(out, alloc, @intCast(start + 4));
        try appendU32(out, alloc, 0);
        try appendU32(out, alloc, func.size);
        try appendUleb(out, alloc, 0);

        const signed_from = func.unwind.ra_signed_from;
        if (signed_from > 0) {
            try emitAdvanceLoc(out, alloc, signed_from);
            try appendU8(out, alloc, aarch64_negate_ra_state);
        }
        if (func.unwind.prologue_end > signed_from) {
            try emitAdvanceLoc(out, alloc, func.unwind.prologue_end - signed_from);
        }
        if (func.unwind.cfa_register) |register| {
            try appendU8(out, alloc, def_cfa);
            try appendUleb(out, alloc, register);
            try appendUleb(out, alloc, func.unwind.cfa_offset);
        } else if (func.unwind.anchor_slot) |slot| {
            try appendAnchoredCfa(out, alloc, arch, slot, func.unwind.anchor_bias);
        } else if (func.unwind.cfa_offset != entry_offset) {
            try appendU8(out, alloc, cfa_offset);
            try appendUleb(out, alloc, func.unwind.cfa_offset);
        }
        for (func.unwind.saved()) |saved| {
            if (saved.cfa_offset < 0) continue;
            const factored: u32 = @intCast(@divTrunc(saved.cfa_offset, align_abs));
            if (saved.reg < 64) {
                try appendU8(out, alloc, 0x80 | @as(u8, @intCast(saved.reg)));
                try appendUleb(out, alloc, factored);
            } else {
                try appendU8(out, alloc, offset_extended);
                try appendUleb(out, alloc, saved.reg);
                try appendUleb(out, alloc, factored);
            }
        }

        try padTo8(out, alloc, start);
        if (out.items.len - start - 4 > std.math.maxInt(u32)) return error.OutputTooLarge;
        patchU32(out, start, @intCast(out.items.len - start - 4));
        if (start + 8 > std.math.maxInt(u32)) return error.OutputTooLarge;
        try relocs.append(alloc, .{
            .offset = @intCast(start + 8),
            .addend = @intCast(func.offset),
        });
    }

    return relocs.items;
}
