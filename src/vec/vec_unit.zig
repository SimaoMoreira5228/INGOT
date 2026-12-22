const std = @import("std");

pub const ElemKind = enum {
    int,
    float,
};

pub const Lane = struct {
    elem_kind: ElemKind,
    bits: u16,
};

pub const Op = struct {
    name: []const u8,
    lanes: []const Lane,
    cost: u16 = 1,
};

pub const VecUnit = struct {
    name: []const u8,
    lanes: []const Lane,
    total_widths: []const u16,
    partial: bool,
    ops: []const Op,

    pub fn hasLane(self: *const VecUnit, kind: ElemKind, bits: u16) bool {
        for (self.lanes) |lane| {
            if (lane.elem_kind == kind and lane.bits == bits) return true;
        }
        return false;
    }

    pub fn hasTotalWidth(self: *const VecUnit, bits: u16) bool {
        for (self.total_widths) |width| {
            if (width == bits) return true;
        }
        return false;
    }

    pub fn supports(self: *const VecUnit, op_name: []const u8, kind: ElemKind, bits: u16) bool {
        for (self.ops) |op| {
            if (!std.mem.eql(u8, op.name, op_name)) continue;
            for (op.lanes) |lane| {
                if (lane.elem_kind == kind and lane.bits == bits) return true;
            }
            return false;
        }
        return false;
    }

    pub fn cost(self: *const VecUnit, op_name: []const u8, kind: ElemKind, bits: u16) ?u16 {
        for (self.ops) |op| {
            if (!std.mem.eql(u8, op.name, op_name)) continue;
            for (op.lanes) |lane| {
                if (lane.elem_kind == kind and lane.bits == bits) return op.cost;
            }
            return null;
        }
        return null;
    }
};
