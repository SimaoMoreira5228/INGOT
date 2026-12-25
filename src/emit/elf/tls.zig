const std = @import("std");
const object_types = @import("../types.zig");

const GlobalInfo = object_types.GlobalInfo;

pub const section_name = ".tdata";

pub const Split = struct {
    data: []const u8,
    thread_data: []const u8,
    globals: []const GlobalInfo,
    thread_alignment: u32 = 1,
};

// NOTE: thread-local bytes move to their own section. Zeroed variables stay in it too, so there is no `.tbss`.
pub fn split(arena: std.mem.Allocator, data: []const u8, globals: []const GlobalInfo) !Split {
    for (globals) |global| {
        if (!global.is_extern and global.thread_local) break;
    } else return .{ .data = data, .thread_data = &.{}, .globals = globals };

    var shared: std.ArrayList(u8) = .empty;
    var per_thread: std.ArrayList(u8) = .empty;
    var thread_alignment: u32 = 1;
    const moved = try arena.dupe(GlobalInfo, globals);
    for (moved) |*global| {
        if (global.is_extern) continue;
        const target = if (global.thread_local) &per_thread else &shared;
        const offset = std.mem.alignForward(usize, target.items.len, global.alignment);
        try target.appendNTimes(arena, 0, offset - target.items.len);
        try target.appendSlice(arena, data[global.offset..][0..global.size]);
        global.offset = std.math.cast(u32, offset) orelse return error.OutputTooLarge;
        if (global.thread_local) thread_alignment = @max(thread_alignment, global.alignment);
    }
    return .{
        .data = shared.items,
        .thread_data = per_thread.items,
        .globals = moved,
        .thread_alignment = thread_alignment,
    };
}
