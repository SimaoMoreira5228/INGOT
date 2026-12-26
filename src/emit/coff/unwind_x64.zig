const std = @import("std");
const ct = @import("../types.zig");

const Allocator = std.mem.Allocator;

pub const runtime_function_size = 12;

const unwind_version = 1;
const first_xmm_dwarf = 17;
const small_alloc_limit = 128;
const scaled_limit = std.math.maxInt(u16);

const Operation = enum(u4) {
    push_nonvol = 0,
    alloc_large = 1,
    alloc_small = 2,
    set_fpreg = 3,
    save_nonvol = 4,
    save_nonvol_far = 5,
    save_xmm128 = 8,
    save_xmm128_far = 9,
};

pub const Target = enum {
    text,
    xdata,
};

pub const Tables = struct {
    xdata: std.ArrayList(u8) = .empty,
    pdata: std.ArrayList(u8) = .empty,
    // NOTE: one per `pdata` word, naming the section its stored addend is relative to.
    targets: std.ArrayList(Target) = .empty,
};

// NOTE: a function without a prologue records no offsets, so it gets no entry.
fn describesFrame(unwind: *const ct.UnwindInfo) bool {
    if (unwind.alloc_end != 0 or unwind.cfa_register != null) return true;
    for (unwind.saved()) |saved| {
        if (saved.code_offset != 0) return true;
    }
    return false;
}

fn registerNumber(dwarf: u16) error{Unsupported}!u4 {
    const numbers = [_]u4{ 0, 2, 1, 3, 6, 7, 5, 4, 8, 9, 10, 11, 12, 13, 14, 15 };
    if (dwarf >= numbers.len) return error.Unsupported;
    return numbers[dwarf];
}

const Codes = struct {
    arena: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    prologue: u32 = 0,

    fn add(self: *Codes, offset: u32, operation: Operation, info: u4) !void {
        const code_offset = std.math.cast(u8, offset) orelse return error.OutputTooLarge;
        self.prologue = @max(self.prologue, offset);
        try self.bytes.appendSlice(self.arena, &.{ code_offset, @as(u8, info) << 4 | @backingInt(operation) });
    }

    fn operand(self: *Codes, comptime T: type, value: T) !void {
        var raw: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &raw, value, .little);
        try self.bytes.appendSlice(self.arena, &raw);
    }

    fn allocation(self: *Codes, offset: u32, size: u32) !void {
        if (size <= small_alloc_limit) {
            try self.add(offset, .alloc_small, @intCast(size / 8 - 1));
        } else if (size / 8 <= scaled_limit) {
            try self.add(offset, .alloc_large, 0);
            try self.operand(u16, @intCast(size / 8));
        } else {
            try self.add(offset, .alloc_large, 1);
            try self.operand(u32, size);
        }
    }

    fn save(self: *Codes, unwind: *const ct.UnwindInfo, saved: ct.SavedReg) !void {
        const xmm = saved.reg >= first_xmm_dwarf;
        const register: u4 = if (xmm) @intCast(saved.reg - first_xmm_dwarf) else try registerNumber(saved.reg);
        const from_base = @as(i64, unwind.cfa_offset) - saved.cfa_offset;
        const displacement = std.math.cast(u32, from_base) orelse return error.Unsupported;
        const scale: u32 = if (xmm) 16 else 8;

        if (displacement % scale == 0 and displacement / scale <= scaled_limit) {
            try self.add(saved.code_offset, if (xmm) .save_xmm128 else .save_nonvol, register);
            try self.operand(u16, @intCast(displacement / scale));
        } else {
            try self.add(saved.code_offset, if (xmm) .save_xmm128_far else .save_nonvol_far, register);
            try self.operand(u32, displacement);
        }
    }
};

// NOTE: codes are listed from the last prologue instruction back to the first.
fn appendInfo(arena: Allocator, xdata: *std.ArrayList(u8), unwind: *const ct.UnwindInfo) !void {
    var codes = Codes{ .arena = arena };
    const saved = unwind.saved();

    if (unwind.cfa_register != null) {
        if (unwind.cfa_register_end == 0) return error.Unsupported;
        try codes.add(unwind.cfa_register_end, .set_fpreg, 0);
    }

    var index = saved.len;
    while (index > 0) {
        index -= 1;
        if (!saved[index].pushed) try codes.save(unwind, saved[index]);
    }
    if (unwind.alloc_end != 0) try codes.allocation(unwind.alloc_end, unwind.frame_size);

    index = saved.len;
    while (index > 0) {
        index -= 1;
        if (!saved[index].pushed) continue;
        try codes.add(saved[index].code_offset, .push_nonvol, try registerNumber(saved[index].reg));
    }

    const slots = std.math.cast(u8, codes.bytes.items.len / 2) orelse return error.OutputTooLarge;
    const prologue = std.math.cast(u8, codes.prologue) orelse return error.OutputTooLarge;
    const frame_register: u8 = if (unwind.cfa_register) |register|
        try registerNumber(register)
    else
        0;
    try xdata.appendSlice(arena, &.{ unwind_version, prologue, slots, frame_register });
    try xdata.appendSlice(arena, codes.bytes.items);
    while (xdata.items.len % 4 != 0) try xdata.append(arena, 0);
}

fn appendWord(arena: Allocator, tables: *Tables, target: Target, addend: u32) !void {
    var raw: [4]u8 = undefined;
    std.mem.writeInt(u32, &raw, addend, .little);
    try tables.pdata.appendSlice(arena, &raw);
    try tables.targets.append(arena, target);
}

// NOTE: functions arrive in address order, which is the order Windows requires of `.pdata`.
pub fn build(arena: Allocator, functions: []const ct.FunctionInfo) !Tables {
    var tables = Tables{};
    for (functions) |func| {
        // NOTE: Windows needs a frame register to describe a realigned frame, so these get no entry.
        if (func.unwind.anchor_slot != null) continue;
        if (func.linkage == .available or !describesFrame(&func.unwind)) continue;
        const info_offset = std.math.cast(u32, tables.xdata.items.len) orelse return error.OutputTooLarge;
        try appendInfo(arena, &tables.xdata, &func.unwind);
        try appendWord(arena, &tables, .text, func.offset);
        try appendWord(arena, &tables, .text, func.offset + func.size);
        try appendWord(arena, &tables, .xdata, info_offset);
    }
    return tables;
}

test "dynamic x64 frames encode a Windows unwind frame register" {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const functions = [_]ct.FunctionInfo{.{
        .name = "dynamic",
        .offset = 0,
        .size = 16,
        .unwind = .{
            .cfa_register = 15,
            .cfa_register_end = 7,
        },
    }};
    const tables = try build(scratch.allocator(), &functions);

    try std.testing.expectEqualSlices(u8, &.{ 1, 7, 1, 15, 7, 3, 0, 0 }, tables.xdata.items);
    try std.testing.expectEqual(@as(usize, runtime_function_size), tables.pdata.items.len);
}
