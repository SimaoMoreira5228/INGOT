const std = @import("std");
const ir = @import("../ir/ir.zig");
const object_types = @import("object_types.zig");

pub const DebugLine = object_types.DebugLine;

pub const Recorder = struct {
    gpa: std.mem.Allocator,
    lines: ?*std.ArrayList(DebugLine) = null,

    pub fn record(self: Recorder, offset: usize, loc: ?ir.SourceLoc) !void {
        const list = self.lines orelse return;
        const source = loc orelse return;
        if (offset > std.math.maxInt(u32)) return error.OutputTooLarge;
        const line_offset: u32 = @intCast(offset);
        if (list.items.len > 0) {
            const last = &list.items[list.items.len - 1];
            if (last.offset == line_offset) {
                last.* = .{
                    .offset = line_offset,
                    .file = source.file,
                    .line = source.line,
                    .column = source.column,
                };
                return;
            }
        }
        try list.append(self.gpa, .{
            .offset = line_offset,
            .file = source.file,
            .line = source.line,
            .column = source.column,
        });
    }
};

pub fn copySourceFiles(gpa: std.mem.Allocator, module: *ir.Module) ![]const []const u8 {
    if (module.source_files.items.len == 0) return &.{};
    const out = try gpa.alloc([]const u8, module.source_files.items.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |path| gpa.free(path);
        gpa.free(out);
    }
    for (module.source_files.items) |path| {
        out[built] = try gpa.dupe(u8, path);
        built += 1;
    }
    return out;
}

pub fn freeSourceFiles(gpa: std.mem.Allocator, files: []const []const u8) void {
    if (files.len == 0) return;
    for (files) |path| gpa.free(path);
    gpa.free(files);
}
