const std = @import("std");
const mir = @import("../../mir/mod.zig");
const SpillCause = @import("alloc.zig").SpillCause;

// NOTE: what the spiller notes down for a report. Every method does nothing when none was asked for.
pub const Causes = struct {
    arena: std.mem.Allocator,
    // NOTE: the last thing that took each value out of a register.
    last: []SpillCause,
    // NOTE: that of each value given a stack slot.
    reported: ?*std.ArrayList(SpillCause),
    values: usize,

    pub fn init(arena: std.mem.Allocator, reported: ?*std.ArrayList(SpillCause), values: usize) !Causes {
        const count = if (reported == null) 0 else values;
        const last = try arena.alloc(SpillCause, count);
        @memset(last, .never_in_register);
        if (reported) |list| try list.appendNTimes(arena, .never_in_register, values);
        return .{ .arena = arena, .last = last, .reported = reported, .values = values };
    }

    pub fn wanted(self: *const Causes) bool {
        return self.reported != null;
    }

    pub fn lose(self: *Causes, value: mir.VReg, cause: SpillCause) void {
        if (value < self.last.len) self.last[value] = cause;
    }

    // NOTE: a value added for a reload or a merge stands for `of`.
    pub fn inherit(self: *Causes, of: mir.VReg) !void {
        const list = self.reported orelse return;
        try list.append(self.arena, if (of < self.last.len) self.last[of] else .never_in_register);
    }

    pub fn keep(self: *Causes, value: mir.VReg) void {
        const list = self.reported orelse return;
        if (value < self.last.len) list.items[value] = self.last[value];
    }

    pub fn restart(self: *Causes) void {
        if (self.reported) |list| list.shrinkRetainingCapacity(self.values);
    }
};
