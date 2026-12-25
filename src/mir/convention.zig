const std = @import("std");
const mir = @import("mod.zig");
const flow = @import("flow.zig");

pub const Frame = struct {
    custom_function: bool,
    clobbers_before_tail: bool,
};

fn force(forced: []bool, vreg: mir.VReg) error{Unsupported}!void {
    if (vreg >= forced.len) return error.Unsupported;
    forced[vreg] = true;
}

fn forceOperands(forced: []bool, inst: *const mir.Inst) error{Unsupported}!void {
    for (inst.operands) |operand| {
        try force(forced, operand);
    }
    switch (inst.extra) {
        .call => |target| switch (target) {
            .indirect => |callee| try force(forced, callee),
            .symbol => {},
        },
        else => {},
    }
}

// NOTE: convention registers overlap the allocatable ones, so anything crossing such a boundary stays in its slot.
pub fn forceSlots(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    frame: Frame,
    forced: []bool,
) !void {
    if (frame.custom_function) {
        for (func.params) |param| {
            try force(forced, param);
        }
    }

    const flows = try flow.computeFlows(arena, func, .{});
    var live = try flow.LiveSet.init(arena, func.vregs.len);
    for (func.blocks, flows) |block, block_flow| {
        try live.reset(block_flow.live_out);

        var index = block.insts.len;
        while (index > 0) {
            index -= 1;
            const inst = &block.insts[index];
            const custom_call = inst.op == .call and inst.call_cc.hasRegisterAssignment();
            if (custom_call) {
                for (live.items.items) |vreg| {
                    forced[vreg] = true;
                }
            }
            if (custom_call or (inst.tail and frame.clobbers_before_tail)) {
                try forceOperands(forced, inst);
            }
            if (inst.op == .ret and frame.custom_function) {
                try forceOperands(forced, inst);
            }
            if (inst.dst) |dst| {
                if (dst >= func.vregs.len) return error.Unsupported;
                live.remove(dst);
            }
            try flow.visitUses(inst.*, .{}, &live);
        }
    }
}
