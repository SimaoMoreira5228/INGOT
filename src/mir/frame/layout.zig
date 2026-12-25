const std = @import("std");
const arg_places = @import("../arg_places.zig");
const mir = @import("../mod.zig");
const regalloc = @import("../../regalloc/mod.zig");
const edges = @import("../edges.zig");
const target = @import("../target.zig");

pub const no_disp = target.no_disp;

pub const FrameInfo = struct {
    value_disp: []i32,
    alloca_disp: []i32,
    temp_disp: []i32,
    scratch_disp: i32 = no_disp,
    canary_disp: i32 = no_disp,
    save_disp: i32 = no_disp,
    frame_size: u32,
    // NOTE: the bytes above `sp` that calls write their arguments to.
    outgoing: u32 = 0,
};

fn alignUp(value: u64, alignment: u64) u64 {
    return (value + alignment - 1) & ~(alignment - 1);
}

pub fn layoutFrame(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    max_params: usize,
    config: *const target.Config,
) !FrameInfo {
    return layoutFrameWithCanary(arena, func, alloc, max_params, config, false, 0);
}

pub fn layoutFrameWithCanary(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    max_params: usize,
    config: *const target.Config,
    want_canary: bool,
    save_bytes: u32,
) !FrameInfo {
    const vcount = func.vregs.len;
    const value_disp = try arena.alloc(i32, vcount);
    @memset(value_disp, no_disp);
    const alloca_disp = try arena.alloc(i32, vcount);
    @memset(alloca_disp, no_disp);

    var has_vector = false;
    for (func.vregs) |info| {
        if (info.ty.isVector()) {
            has_vector = true;
            break;
        }
    }

    var cursor: u64 = arg_places.outgoingBytes(func, config);
    for (func.vregs, 0..) |info, vreg| {
        if (info.ty.kind == .void) continue;
        switch (alloc.locations[vreg]) {
            .slot => {},
            else => continue,
        }
        if (vreg < alloc.representative.len and alloc.representative[vreg] != vreg) continue;
        const vector_slot = info.ty.isVector();
        const slot_alignment: u64 = if (vector_slot) 16 else config.word_size;
        const slot_size: u64 = if (vector_slot) 16 else config.word_size;
        cursor = alignUp(cursor, slot_alignment);
        value_disp[vreg] = @intCast(cursor);
        cursor += slot_size;
        if (cursor > target.max_frame_size) return error.OutputTooLarge;
    }
    for (func.vregs, 0..) |_, vreg| {
        if (vreg >= alloc.representative.len) continue;
        const rep = alloc.representative[vreg];
        if (rep == vreg) continue;
        if (rep < value_disp.len) {
            value_disp[vreg] = value_disp[rep];
        }
    }

    const needs_temp = try edges.anyEdgeNeedsTemp(arena, func, alloc, value_disp);
    const temp_len: usize = if (needs_temp) max_params else 0;
    const temp_disp = try arena.alloc(i32, temp_len);
    const temp_alignment: u64 = if (has_vector) 16 else config.word_size;
    const temp_size: u64 = if (has_vector) 16 else config.word_size;
    for (temp_disp) |*disp| {
        cursor = alignUp(cursor, temp_alignment);
        disp.* = @intCast(cursor);
        cursor += temp_size;
        if (cursor > target.max_frame_size) return error.OutputTooLarge;
    }

    var scratch_disp: i32 = no_disp;
    if (has_vector) {
        cursor = alignUp(cursor, 16);
        if (cursor + 48 > target.max_frame_size) return error.OutputTooLarge;
        scratch_disp = @intCast(cursor);
        cursor += 48;
    }

    var has_call = false;
    var max_align: u64 = if (has_vector) 16 else config.word_size;
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op.isCallLike() or inst.op.movesStack()) has_call = true;
            if (inst.op != .alloca) continue;
            const dst = inst.dst orelse return error.MissingSlot;
            if (dst >= alloca_disp.len) return error.MissingSlot;
            const info = switch (inst.extra) {
                .alloca => |a| a,
                else => return error.Unsupported,
            };
            max_align = @max(max_align, @as(u64, info.alignment));
            cursor = alignUp(cursor, info.alignment);
            alloca_disp[dst] = @intCast(cursor);
            cursor = std.math.add(u64, cursor, info.bytes) catch return error.OutputTooLarge;
            if (cursor > target.max_frame_size) return error.OutputTooLarge;
        }
    }

    var canary_disp: i32 = no_disp;
    if (want_canary) {
        cursor = alignUp(cursor, config.word_size);
        if (cursor + config.word_size > target.max_frame_size) return error.OutputTooLarge;
        canary_disp = @intCast(cursor);
        cursor += config.word_size;
    }

    var save_disp: i32 = no_disp;
    if (save_bytes > 0) {
        cursor = alignUp(cursor, 16);
        if (cursor + save_bytes > target.max_frame_size) return error.OutputTooLarge;
        save_disp = @intCast(cursor);
        cursor += save_bytes;
    }

    var callee_count: usize = 0;
    for (alloc.callee_used) |used| {
        if (used) callee_count += 1;
    }
    for (alloc.callee_fpr_used) |used| {
        if (used) callee_count += 1;
    }

    const need_aligned_frame = has_call or max_align > config.word_size;
    var frame: u64 = undefined;
    if (need_aligned_frame) {
        frame = alignUp(cursor, config.stack_alignment);
        const saved = config.entry_stack_offset + @as(u64, @intCast(callee_count)) * config.word_size;
        const saved_mod = saved % config.stack_alignment;
        if (saved_mod != 0) {
            frame += config.stack_alignment - saved_mod;
        }
    } else {
        frame = alignUp(cursor, config.frame_alignment);
    }
    if (frame > target.max_frame_size) return error.OutputTooLarge;

    return .{
        .value_disp = value_disp,
        .alloca_disp = alloca_disp,
        .temp_disp = temp_disp,
        .scratch_disp = scratch_disp,
        .canary_disp = canary_disp,
        .save_disp = save_disp,
        .frame_size = @intCast(frame),
        .outgoing = @intCast(alignUp(arg_places.outgoingBytes(func, config), 16)),
    };
}
