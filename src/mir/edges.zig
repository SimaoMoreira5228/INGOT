const std = @import("std");
const mir = @import("mod.zig");
const regalloc = @import("../regalloc/mod.zig");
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

pub const JumpThreading = struct {
    order: []const u32,
    targets: []const u32,
};

pub fn threadEmptyBlocks(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    alloc: *const regalloc.Alloc,
    value_disp: []const i32,
    order: []u32,
    keep: ?u32,
) !JumpThreading {
    const next = try arena.alloc(u32, func.blocks.len);
    for (func.blocks, next, 0..) |block, *slot, index| {
        slot.* = @intCast(index);

        const is_prologue = keep != null and keep.? == index;
        if (index == func.entry or is_prologue) continue;
        if (block.insts.len != 1) continue;

        const term = block.insts[0];
        if (term.op != .br or term.extra != .edge) continue;
        if (try edgeHasCopies(func, alloc, value_disp, term.extra.edge)) continue;
        slot.* = term.extra.edge.target;
    }

    const targets = try arena.alloc(u32, func.blocks.len);
    for (targets, 0..) |*target_block, index| {
        var current: u32 = @intCast(index);
        var steps: usize = 0;
        while (next[current] != current and steps < func.blocks.len) : (steps += 1) {
            current = next[current];
        }

        // NOTE: a cycle of empty blocks is an infinite loop and has to keep its jumps.
        const cyclic = next[current] != current;
        target_block.* = if (cyclic) @intCast(index) else current;
    }

    var length: usize = 0;
    for (order) |block_index| {
        if (targets[block_index] != block_index) continue;
        order[length] = block_index;
        length += 1;
    }

    return .{
        .order = order[0..length],
        .targets = targets,
    };
}

pub const BranchSide = struct {
    edge: mir.Edge,
    label: u32,
    has_copies: bool,
};

pub const BranchShape = struct {
    taken: BranchSide,
    other: BranchSide,
    inverted: bool,
};

pub fn shapeBranch(then_side: BranchSide, else_side: BranchSide, fallthrough: ?u32) BranchShape {
    const then_is_next = fallthrough != null and fallthrough.? == then_side.label;
    const else_is_next = fallthrough != null and fallthrough.? == else_side.label;

    var take_else = else_is_next;
    if (then_side.has_copies != else_side.has_copies) {
        take_else = then_side.has_copies;
    } else if (!then_side.has_copies) {
        take_else = then_is_next;
    }

    if (take_else) {
        return .{ .taken = else_side, .other = then_side, .inverted = true };
    }
    return .{ .taken = then_side, .other = else_side, .inverted = false };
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
