const std = @import("std");
const encode = @import("x86_64_gen");
const abi = @import("abi.zig");
const ct = @import("types.zig");
const mir_config = @import("mir/config.zig");
const regalloc = @import("../../regalloc/mod.zig");

pub fn dwarfReg(reg: encode.Reg) u16 {
    return mir_config.dwarfRegNumber(reg);
}

pub fn buildMirUnwind(
    alloc: *const regalloc.Alloc,
    frame_size: u32,
    prologue_end: usize,
    realigned: bool,
) ct.Error!ct.UnwindInfo {
    var unwind: ct.UnwindInfo = .{};
    var callee_count: u32 = @intFromBool(realigned);
    for (alloc.callee_used, mir_config.callee_gprs) |used, id| {
        if (used and !(realigned and try mir_config.regFromId(id) == .rbp)) callee_count += 1;
    }
    unwind.cfa_offset = 8 + 8 * callee_count + frame_size;
    if (prologue_end > std.math.maxInt(u32)) return error.OutputTooLarge;
    unwind.prologue_end = @intCast(prologue_end);

    var push_index: u32 = 0;
    if (realigned) {
        push_index = 1;
        try unwind.addSavedReg(dwarfReg(.rbp), 16);
        unwind.anchor_slot = frame_size;
    }
    for (mir_config.callee_gprs, 0..) |id, i| {
        if (!alloc.callee_used[i]) continue;
        const reg = try mir_config.regFromId(id);
        if (realigned and reg == .rbp) continue;
        push_index += 1;
        try unwind.addSavedReg(dwarfReg(reg), @intCast(8 * (push_index + 1)));
        unwind.saved_regs[unwind.saved_count - 1].pushed = true;
    }
    unwind.frame_size = frame_size;
    return unwind;
}

// NOTE: saves are recorded in the order the unwind entries list their registers.
pub const PrologueMarks = struct {
    saves: [@typeInfo(@FieldType(ct.UnwindInfo, "saved_regs")).array.len]u32 = undefined,
    count: usize = 0,
    alloc_end: usize = 0,

    pub fn save(self: *PrologueMarks, offset: usize) void {
        if (self.count >= self.saves.len) return;
        self.saves[self.count] = @intCast(offset);
        self.count += 1;
    }

    pub fn apply(self: *const PrologueMarks, unwind: *ct.UnwindInfo, start: usize) void {
        const recorded = @min(self.count, unwind.saved_count);
        for (unwind.saved_regs[0..recorded], self.saves[0..recorded]) |*saved, end| {
            saved.code_offset = @intCast(end - start);
        }
        if (self.alloc_end != 0) unwind.alloc_end = @intCast(self.alloc_end - start);
    }
};

pub fn addPreserved(unwind: *ct.UnwindInfo, item: abi.Preserved, offset: i32) !void {
    switch (item) {
        .gpr => |reg| try unwind.addSavedReg(dwarfReg(reg), offset),
        .xmm => |xmm| try unwind.addSavedReg(17 + @as(u16, xmm), offset),
    }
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
        try addPreserved(&unwind, item, @intCast(16 + preserve_slots[i]));
    }
    return unwind;
}
