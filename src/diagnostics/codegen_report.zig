const std = @import("std");
const remarks = @import("mod.zig");

pub const Kind = enum {
    reload,
    slot_read,
    slot_write,
    edge_reload,
    edge_store,
    edge_slot_move,
    register_copy,
    extension,
    call,
};

const Site = struct {
    offset: usize,
    kind: Kind,
    detail: []const u8,
    count: usize,
};

// NOTE: what code generation emitted and why, one tab-separated record per line, for `explain --codegen`.
// `F` names a function and its size, each `S` after it a site at an offset into that function, and `R` a
// remark of an optimization pass.
pub const Report = struct {
    gpa: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    pending: std.ArrayList(Site) = .empty,
    recorder: remarks.Recorder,

    pub fn init(gpa: std.mem.Allocator) Report {
        return .{ .gpa = gpa, .recorder = .{ .alloc = gpa, .limit = .unlimited } };
    }

    pub fn deinit(self: *Report) void {
        self.text.deinit(self.gpa);
        self.pending.deinit(self.gpa);
        self.recorder.deinit();
        self.* = undefined;
    }

    // NOTE: `detail` has to live until the function is finished.
    pub fn add(self: *Report, offset: usize, kind: Kind, detail: []const u8, count: usize) !void {
        if (count == 0) return;
        try self.pending.append(self.gpa, .{ .offset = offset, .kind = kind, .detail = detail, .count = count });
    }

    // NOTE: drops the sites of code that is about to be emitted again.
    pub fn restart(self: *Report) void {
        self.pending.clearRetainingCapacity();
    }

    pub fn finish(self: *Report, function: []const u8, size: usize) !void {
        try self.text.print(self.gpa, "F\t{s}\t{d}\n", .{ function, size });
        for (self.pending.items) |site| {
            try self.text.print(self.gpa, "S\t{d}\t{t}\t{s}\t{d}\n", .{ site.offset, site.kind, site.detail, site.count });
        }
        self.restart();
    }

    pub fn serialize(self: *Report) ![]const u8 {
        for (self.recorder.remarks.items) |remark| {
            try self.text.print(self.gpa, "R\t{s}\t{s}\t{t}\t{s}\t{s}\n", .{
                std.mem.trimStart(u8, remark.function, "@"),
                remark.pass,
                remark.action,
                remark.subject,
                remark.message,
            });
        }
        return self.text.items;
    }
};
