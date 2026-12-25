const std = @import("std");
const mir = @import("mod.zig");
const target = @import("target.zig");

pub const stack_slot_size = 8;

pub const Place = union(enum) {
    gpr: usize,
    fpr: usize,
    stack: usize,
};

pub const Assigner = struct {
    int_registers: usize,
    float_registers: usize,
    float_overflow_uses_gpr: bool,
    int_used: usize = 0,
    float_used: usize = 0,
    stack_used: usize = 0,

    pub fn init(config: *const target.Config) Assigner {
        return .{
            .int_registers = config.int_arg_count,
            .float_registers = config.float_arg_count,
            .float_overflow_uses_gpr = config.float_overflow_uses_gpr,
        };
    }

    pub fn next(self: *Assigner, is_float: bool, on_stack: bool) Place {
        if (on_stack) {
            self.stack_used += 1;
            return .{ .stack = self.stack_used - 1 };
        }
        if (is_float and self.float_used < self.float_registers) {
            self.float_used += 1;
            return .{ .fpr = self.float_used - 1 };
        }
        if ((!is_float or self.float_overflow_uses_gpr) and self.int_used < self.int_registers) {
            self.int_used += 1;
            return .{ .gpr = self.int_used - 1 };
        }
        self.stack_used += 1;
        return .{ .stack = self.stack_used - 1 };
    }
};

pub fn forced(marks: []const bool, index: usize) bool {
    return index < marks.len and marks[index];
}

fn stackCount(func: *const mir.Function, vregs: []const mir.VReg, marks: []const bool, config: *const target.Config) usize {
    var assigner = Assigner.init(config);
    for (vregs, 0..) |vreg, i| {
        _ = assigner.next(func.vregs[vreg].ty.kind == .float, forced(marks, i));
    }
    return assigner.stack_used;
}

pub fn hasStackParams(func: *const mir.Function, config: *const target.Config) bool {
    return stackCount(func, func.params, func.stack_params, config) > 0;
}

// NOTE: calls find their stack arguments at the stack pointer, so this area sits at the bottom of the frame.
pub fn outgoingBytes(func: *const mir.Function, config: *const target.Config) u64 {
    var slots: usize = 0;
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .call or inst.call_cc != .c) continue;
            slots = @max(slots, stackCount(func, inst.operands, inst.stack_args, config));
        }
    }
    return std.mem.alignForward(u64, slots * stack_slot_size, 16);
}
