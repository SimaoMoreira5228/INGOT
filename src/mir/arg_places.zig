const std = @import("std");
const mir = @import("mod.zig");
const ir = @import("../ir/mod.zig");
const target = @import("target.zig");

pub const stack_slot_size = 8;
// NOTE: Windows x64 reserves a slot for each register argument below the ones passed in memory.
pub const shadow_slots = 4;

pub const Place = union(enum) {
    gpr: usize,
    fpr: usize,
    stack: usize,
    result_register,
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

    pub fn next(self: *Assigner, floating: bool, mark: ir.ArgPlace) Place {
        const is_float = floating and mark != .integer;
        if (mark == .result_register) return .result_register;
        if (mark == .stack) {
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

    // NOTE: a vector takes one vector register, or two slots of the stack aligned to 16 bytes.
    pub fn nextVector(self: *Assigner) Place {
        if (self.float_used < self.float_registers) {
            self.float_used += 1;
            return .{ .fpr = self.float_used - 1 };
        }
        self.stack_used = std.mem.alignForward(usize, self.stack_used, 2) + 2;
        return .{ .stack = self.stack_used - 2 };
    }

    // NOTE: System V passes `x87` values in memory, in two slots aligned to 16 bytes.
    pub fn nextX87(self: *Assigner) Place {
        self.stack_used = std.mem.alignForward(usize, self.stack_used, 2) + 2;
        return .{ .stack = self.stack_used - 2 };
    }

    pub fn nextFor(self: *Assigner, kind: mir.TypeKind, mark: ir.ArgPlace) Place {
        if (kind == .vector) return self.nextVector();
        if (kind == .x87) return self.nextX87();
        return self.next(kind == .float, mark);
    }
};

pub fn markOf(marks: []const ir.ArgPlace, index: usize) ir.ArgPlace {
    return if (index < marks.len) marks[index] else .assigned;
}

fn stackCount(func: *const mir.Function, vregs: []const mir.VReg, marks: []const ir.ArgPlace, config: *const target.Config) usize {
    var assigner = Assigner.init(config);
    for (vregs, 0..) |vreg, i| {
        _ = assigner.nextFor(func.vregs[vreg].ty.kind, markOf(marks, i));
    }
    return assigner.stack_used;
}

pub fn hasStackParams(func: *const mir.Function, config: *const target.Config) bool {
    return stackCount(func, func.params, func.param_places, config) > 0;
}

// NOTE: calls find their stack arguments at the stack pointer, so this area sits at the bottom of the frame.
pub fn outgoingBytes(func: *const mir.Function, config: *const target.Config) u64 {
    var slots: usize = 0;
    for (func.blocks) |block| {
        for (block.insts) |inst| {
            if (inst.op != .call) continue;
            switch (inst.call_cc) {
                .c => slots = @max(slots, stackCount(func, inst.operands, inst.arg_places, config)),
                .win64 => slots = @max(slots, @max(shadow_slots, inst.operands.len)),
                else => {},
            }
        }
    }
    return std.mem.alignForward(u64, slots * stack_slot_size, 16);
}
