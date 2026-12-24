const std = @import("std");
const ir = @import("../ir/mod.zig");
const vec_unit = @import("vec_unit");

pub fn scalarLane(ty: *const ir.Type) ?vec_unit.Lane {
    if (ty.isVector()) return null;
    if (ty.isInt()) {
        if (ty.bits == 0 or ty.bits > std.math.maxInt(u16)) return null;
        return .{ .elem_kind = .int, .bits = ty.bits };
    }
    if (ty.kind == .float) {
        if (ty.bits == 0 or ty.bits > std.math.maxInt(u16)) return null;
        return .{ .elem_kind = .float, .bits = ty.bits };
    }
    return null;
}

pub fn vectorLane(ty: *const ir.Type) ?vec_unit.Lane {
    if (!ty.isVector() or ty.scalable or ty.lanes == 0) return null;
    const elem = ty.elem orelse return null;
    return scalarLane(elem);
}

pub fn typeSupported(unit: *const vec_unit.VecUnit, ty: *const ir.Type) bool {
    const lane = vectorLane(ty) orelse return false;
    if (!unit.hasLane(lane.elem_kind, lane.bits)) return false;
    const total = @as(u64, lane.bits) * @as(u64, ty.lanes);
    if (total == 0 or total > std.math.maxInt(u16)) return false;
    return unit.hasTotalWidth(@intCast(total));
}

pub fn opName(op: ir.Op) ?[]const u8 {
    return switch (op) {
        .add => "add",
        .sub => "sub",
        .mul => "mul",
        .udiv, .udiv_safe => "udiv",
        .sdiv, .sdiv_safe => "sdiv",
        .urem, .urem_safe => "urem",
        .srem, .srem_safe => "srem",
        .and_ => "and",
        .or_ => "or",
        .xor => "xor",
        .shl => "shl",
        .lshr => "lshr",
        .ashr => "ashr",
        .fadd => "fadd",
        .fsub => "fsub",
        .fmul => "fmul",
        .fdiv => "fdiv",
        .fneg => "fneg",
        .fabs => "fabs",
        .icmp => "icmp",
        .fcmp => "fcmp",
        .select => "select",
        .splat => "splat",
        .extract => "extract",
        .insert => "insert",
        .shuffle => "shuffle",
        .load => "load",
        .store => "store",
        .freeze => "freeze",
        .sitofp => "sitofp",
        .uitofp => "uitofp",
        .fptosi => "fptosi",
        .fptoui => "fptoui",
        .fpext => "fpext",
        .fptrunc => "fptrunc",
        else => null,
    };
}

pub fn opSupported(unit: *const vec_unit.VecUnit, op: ir.Op, ty: *const ir.Type) bool {
    if (!typeSupported(unit, ty)) return false;
    const lane = vectorLane(ty) orelse return false;
    const name = opName(op) orelse return false;
    return unit.supports(name, lane.elem_kind, lane.bits);
}

pub fn opCost(unit: *const vec_unit.VecUnit, op: ir.Op, ty: *const ir.Type) ?u16 {
    if (!typeSupported(unit, ty)) return null;
    const lane = vectorLane(ty) orelse return null;
    const name = opName(op) orelse return null;
    return unit.cost(name, lane.elem_kind, lane.bits);
}
