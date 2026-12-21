const std = @import("std");

pub const EmitError = error{
    OutOfMemory,
    InvalidField,
};

pub const Out = struct {
    alloc: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,

    pub fn print(self: *Out, comptime fmt: []const u8, args: anytype) EmitError!void {
        try self.buf.print(self.alloc, fmt, args);
    }

    pub fn finish(self: *Out) EmitError![]const u8 {
        return self.buf.toOwnedSlice(self.alloc);
    }
};
