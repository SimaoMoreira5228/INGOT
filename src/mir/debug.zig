const std = @import("std");
const ir = @import("../ir/ir.zig");
const object_types = @import("../emit/object_types.zig");
const mir = @import("mir.zig");
const regalloc = @import("../regalloc/regalloc.zig");
const frame = @import("frame/layout.zig");

const DebugLocation = object_types.DebugLocation;
const DebugValueLocation = object_types.DebugValueLocation;

fn mirLocation(
    location: regalloc.Location,
    vreg: mir.VReg,
    frame_info: *const frame.FrameInfo,
    cfa_offset: i64,
    comptime Target: type,
) DebugLocation {
    return switch (location) {
        .gpr, .fpr => blk: {
            const reg = Target.dwarfReg(location) orelse break :blk .none;
            break :blk .{ .reg = reg };
        },
        .slot => blk: {
            if (vreg >= frame_info.value_disp.len) break :blk .none;
            const disp = frame_info.value_disp[vreg];
            if (disp == frame.no_disp) break :blk .none;
            break :blk .{ .frame_offset = @as(i64, disp) - cfa_offset };
        },
        .unused => .none,
    };
}

pub fn collectMirLocations(
    arena: std.mem.Allocator,
    func: *const ir.Function,
    mir_func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    frame_info: *const frame.FrameInfo,
    cfa_offset: i64,
    comptime Target: type,
) ![]const DebugValueLocation {
    var list: std.ArrayList(DebugValueLocation) = .empty;
    for (func.values.items) |value| {
        const name = value.name orelse continue;
        if (name.len == 0) continue;
        if (value.ty.isVoid()) continue;
        if (value.id >= mir_func.value_vregs.len) continue;
        const vreg = mir_func.value_vregs[value.id];
        if (vreg == mir.no_vreg) continue;
        if (vreg >= alloc.locations.len) continue;

        const location = mirLocation(alloc.locations[vreg], vreg, frame_info, cfa_offset, Target);
        switch (location) {
            .none => continue,
            else => {},
        }
        try list.append(arena, .{
            .value_id = value.id,
            .location = location,
        });
    }
    return try list.toOwnedSlice(arena);
}

pub fn collectSlotLocations(
    arena: std.mem.Allocator,
    func: *const ir.Function,
    slots: []const u32,
    cfa_above_frame: i64,
) ![]const DebugValueLocation {
    var list: std.ArrayList(DebugValueLocation) = .empty;
    for (func.values.items) |value| {
        const name = value.name orelse continue;
        if (name.len == 0) continue;
        if (value.ty.isVoid()) continue;
        if (value.id >= slots.len) continue;
        const slot = slots[value.id];
        if (slot == std.math.maxInt(u32)) continue;

        const offset = -cfa_above_frame - @as(i64, @intCast(slot));
        try list.append(arena, .{
            .value_id = value.id,
            .location = .{ .frame_offset = offset },
        });
    }
    return try list.toOwnedSlice(arena);
}
