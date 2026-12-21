const std = @import("std");
const mir = @import("../../mir/mir.zig");
const ct = @import("codegen_types.zig");
const regalloc = @import("mir_regalloc.zig");

pub const no_disp: i32 = std.math.minInt(i32);

pub const FrameInfo = struct {
    value_disp: []i32,
    alloca_disp: []i32,
    temp_disp: []i32,
    frame_size: u32,
};

const LocKey = union(enum) {
    gpr: u8,
    xmm: u8,
    disp: i32,
};

const Move = struct {
    src: LocKey,
    dst: LocKey,
};

fn locKeyOf(
    vreg: mir.VReg,
    alloc: *const regalloc.Alloc,
    value_disp: []const i32,
) ?LocKey {
    if (vreg >= alloc.locations.len) return null;
    return switch (alloc.locations[vreg]) {
        .gpr => |reg| .{ .gpr = @backingInt(reg) },
        .xmm => |xmm| .{ .xmm = xmm },
        .slot => blk: {
            if (vreg >= value_disp.len) break :blk null;
            const disp = value_disp[vreg];
            if (disp == no_disp) break :blk null;
            break :blk .{ .disp = disp };
        },
        .unused => null,
    };
}

fn locKeyEql(a: LocKey, b: LocKey) bool {
    return switch (a) {
        .gpr => |ar| switch (b) {
            .gpr => |br| ar == br,
            else => false,
        },
        .xmm => |ax| switch (b) {
            .xmm => |bx| ax == bx,
            else => false,
        },
        .disp => |ad| switch (b) {
            .disp => |bd| ad == bd,
            else => false,
        },
    };
}

fn edgeNeedsTemp(
    arena: std.mem.Allocator,
    blocks: []const mir.Block,
    edge: mir.Edge,
    alloc: *const regalloc.Alloc,
    value_disp: []const i32,
) !bool {
    if (edge.target >= blocks.len) return error.InvalidBlock;
    const target = &blocks[edge.target];
    if (edge.args.len != target.params.len) return error.InvalidEdgeArg;

    var pending: std.ArrayList(Move) = .empty;
    for (edge.args, 0..) |arg, i| {
        const param = target.params[i];
        const src = locKeyOf(arg, alloc, value_disp) orelse return error.MissingSlot;
        const dst = locKeyOf(param, alloc, value_disp) orelse return error.MissingSlot;
        if (locKeyEql(src, dst)) continue;
        try pending.append(arena, .{
            .src = src,
            .dst = dst,
        });
    }

    while (pending.items.len > 0) {
        var ready: ?usize = null;
        for (pending.items, 0..) |move, move_index| {
            var blocked = false;
            for (pending.items) |other| {
                if (locKeyEql(other.src, move.dst)) {
                    blocked = true;
                    break;
                }
            }
            if (!blocked) {
                ready = move_index;
                break;
            }
        }
        if (ready) |move_index| {
            _ = pending.swapRemove(move_index);
            continue;
        }
        return true;
    }
    return false;
}

fn anyEdgeNeedsTemp(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    value_disp: []const i32,
) !bool {
    for (func.blocks) |block| {
        if (block.insts.len == 0) continue;
        const term = block.insts[block.insts.len - 1];
        switch (term.op) {
            .br => switch (term.extra) {
                .edge => |edge| {
                    if (try edgeNeedsTemp(arena, func.blocks, edge, alloc, value_disp)) return true;
                },
                else => {},
            },
            .brif => switch (term.extra) {
                .brif => |info| {
                    if (try edgeNeedsTemp(arena, func.blocks, info.then_edge, alloc, value_disp)) return true;
                    if (try edgeNeedsTemp(arena, func.blocks, info.else_edge, alloc, value_disp)) return true;
                },
                else => {},
            },
            else => {},
        }
    }
    return false;
}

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
        if (vreg < alloc.representative.len and alloc.representative[vreg] != vreg) continue;
        cursor = ct.alignUpU64(cursor, 8);
        value_disp[vreg] = @intCast(cursor);
        cursor += 8;
        if (cursor > ct.max_frame_size) return error.OutputTooLarge;
    }
    for (func.vregs, 0..) |_, vreg| {
        if (vreg >= alloc.representative.len) continue;
        const rep = alloc.representative[vreg];
        if (rep == vreg) continue;
        if (rep < value_disp.len) {
            value_disp[vreg] = value_disp[rep];
        }
    }

    const needs_temp = try anyEdgeNeedsTemp(arena, func, alloc, value_disp);
    const temp_len: usize = if (needs_temp) max_params else 0;
    const temp_disp = try arena.alloc(i32, temp_len);
    for (temp_disp) |*disp| {
        cursor = ct.alignUpU64(cursor, 8);
        disp.* = @intCast(cursor);
        cursor += 8;
        if (cursor > ct.max_frame_size) return error.OutputTooLarge;
    }

    var has_call = false;
    var max_align: u64 = 8;
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op == .call) has_call = true;
            if (inst.op != .alloca) continue;
            const dst = inst.dst orelse return error.MissingSlot;
            if (dst >= alloca_disp.len) return error.MissingSlot;
            const info = switch (inst.extra) {
                .alloca => |a| a,
                else => return error.Unsupported,
            };
            max_align = @max(max_align, @as(u64, info.alignment));
            cursor = ct.alignUpU64(cursor, info.alignment);
            alloca_disp[dst] = @intCast(cursor);
            cursor = std.math.add(u64, cursor, info.bytes) catch return error.OutputTooLarge;
            if (cursor > ct.max_frame_size) return error.OutputTooLarge;
        }
    }

    var callee_count: usize = 0;
    for (alloc.callee_used) |used| {
        if (used) callee_count += 1;
    }

    const need_16 = has_call or max_align > 8;
    var frame: u64 = undefined;
    if (need_16) {
        frame = ct.alignUpU64(cursor, 16);
        if ((callee_count % 2) == 0) {
            frame += 8;
        }
    } else {
        frame = ct.alignUpU64(cursor, 8);
    }
    if (frame > ct.max_frame_size) return error.OutputTooLarge;

    return .{
        .value_disp = value_disp,
        .alloca_disp = alloca_disp,
        .temp_disp = temp_disp,
        .frame_size = @intCast(frame),
    };
}
