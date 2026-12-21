const std = @import("std");
const mir = @import("../../mir/mir.zig");
const encode = @import("x86_64_gen");

const LocRef = union(enum) {
    gpr: encode.Reg,
    xmm: u8,
    disp: i32,
};

const EdgeMove = struct {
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

fn locRefOf(ctx: anytype, vreg: mir.VReg) !LocRef {
    const location = try ctx.locationOf(vreg);
    return switch (location) {
        .gpr => |reg| .{ .gpr = reg },
        .xmm => |xmm| .{ .xmm = xmm },
        .slot => .{ .disp = try ctx.valueDisp(vreg) },
        .unused => return error.MissingSlot,
    };
}

fn emitLocMove(ctx: anytype, src: LocRef, dst: LocRef, ty: mir.MirType) !void {
    if (refEql(src, dst)) return;
    const is_f32 = ty.bits == 32;

    if (ty.isFloat()) {
        switch (src) {
            .xmm => |source| switch (dst) {
                .xmm => |dest| {
                    if (is_f32) {
                        try encode.encode_MOVSSrr(ctx.enc, dest, source);
                    } else {
                        try encode.encode_MOVSDrr(ctx.enc, dest, source);
                    }
                },
                .disp => |dest| {
                    if (is_f32) {
                        try encode.encode_MOVSSmr(ctx.enc, source, .{ .base = .rsp, .disp = dest });
                    } else {
                        try encode.encode_MOVSDmr(ctx.enc, source, .{ .base = .rsp, .disp = dest });
                    }
                },
                .gpr => return error.Unsupported,
            },
            .disp => |source| switch (dst) {
                .xmm => |dest| {
                    if (is_f32) {
                        try encode.encode_MOVSSrm(ctx.enc, dest, .{ .base = .rsp, .disp = source });
                    } else {
                        try encode.encode_MOVSDrm(ctx.enc, dest, .{ .base = .rsp, .disp = source });
                    }
                },
                .disp => |dest| {
                    if (is_f32) {
                        try encode.encode_MOVSSrm(ctx.enc, 0, .{ .base = .rsp, .disp = source });
                        try encode.encode_MOVSSmr(ctx.enc, 0, .{ .base = .rsp, .disp = dest });
                    } else {
                        try encode.encode_MOVSDrm(ctx.enc, 0, .{ .base = .rsp, .disp = source });
                        try encode.encode_MOVSDmr(ctx.enc, 0, .{ .base = .rsp, .disp = dest });
                    }
                },
                .gpr => return error.Unsupported,
            },
            .gpr => return error.Unsupported,
        }
        return;
    }

    switch (src) {
        .gpr => |source| switch (dst) {
            .gpr => |dest| try encode.encode_MOV64rr(ctx.enc, dest, source),
            .disp => |dest| try encode.encode_MOV64mr(ctx.enc, source, .{ .base = .rsp, .disp = dest }),
            .xmm => return error.Unsupported,
        },
        .disp => |source| switch (dst) {
            .gpr => |dest| try encode.encode_MOV64rm(ctx.enc, dest, .{ .base = .rsp, .disp = source }),
            .disp => |dest| {
                try encode.encode_MOV64rm(ctx.enc, .rax, .{ .base = .rsp, .disp = source });
                try encode.encode_MOV64mr(ctx.enc, .rax, .{ .base = .rsp, .disp = dest });
            },
            .xmm => return error.Unsupported,
        },
        .xmm => return error.Unsupported,
    }
}

pub fn edgeHasCopies(ctx: anytype, edge: mir.Edge) !bool {
    if (edge.target >= ctx.func.blocks.len) return error.InvalidBlock;
    const target = &ctx.func.blocks[edge.target];
    if (edge.args.len != target.params.len) return error.InvalidEdgeArg;
    for (edge.args, 0..) |arg, i| {
        const param = target.params[i];
        if (arg >= ctx.func.vregs.len or param >= ctx.func.vregs.len) {
            return error.InvalidEdgeArg;
        }
        const arg_ty = ctx.func.vregs[arg].ty;
        const param_ty = ctx.func.vregs[param].ty;
        if (arg_ty.isFloat() != param_ty.isFloat()) return error.InvalidEdgeArg;
        if (arg_ty.isFloat() and arg_ty.bits != param_ty.bits) return error.InvalidEdgeArg;
        const src = try locRefOf(ctx, arg);
        const dst = try locRefOf(ctx, param);
        if (!refEql(src, dst)) return true;
    }
    return false;
}

pub fn emitEdgeCopies(ctx: anytype, edge: mir.Edge) !void {
    if (edge.target >= ctx.func.blocks.len) return error.InvalidBlock;
    const target = &ctx.func.blocks[edge.target];
    if (edge.args.len != target.params.len) return error.InvalidEdgeArg;

    var pending: std.ArrayList(EdgeMove) = .empty;
    for (edge.args, 0..) |arg, i| {
        const param = target.params[i];
        if (arg >= ctx.func.vregs.len or param >= ctx.func.vregs.len) {
            return error.InvalidEdgeArg;
        }
        const arg_ty = ctx.func.vregs[arg].ty;
        const param_ty = ctx.func.vregs[param].ty;
        if (arg_ty.isFloat() != param_ty.isFloat()) return error.InvalidEdgeArg;
        if (arg_ty.isFloat() and arg_ty.bits != param_ty.bits) return error.InvalidEdgeArg;

        const src = try locRefOf(ctx, arg);
        const dst = try locRefOf(ctx, param);
        if (refEql(src, dst)) continue;
        try pending.append(ctx.arena, .{
            .src = src,
            .dst = dst,
            .ty = param_ty,
        });
    }

    var temp_used: usize = 0;
    while (pending.items.len > 0) {
        var ready: ?usize = null;
        for (pending.items, 0..) |move, move_index| {
            var blocked = false;
            for (pending.items) |other| {
                if (refEql(other.src, move.dst)) {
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
            const move = pending.swapRemove(move_index);
            try emitLocMove(ctx, move.src, move.dst, move.ty);
            continue;
        }

        if (temp_used >= ctx.frame.temp_disp.len) return error.InvalidEdgeArg;
        const move = pending.items[0];
        const temp_disp = ctx.frame.temp_disp[temp_used];
        temp_used += 1;
        try emitLocMove(ctx, move.dst, .{ .disp = temp_disp }, move.ty);
        const temp_ref = LocRef{ .disp = temp_disp };
        for (pending.items) |*item| {
            if (refEql(item.src, move.dst)) {
                item.src = temp_ref;
            }
        }
    }
}
