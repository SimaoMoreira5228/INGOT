const std = @import("std");
const mir = @import("mir.zig");
const regalloc = @import("../regalloc/regalloc.zig");
const target = @import("target.zig");

pub const LocRef = union(enum) {
    gpr: u8,
    fpr: u8,
    disp: i32,
};

pub const Move = struct {
    src: LocRef,
    dst: LocRef,
    ty: mir.MirType,
};

fn refEql(a: LocRef, b: LocRef) bool {
    return switch (a) {
        .gpr => |ar| switch (b) {
            .gpr => |br| ar == br,
            else => false,
        },
        .fpr => |ax| switch (b) {
            .fpr => |bx| ax == bx,
            else => false,
        },
        .disp => |ad| switch (b) {
            .disp => |bd| ad == bd,
            else => false,
        },
    };
}

fn locRefOf(
    alloc: *const regalloc.Alloc,
    value_disp: []const i32,
    vreg: mir.VReg,
) !LocRef {
    if (vreg >= alloc.locations.len) return error.MissingSlot;
    return switch (alloc.locations[vreg]) {
        .gpr => |reg| .{ .gpr = reg },
        .fpr => |fpr| .{ .fpr = fpr },
        .slot => blk: {
            if (vreg >= value_disp.len) return error.MissingSlot;
            const disp = value_disp[vreg];
            if (disp == target.no_disp) return error.MissingSlot;
            break :blk .{ .disp = disp };
        },
        .unused => return error.MissingSlot,
    };
}

fn checkedEdgeTarget(func: *const mir.Function, edge: mir.Edge) !*const mir.Block {
    if (edge.target >= func.blocks.len) return error.InvalidBlock;
    const target_block = &func.blocks[edge.target];
    if (edge.args.len != target_block.params.len) return error.InvalidEdgeArg;
    return target_block;
}

fn edgeParamType(func: *const mir.Function, arg: mir.VReg, param: mir.VReg) !mir.MirType {
    if (arg >= func.vregs.len or param >= func.vregs.len) return error.InvalidEdgeArg;
    const arg_ty = func.vregs[arg].ty;
    const param_ty = func.vregs[param].ty;
    if (arg_ty.isVector() or param_ty.isVector()) {
        if (!arg_ty.eql(param_ty)) return error.InvalidEdgeArg;
        return param_ty;
    }
    if (arg_ty.isFloat() != param_ty.isFloat()) return error.InvalidEdgeArg;
    if (arg_ty.isFloat() and arg_ty.bits != param_ty.bits) return error.InvalidEdgeArg;
    return param_ty;
}

fn appendEdgeMoves(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    value_disp: []const i32,
    edge: mir.Edge,
    pending: *std.ArrayList(Move),
) !void {
    const target_block = try checkedEdgeTarget(func, edge);
    for (edge.args, 0..) |arg, i| {
        const param = target_block.params[i];
        const param_ty = try edgeParamType(func, arg, param);
        const src = try locRefOf(alloc, value_disp, arg);
        const dst = try locRefOf(alloc, value_disp, param);
        if (refEql(src, dst)) continue;
        try pending.append(arena, .{
            .src = src,
            .dst = dst,
            .ty = param_ty,
        });
    }
}

fn findReady(pending: []const Move) ?usize {
    for (pending, 0..) |move, move_index| {
        var blocked = false;
        for (pending) |other| {
            if (refEql(other.src, move.dst)) {
                blocked = true;
                break;
            }
        }
        if (!blocked) return move_index;
    }
    return null;
}

pub fn edgeHasCopies(
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    value_disp: []const i32,
    edge: mir.Edge,
) !bool {
    const target_block = try checkedEdgeTarget(func, edge);
    for (edge.args, 0..) |arg, i| {
        const param = target_block.params[i];
        _ = try edgeParamType(func, arg, param);
        const src = try locRefOf(alloc, value_disp, arg);
        const dst = try locRefOf(alloc, value_disp, param);
        if (!refEql(src, dst)) return true;
    }
    return false;
}

pub fn plan(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    value_disp: []const i32,
    temp_disp: []const i32,
    edge: mir.Edge,
) ![]Move {
    var pending: std.ArrayList(Move) = .empty;
    try appendEdgeMoves(arena, func, alloc, value_disp, edge, &pending);

    var moves: std.ArrayList(Move) = .empty;
    var temp_used: usize = 0;
    while (pending.items.len > 0) {
        if (findReady(pending.items)) |move_index| {
            const move = pending.swapRemove(move_index);
            try moves.append(arena, move);
            continue;
        }

        if (temp_used >= temp_disp.len) return error.InvalidEdgeArg;
        const move = pending.items[0];
        const temp_ref = LocRef{ .disp = temp_disp[temp_used] };
        temp_used += 1;
        try moves.append(arena, .{
            .src = move.dst,
            .dst = temp_ref,
            .ty = move.ty,
        });
        for (pending.items) |*item| {
            if (refEql(item.src, move.dst)) {
                item.src = temp_ref;
            }
        }
    }

    return moves.toOwnedSlice(arena);
}

pub fn edgeNeedsTemp(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    value_disp: []const i32,
    edge: mir.Edge,
) !bool {
    var pending: std.ArrayList(Move) = .empty;
    try appendEdgeMoves(arena, func, alloc, value_disp, edge, &pending);
    while (pending.items.len > 0) {
        const ready = findReady(pending.items) orelse return true;
        _ = pending.swapRemove(ready);
    }
    return false;
}

pub fn anyEdgeNeedsTemp(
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
                    if (try edgeNeedsTemp(arena, func, alloc, value_disp, edge)) return true;
                },
                else => {},
            },
            .brif => switch (term.extra) {
                .brif => |info| {
                    if (try edgeNeedsTemp(arena, func, alloc, value_disp, info.then_edge)) return true;
                    if (try edgeNeedsTemp(arena, func, alloc, value_disp, info.else_edge)) return true;
                },
                else => {},
            },
            else => {},
        }
    }
    return false;
}
