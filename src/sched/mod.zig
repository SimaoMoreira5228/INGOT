const std = @import("std");
const mir = @import("../mir/mod.zig");
const target = @import("../mir/target.zig");
const regalloc = @import("../regalloc/mod.zig");
const frame = @import("../mir/frame/layout.zig");
const sched_model = @import("model.zig");
const sched_pre = @import("pre.zig");
const sched_post = @import("post.zig");

pub const Config = struct {
    gpr_cap: ?u16 = null,
    fpr_cap: ?u16 = null,
    vector_cap: ?u16 = null,
    pressure_slack: u16 = 0,
    clobbers: ?*const fn (*const mir.Function, mir.Inst) u32 = null,

    pub fn fromTarget(config: *const target.Config) Config {
        const fpr_count: u16 = @intCast(config.fpr_pool.len);
        return .{
            .gpr_cap = @intCast(config.gpr_pool.len),
            .fpr_cap = fpr_count,
            .vector_cap = fpr_count,
            .pressure_slack = config.sched_pressure_slack,
            .clobbers = config.clobbers,
        };
    }
};

pub fn schedulePre(
    arena: std.mem.Allocator,
    func: *mir.Function,
    model: ?*const sched_model.Model,
    config: Config,
) !bool {
    return sched_pre.schedule(arena, func, model, config);
}

pub fn schedulePost(
    arena: std.mem.Allocator,
    func: *mir.Function,
    alloc: *const regalloc.Alloc,
    frame_info: *const frame.FrameInfo,
    model: ?*const sched_model.Model,
    config: Config,
) !bool {
    return sched_post.schedule(arena, func, alloc, frame_info, model, config);
}
