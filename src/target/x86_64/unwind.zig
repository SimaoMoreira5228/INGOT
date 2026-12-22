const std = @import("std");
const encode = @import("x86_64_gen");
const abi = @import("abi.zig");
const ct = @import("codegen_types.zig");
const mir_config = @import("mir_config.zig");
const regalloc = @import("../../mir/regalloc.zig");

pub fn dwarfReg(reg: encode.Reg) u16 {
    return switch (reg) {
        .rax => 0,
        .rdx => 1,
        .rcx => 2,
        .rbx => 3,
        .rsi => 4,
        .rdi => 5,
        .rbp => 6,
        .rsp => 7,
        .r8 => 8,
        .r9 => 9,
        .r10 => 10,
        .r11 => 11,
        .r12 => 12,
        .r13 => 13,
        .r14 => 14,
        .r15 => 15,
    };
}

pub fn buildMirUnwind(
    alloc: *const regalloc.Alloc,
    frame_size: u32,
    prologue_end: usize,
) ct.Error!ct.UnwindInfo {
    var unwind: ct.UnwindInfo = .{};
    var callee_count: u32 = 0;
    for (alloc.callee_used) |used| {
        if (used) callee_count += 1;
    }
    unwind.cfa_offset = 8 + 8 * callee_count + frame_size;
    if (prologue_end > std.math.maxInt(u32)) return error.OutputTooLarge;
    unwind.prologue_end = @intCast(prologue_end);

    var push_index: u32 = 0;
    for (mir_config.callee_gprs, 0..) |id, i| {
        if (!alloc.callee_used[i]) continue;
        const reg = try mir_config.regFromId(id);
        push_index += 1;
        try unwind.addSavedReg(dwarfReg(reg), @intCast(8 * (push_index + 1)));
    }
    return unwind;
}

pub fn buildFallbackUnwind(
    preserved: []const abi.Preserved,
    preserve_slots: []const u32,
    frame: u32,
    prologue_end: usize,
) ct.Error!ct.UnwindInfo {
    var unwind: ct.UnwindInfo = .{};
    unwind.cfa_offset = 16 + frame;
    if (prologue_end > std.math.maxInt(u32)) return error.OutputTooLarge;
    unwind.prologue_end = @intCast(prologue_end);
    try unwind.addSavedReg(6, 16);
    for (preserved, 0..) |item, i| {
        if (i >= preserve_slots.len) return error.MissingSlot;
        const offset: i32 = @intCast(16 + preserve_slots[i]);
        switch (item) {
            .gpr => |reg| try unwind.addSavedReg(dwarfReg(reg), offset),
            .xmm => |xmm| try unwind.addSavedReg(17 + @as(u16, xmm), offset),
        }
    }
    return unwind;
}
