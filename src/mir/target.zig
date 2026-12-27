const std = @import("std");
const sched_mod = @import("../sched/model.zig");
const mir = @import("mod.zig");

pub const no_disp: i32 = std.math.minInt(i32);
pub const max_frame_size: u64 = @intCast(std.math.maxInt(i32) - 16);

pub const Config = struct {
    gpr_pool: []const u8,
    leaf_gpr_pool: []const u8,
    // NOTE: the integer argument registers in order, for a value to prefer the one it arrives or leaves
    // in. Empty where the allocator gets no such hint.
    int_arg_regs: []const u8 = &.{},
    // NOTE: registers that only the SSA allocator hands out, to values that live across no instruction
    // whose `clobbers` names them.
    scratch_pool: []const u8 = &.{},
    clobbers: ?*const fn (*const mir.Function, mir.Inst) u32 = null,
    fpr_pool: []const u8,
    callee_gprs: []const u8,
    callee_fprs: []const u8 = &.{},
    gpr_caller_count: usize,
    leaf_gpr_caller_count: usize,
    fpr_caller_count: usize,
    stack_alignment: u64 = 16,
    frame_alignment: u64 = 8,
    word_size: u64 = 8,
    entry_stack_offset: u64 = 8,
    sched_model: ?*const sched_mod.Model = null,
    sched_pressure_slack: u16 = 0,
    int_arg_count: usize,
    float_arg_count: usize,
    float_overflow_uses_gpr: bool = false,

    // NOTE: for a function that keeps the last callee saved register for itself. Every target lists it last in
    // each of its pools.
    pub fn withoutLastCalleeGpr(self: Config) Config {
        var result = self;
        const reserved = self.callee_gprs[self.callee_gprs.len - 1];
        std.debug.assert(self.gpr_pool[self.gpr_pool.len - 1] == reserved);
        std.debug.assert(self.leaf_gpr_pool[self.leaf_gpr_pool.len - 1] == reserved);
        result.callee_gprs = self.callee_gprs[0 .. self.callee_gprs.len - 1];
        result.gpr_pool = self.gpr_pool[0 .. self.gpr_pool.len - 1];
        result.leaf_gpr_pool = self.leaf_gpr_pool[0 .. self.leaf_gpr_pool.len - 1];
        return result;
    }
};
