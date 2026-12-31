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
    outgoing: u32 = 0,
};

fn alignUp(value: u64, alignment: u64) u64 {
    return (value + alignment - 1) & ~(alignment - 1);
}

fn isWideRegister(func: *const mir.Function, vreg: mir.VReg) bool {
    return vreg < func.vregs.len and func.vregs[vreg].ty.isWide();
}

// NOTE: loads and stores move a vector in one instruction; anything else may build it in the scratch area.
fn needsScratch(func: *const mir.Function) bool {
    for (func.vregs) |info| {
        if (info.ty.kind == .x87) return true;
    }
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op == .load or inst.op == .store) continue;
            if (inst.dst) |dst| {
                if (isWideRegister(func, dst)) return true;
            }
            for (inst.operands) |operand| {
                if (isWideRegister(func, operand)) return true;
            }
        }
    }
    return false;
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

    // NOTE: the stack is only 16-byte aligned, so 32-byte slots are read and written unaligned.
    var wide_bytes: u32 = 0;
    for (func.vregs) |info| {
        if (info.ty.isWide()) wide_bytes = @max(wide_bytes, info.ty.slotBytes());
    }
    const has_wide = wide_bytes != 0;

    var cursor: u64 = arg_places.outgoingBytes(func, config);
    var wide_on_stack = false;
    for (func.vregs, 0..) |info, vreg| {
        if (info.ty.kind == .void) continue;
        switch (alloc.locations[vreg]) {
            .slot => {},
            else => continue,
        }
        if (vreg < alloc.representative.len and alloc.representative[vreg] != vreg) continue;
        const wide_slot = info.ty.isWide();
        const slot_alignment: u64 = if (wide_slot) 16 else config.word_size;
        const slot_size: u64 = if (wide_slot) info.ty.slotBytes() else config.word_size;
        cursor = alignUp(cursor, slot_alignment);
        value_disp[vreg] = @intCast(cursor);
        wide_on_stack = wide_on_stack or wide_slot;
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
    const temp_alignment: u64 = if (has_wide) 16 else config.word_size;
    const temp_size: u64 = if (has_wide) wide_bytes else config.word_size;
    for (temp_disp) |*disp| {
        cursor = alignUp(cursor, temp_alignment);
        disp.* = @intCast(cursor);
        cursor += temp_size;
        if (cursor > target.max_frame_size) return error.OutputTooLarge;
    }

    var scratch_disp: i32 = no_disp;
    if (has_wide and needsScratch(func)) {
        wide_on_stack = true;
        cursor = alignUp(cursor, 16);
        const scratch_bytes = 3 * @as(u64, wide_bytes);
        if (cursor + scratch_bytes > target.max_frame_size) return error.OutputTooLarge;
        scratch_disp = @intCast(cursor);
        cursor += scratch_bytes;
    }

    var has_call = false;
    if (needs_temp and has_wide) wide_on_stack = true;
    var max_align: u64 = if (wide_on_stack) 16 else config.word_size;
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
