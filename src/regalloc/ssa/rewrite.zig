const std = @import("std");
const ir = @import("../../ir/mod.zig");
const mir = @import("../../mir/mod.zig");

fn renamedTo(renamed: []const mir.VReg, vreg: mir.VReg) mir.VReg {
    return if (vreg < renamed.len) renamed[vreg] else vreg;
}

fn rewriteArgs(arena: std.mem.Allocator, args: []const mir.VReg, renamed: []const mir.VReg) ![]const mir.VReg {
    for (args) |arg| {
        if (renamedTo(renamed, arg) != arg) break;
    } else return args;

    const out = try arena.alloc(mir.VReg, args.len);
    for (args, out) |arg, *new| {
        new.* = renamedTo(renamed, arg);
    }
    return out;
}

fn rewriteEdgeValue(arena: std.mem.Allocator, edge: mir.Edge, renamed: []const mir.VReg) !mir.Edge {
    return .{
        .target = edge.target,
        .args = try rewriteArgs(arena, edge.args, renamed),
    };
}

pub fn rewriteInstUses(arena: std.mem.Allocator, inst: *mir.Inst, renamed: []const mir.VReg) !void {
    inst.operands = try rewriteArgs(arena, inst.operands, renamed);
    if (inst.addr_index) |index| {
        inst.addr_index = renamedTo(renamed, index);
    }
    switch (inst.extra) {
        .call => |target| switch (target) {
            .indirect => |callee| inst.extra = .{ .call = .{ .indirect = renamedTo(renamed, callee) } },
            .symbol => {},
        },
        .edge => |edge| inst.extra = .{ .edge = try rewriteEdgeValue(arena, edge, renamed) },
        .brif => |info| inst.extra = .{ .brif = .{
            .then_edge = try rewriteEdgeValue(arena, info.then_edge, renamed),
            .else_edge = try rewriteEdgeValue(arena, info.else_edge, renamed),
        } },
        else => {},
    }
}

pub fn makeMove(
    arena: std.mem.Allocator,
    dst: mir.VReg,
    src: mir.VReg,
    ty: mir.MirType,
    source_loc: ?ir.SourceLoc,
) !mir.Inst {
    const operands = try arena.alloc(mir.VReg, 1);
    operands[0] = src;
    return .{
        .op = .mov,
        .dst = dst,
        .ty = ty,
        .operands = operands,
        .source_loc = source_loc,
    };
}
