const std = @import("std");
const sched_mod = @import("../sched/model.zig");

pub const no_disp: i32 = std.math.minInt(i32);
pub const max_frame_size: u64 = @intCast(std.math.maxInt(i32) - 16);

pub const Config = struct {
    gpr_pool: []const u8,
    leaf_gpr_pool: []const u8,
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
};
