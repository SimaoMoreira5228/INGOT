const std = @import("std");
const object_types = @import("../types.zig");

const GlobalInfo = object_types.GlobalInfo;

pub const Split = struct {
    data: []const u8,
    thread_data: []const u8,
    init_array: []const u8,
    fini_array: []const u8,
    globals: []const GlobalInfo,
    thread_alignment: u32 = 1,
    init_alignment: u32 = 8,
    fini_alignment: u32 = 8,
};

fn targetFor(global: GlobalInfo) enum { data, thread, init, fini } {
    if (global.section) |section| {
        if (std.mem.eql(u8, section, ".init_array")) return .init;
        if (std.mem.eql(u8, section, ".fini_array")) return .fini;
    }
    if (global.thread_local) return .thread;
    return .data;
}

pub fn split(arena: std.mem.Allocator, data: []const u8, globals: []const GlobalInfo) !Split {
    var shared: std.ArrayList(u8) = .empty;
    var per_thread: std.ArrayList(u8) = .empty;
    var init_array: std.ArrayList(u8) = .empty;
    var fini_array: std.ArrayList(u8) = .empty;
    var thread_alignment: u32 = 1;
    var init_alignment: u32 = 8;
    var fini_alignment: u32 = 8;
    const moved = try arena.dupe(GlobalInfo, globals);
    for (moved) |*global| {
        if (global.is_extern) continue;
        const target = switch (targetFor(global.*)) {
            .data => &shared,
            .thread => &per_thread,
            .init => &init_array,
            .fini => &fini_array,
        };
        const offset = std.mem.alignForward(usize, target.items.len, global.alignment);
        try target.appendNTimes(arena, 0, offset - target.items.len);
        try target.appendSlice(arena, data[global.offset..][0..global.size]);
        global.offset = std.math.cast(u32, offset) orelse return error.OutputTooLarge;
        switch (targetFor(global.*)) {
            .thread => thread_alignment = @max(thread_alignment, global.alignment),
            .init => init_alignment = @max(init_alignment, global.alignment),
            .fini => fini_alignment = @max(fini_alignment, global.alignment),
            .data => {},
        }
    }
    return .{
        .data = shared.items,
        .thread_data = per_thread.items,
        .init_array = init_array.items,
        .fini_array = fini_array.items,
        .globals = moved,
        .thread_alignment = thread_alignment,
        .init_alignment = init_alignment,
        .fini_alignment = fini_alignment,
    };
}
