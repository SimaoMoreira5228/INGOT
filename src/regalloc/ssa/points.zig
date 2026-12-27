const std = @import("std");
const mir = @import("../../mir/mod.zig");
const mir_flow = @import("../../mir/flow.zig");

// NOTE: a block holds `start`, a use and a definition point for each instruction, then `end`.
pub const Points = struct {
    starts: []u32,
    // NOTE: valid only for the block last passed to `scan`.
    last: []u32,

    pub fn init(arena: std.mem.Allocator, func: *const mir.Function, order: []const u32) !Points {
        const starts = try arena.alloc(u32, func.blocks.len);
        var cursor: u32 = 0;
        for (order) |block| {
            starts[block] = cursor;
            cursor += @intCast(2 * func.blocks[block].insts.len + 2);
        }

        const last = try arena.alloc(u32, func.vregs.len);
        @memset(last, 0);

        return .{ .starts = starts, .last = last };
    }

    pub fn usePos(self: *const Points, block: u32, index: usize) u32 {
        return self.starts[block] + 1 + 2 * @as(u32, @intCast(index));
    }

    pub fn defPos(self: *const Points, block: u32, index: usize) u32 {
        return self.usePos(block, index) + 1;
    }

    pub fn endPos(self: *const Points, func: *const mir.Function, block: u32) u32 {
        return self.usePos(block, func.blocks[block].insts.len);
    }

    pub fn scan(self: *Points, func: *const mir.Function, block: u32, live_out: []const mir.VReg) void {
        var sink = LastSink{ .last = self.last, .pos = self.usePos(block, 0) };
        for (func.blocks[block].insts) |inst| {
            mir_flow.visitUses(inst, .{}, &sink) catch |err| switch (err) {};
            sink.pos += 2;
        }

        const end = self.endPos(func, block);
        for (live_out) |vreg| {
            self.last[vreg] = end;
        }
    }

    pub fn dies(self: *const Points, vreg: mir.VReg, block: u32, index: usize) bool {
        return self.last[vreg] == self.usePos(block, index);
    }

    pub fn usedAfter(self: *const Points, func: *const mir.Function, vreg: mir.VReg, block: u32, pos: u32) bool {
        return self.last[vreg] > pos and self.last[vreg] <= self.endPos(func, block);
    }
};

const LastSink = struct {
    last: []u32,
    pos: u32,

    pub fn use(self: *LastSink, vreg: mir.VReg) error{}!void {
        if (vreg < self.last.len) self.last[vreg] = self.pos;
    }
};
