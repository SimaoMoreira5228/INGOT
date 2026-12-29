const std = @import("std");

// NOTE: jumps start short; one that turns out not to reach is marked and the function is emitted again.
pub const Reach = struct {
    far: std.ArrayList(bool) = .empty,
    next: usize = 0,

    pub const Jump = struct {
        index: usize,
        far: bool,
    };

    pub fn rewind(self: *Reach) void {
        self.next = 0;
    }

    pub fn take(self: *Reach, arena: std.mem.Allocator) !Jump {
        const index = self.next;
        self.next += 1;
        if (index == self.far.items.len) try self.far.append(arena, false);
        return .{ .index = index, .far = self.far.items[index] };
    }

    pub fn widen(self: *Reach, index: usize) void {
        self.far.items[index] = true;
    }
};
