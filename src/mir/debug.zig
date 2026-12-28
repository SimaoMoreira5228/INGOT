const std = @import("std");
const ir = @import("../ir/mod.zig");
const object_types = @import("../emit/types.zig");
const mir = @import("mod.zig");
const frame = @import("frame/layout.zig");

const DebugLocation = object_types.DebugLocation;

fn location(
    variable: *const ir.debug.Variable,
    mir_func: *const mir.Function,
    frame_info: *const frame.FrameInfo,
    cfa_offset: i64,
) DebugLocation {
    if (variable.storage != .address) return .none;
    const value = variable.storage.address;
    if (value.block == null or value.id >= mir_func.value_vregs.len) return .none;
    const vreg = mir_func.value_vregs[value.id];
    if (vreg == mir.no_vreg or vreg >= frame_info.alloca_disp.len) return .none;
    const disp = frame_info.alloca_disp[vreg];
    if (disp == frame.no_disp) return .none;

    const offset = @as(i64, disp) - cfa_offset;
    if (variable.realign == 0) return .{ .frame_offset = offset };
    return .{ .realigned = .{ .offset = offset, .alignment = variable.realign } };
}

pub fn collectMirLocations(
    arena: std.mem.Allocator,
    func: *const ir.Function,
    mir_func: *const mir.Function,
    frame_info: *const frame.FrameInfo,
    cfa_offset: i64,
) ![]const DebugLocation {
    const described = func.debug orelse return &.{};
    const locations = try arena.alloc(DebugLocation, described.variables.items.len);
    for (locations, described.variables.items) |*slot, *variable| {
        slot.* = location(variable, mir_func, frame_info, cfa_offset);
    }
    return locations;
}
