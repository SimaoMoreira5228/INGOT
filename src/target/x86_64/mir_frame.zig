const std = @import("std");
const mir = @import("../../mir/mir.zig");
const ct = @import("codegen_types.zig");
const regalloc = @import("mir_regalloc.zig");

pub const no_disp: i32 = std.math.minInt(i32);

pub const FrameInfo = struct {
    value_disp: []i32,
    alloca_disp: []i32,
    temp_disp: []i32,
    callee_disp: [regalloc.callee_gprs.len]i32,
    frame_size: u32,
};

pub fn layoutFrame(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    max_params: usize,
) ct.Error!FrameInfo {
    const vcount = func.vregs.len;
    const value_disp = try arena.alloc(i32, vcount);
    @memset(value_disp, no_disp);
    const alloca_disp = try arena.alloc(i32, vcount);
    @memset(alloca_disp, no_disp);

    var cursor: u64 = 0;
    for (func.vregs, 0..) |info, vreg| {
        if (info.ty.kind == .void) continue;
        switch (alloc.locations[vreg]) {
            .slot => {},
            else => continue,
        }
        cursor = ct.alignUpU64(cursor, 8);
        cursor += 8;
        if (cursor > ct.max_frame_size) return error.OutputTooLarge;
        value_disp[vreg] = -@as(i32, @intCast(cursor));
    }

    const temp_disp = try arena.alloc(i32, max_params);
    for (temp_disp) |*disp| {
        cursor = ct.alignUpU64(cursor, 8);
        cursor += 8;
        if (cursor > ct.max_frame_size) return error.OutputTooLarge;
        disp.* = -@as(i32, @intCast(cursor));
    }

    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .alloca) continue;
            const dst = inst.dst orelse return error.MissingSlot;
            if (dst >= alloca_disp.len) return error.MissingSlot;
            const info = switch (inst.extra) {
                .alloca => |a| a,
                else => return error.Unsupported,
            };
            cursor = std.math.add(u64, cursor, info.bytes) catch return error.OutputTooLarge;
            cursor = ct.alignUpU64(cursor, info.alignment);
            if (cursor > ct.max_frame_size) return error.OutputTooLarge;
            alloca_disp[dst] = -@as(i32, @intCast(cursor));
        }
    }

    var callee_disp: [regalloc.callee_gprs.len]i32 = @splat(no_disp);
    for (alloc.callee_used, 0..) |used, i| {
        if (!used) continue;
        cursor = ct.alignUpU64(cursor, 8);
        cursor += 8;
        if (cursor > ct.max_frame_size) return error.OutputTooLarge;
        callee_disp[i] = -@as(i32, @intCast(cursor));
    }

    const frame = ct.alignUpU64(cursor, 16);
    if (frame > ct.max_frame_size) return error.OutputTooLarge;

    return .{
        .value_disp = value_disp,
        .alloca_disp = alloca_disp,
        .temp_disp = temp_disp,
        .callee_disp = callee_disp,
        .frame_size = @intCast(frame),
    };
}
