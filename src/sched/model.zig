const std = @import("std");
const mir = @import("../mir/mir.zig");

pub const Unit = enum {
    alu,
    mem,
    mul,
    div,
    fp,
    branch,
    call,
    other,
};

pub const InstSchedule = struct {
    unit: Unit = .alu,
    latency: u16 = 1,
};

pub const CpuOverride = struct {
    op: mir.Op,
    ty_kind: ?mir.TypeKind = null,
    unit: ?Unit = null,
    latency: ?u16 = null,
};

pub const CpuModel = struct {
    name: []const u8 = "generic",
    overrides: []const CpuOverride = &.{},
};

pub const Model = struct {
    lookup: *const fn (*const mir.Inst) InstSchedule,
    cpu: CpuModel = .{},
    fallback_latency: u16 = 1,

    pub fn schedule(self: *const Model, inst: *const mir.Inst) InstSchedule {
        var result = self.lookup(inst);
        if (result.latency == 0) {
            result.latency = self.fallback_latency;
        }
        for (self.cpu.overrides) |entry| {
            if (entry.op != inst.op) {
                continue;
            }
            if (entry.ty_kind) |kind| {
                if (inst.ty.kind != kind) {
                    continue;
                }
            }
            if (entry.unit) |unit| {
                result.unit = unit;
            }
            if (entry.latency) |latency| {
                result.latency = latency;
            }
            break;
        }
        return result;
    }
};

pub fn unitFromName(name: []const u8) Unit {
    if (std.mem.eql(u8, name, "mem")) {
        return .mem;
    }
    if (std.mem.eql(u8, name, "mul")) {
        return .mul;
    }
    if (std.mem.eql(u8, name, "div")) {
        return .div;
    }
    if (std.mem.eql(u8, name, "fpu")) {
        return .fp;
    }
    if (std.mem.eql(u8, name, "control")) {
        return .branch;
    }
    if (std.mem.eql(u8, name, "call")) {
        return .call;
    }
    if (std.mem.eql(u8, name, "alu") or std.mem.eql(u8, name, "agu")) {
        return .alu;
    }
    return .other;
}
