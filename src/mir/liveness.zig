const std = @import("std");
const mir = @import("mod.zig");

fn addLiveUse(vreg: mir.VReg, live: []bool) !void {
    if (vreg >= live.len) return error.Unsupported;
    live[vreg] = true;
}

pub fn addInstUses(inst: *const mir.Inst, live: []bool) !void {
    for (inst.operands) |operand| try addLiveUse(operand, live);
    if (inst.addr_index) |index| try addLiveUse(index, live);
    switch (inst.extra) {
        .call => |target| switch (target) {
            .indirect => |callee| try addLiveUse(callee, live),
            .symbol => {},
        },
        .edge => |edge| for (edge.args) |arg| try addLiveUse(arg, live),
        .brif => |info| {
            for (info.then_edge.args) |arg| try addLiveUse(arg, live);
            for (info.else_edge.args) |arg| try addLiveUse(arg, live);
        },
        else => {},
    }
}
