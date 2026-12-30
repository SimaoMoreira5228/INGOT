const std = @import("std");
const ir = @import("../ir/mod.zig");

pub const Action = enum {
    missed,
    applied,
};

pub const pass_vectorize_loop = "vectorize-loop";
pub const pass_vectorize_slp = "vectorize-slp";
pub const pass_inline = "inline";
pub const pass_regalloc = "regalloc";

pub const max_remarks: usize = 2048;
pub const max_per_function_pass: usize = 256;

pub const Remark = struct {
    pass: []const u8,
    action: Action,
    function: []const u8,
    subject: []const u8,
    message: []const u8,
    hint: ?[]const u8 = null,
    source_loc: ?ir.SourceLoc = null,
};

pub const codegen_report = @import("codegen_report.zig");
pub const hotspots = @import("hotspots.zig");

pub const Limit = enum { readable, unlimited };

pub const Recorder = struct {
    alloc: std.mem.Allocator,
    remarks: std.ArrayList(Remark) = .empty,
    limit: Limit = .readable,

    pub fn init(alloc: std.mem.Allocator) Recorder {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Recorder) void {
        for (self.remarks.items) |remark| {
            self.alloc.free(remark.pass);
            self.alloc.free(remark.function);
            self.alloc.free(remark.subject);
            self.alloc.free(remark.message);
            if (remark.hint) |hint| self.alloc.free(hint);
        }
        self.remarks.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn add(self: *Recorder, remark: Remark) !void {
        const message = try self.alloc.dupe(u8, remark.message);
        return self.addOwned(
            remark.pass,
            remark.action,
            remark.function,
            remark.subject,
            message,
            remark.hint,
            remark.source_loc,
        );
    }

    pub fn addMissed(
        self: *Recorder,
        pass: []const u8,
        function: []const u8,
        subject: []const u8,
        message: []const u8,
        hint: ?[]const u8,
    ) !void {
        return self.addMissedAt(pass, function, subject, message, hint, null);
    }

    pub fn addMissedAt(
        self: *Recorder,
        pass: []const u8,
        function: []const u8,
        subject: []const u8,
        message: []const u8,
        hint: ?[]const u8,
        source_loc: ?ir.SourceLoc,
    ) !void {
        const message_copy = try self.alloc.dupe(u8, message);
        return self.addOwned(pass, .missed, function, subject, message_copy, hint, source_loc);
    }

    pub fn addApplied(
        self: *Recorder,
        pass: []const u8,
        function: []const u8,
        subject: []const u8,
        message: []const u8,
        hint: ?[]const u8,
    ) !void {
        return self.addAppliedAt(pass, function, subject, message, hint, null);
    }

    pub fn addAppliedAt(
        self: *Recorder,
        pass: []const u8,
        function: []const u8,
        subject: []const u8,
        message: []const u8,
        hint: ?[]const u8,
        source_loc: ?ir.SourceLoc,
    ) !void {
        const message_copy = try self.alloc.dupe(u8, message);
        return self.addOwned(pass, .applied, function, subject, message_copy, hint, source_loc);
    }

    pub fn addMissedFmt(
        self: *Recorder,
        pass: []const u8,
        function: []const u8,
        subject: []const u8,
        comptime fmt: []const u8,
        args: anytype,
        hint: ?[]const u8,
    ) !void {
        return self.addMissedFmtAt(pass, function, subject, fmt, args, hint, null);
    }

    pub fn addMissedFmtAt(
        self: *Recorder,
        pass: []const u8,
        function: []const u8,
        subject: []const u8,
        comptime fmt: []const u8,
        args: anytype,
        hint: ?[]const u8,
        source_loc: ?ir.SourceLoc,
    ) !void {
        const message = try std.fmt.allocPrint(self.alloc, fmt, args);
        return self.addOwned(pass, .missed, function, subject, message, hint, source_loc);
    }

    pub fn addAppliedFmt(
        self: *Recorder,
        pass: []const u8,
        function: []const u8,
        subject: []const u8,
        comptime fmt: []const u8,
        args: anytype,
        hint: ?[]const u8,
    ) !void {
        return self.addAppliedFmtAt(pass, function, subject, fmt, args, hint, null);
    }

    pub fn addAppliedFmtAt(
        self: *Recorder,
        pass: []const u8,
        function: []const u8,
        subject: []const u8,
        comptime fmt: []const u8,
        args: anytype,
        hint: ?[]const u8,
        source_loc: ?ir.SourceLoc,
    ) !void {
        const message = try std.fmt.allocPrint(self.alloc, fmt, args);
        return self.addOwned(pass, .applied, function, subject, message, hint, source_loc);
    }

    fn addOwned(
        self: *Recorder,
        pass: []const u8,
        action: Action,
        function: []const u8,
        subject: []const u8,
        message: []const u8,
        hint: ?[]const u8,
        source_loc: ?ir.SourceLoc,
    ) !void {
        errdefer self.alloc.free(message);

        if (self.isDuplicate(pass, action, function, subject, message, hint)) {
            self.alloc.free(message);
            return;
        }
        const full = self.remarks.items.len >= max_remarks or self.countFor(pass, function) >= max_per_function_pass;
        if (self.limit == .readable and full) {
            self.alloc.free(message);
            return;
        }

        const pass_copy = try self.alloc.dupe(u8, pass);
        errdefer self.alloc.free(pass_copy);
        const function_copy = try self.alloc.dupe(u8, function);
        errdefer self.alloc.free(function_copy);
        const subject_copy = try self.alloc.dupe(u8, subject);
        errdefer self.alloc.free(subject_copy);
        const hint_copy = if (hint) |text| try self.alloc.dupe(u8, text) else null;
        errdefer if (hint_copy) |text| self.alloc.free(text);

        try self.remarks.append(self.alloc, .{
            .pass = pass_copy,
            .action = action,
            .function = function_copy,
            .subject = subject_copy,
            .message = message,
            .hint = hint_copy,
            .source_loc = source_loc,
        });
    }

    fn isDuplicate(
        self: *const Recorder,
        pass: []const u8,
        action: Action,
        function: []const u8,
        subject: []const u8,
        message: []const u8,
        hint: ?[]const u8,
    ) bool {
        for (self.remarks.items) |existing| {
            if (existing.action != action) continue;
            if (!std.mem.eql(u8, existing.pass, pass)) continue;
            if (!std.mem.eql(u8, existing.function, function)) continue;
            if (!std.mem.eql(u8, existing.subject, subject)) continue;
            if (!std.mem.eql(u8, existing.message, message)) continue;
            if (!optionalEql(existing.hint, hint)) continue;
            return true;
        }
        return false;
    }

    fn countFor(self: *const Recorder, pass: []const u8, function: []const u8) usize {
        var count: usize = 0;
        for (self.remarks.items) |remark| {
            if (!std.mem.eql(u8, remark.pass, pass)) continue;
            if (!std.mem.eql(u8, remark.function, function)) continue;
            count += 1;
        }
        return count;
    }
};

fn optionalEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

pub fn isValidWhyNot(kind: []const u8) bool {
    if (std.mem.eql(u8, kind, "vectorized")) return true;
    if (std.mem.eql(u8, kind, "inlined")) return true;
    if (std.mem.eql(u8, kind, "allocated")) return true;
    if (std.mem.eql(u8, kind, pass_regalloc)) return true;
    if (std.mem.eql(u8, kind, pass_vectorize_loop)) return true;
    if (std.mem.eql(u8, kind, pass_vectorize_slp)) return true;
    if (std.mem.eql(u8, kind, pass_inline)) return true;
    return false;
}

pub fn passMatchesWhyNot(pass: []const u8, kind: []const u8) bool {
    if (std.mem.eql(u8, kind, "vectorized")) {
        return std.mem.eql(u8, pass, pass_vectorize_loop) or
            std.mem.eql(u8, pass, pass_vectorize_slp);
    }
    if (std.mem.eql(u8, kind, "inlined")) {
        return std.mem.eql(u8, pass, pass_inline);
    }
    if (std.mem.eql(u8, kind, "allocated")) {
        return std.mem.eql(u8, pass, pass_regalloc);
    }
    return std.mem.eql(u8, pass, kind);
}

pub fn formatExplain(
    alloc: std.mem.Allocator,
    remarks: []const Remark,
    why_not: ?[]const u8,
    selector: ?[]const u8,
) ![]u8 {
    if (why_not) |kind| {
        if (!isValidWhyNot(kind)) return error.UnknownWhyNot;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var matched: usize = 0;
    for (remarks) |remark| {
        if (why_not) |kind| {
            if (!passMatchesWhyNot(remark.pass, kind)) continue;
        }
        if (selector) |raw_selector| {
            const trimmed = std.mem.trim(u8, raw_selector, " \t\r\n");
            if (trimmed.len > 0 and !selectorMatches(remark, trimmed)) continue;
        }
        try writeRemark(alloc, &out, remark);
        matched += 1;
    }

    if (matched == 0) {
        try out.appendSlice(alloc, "# no remarks matched\n");
    }
    return try out.toOwnedSlice(alloc);
}

fn writeRemark(alloc: std.mem.Allocator, out: *std.ArrayList(u8), remark: Remark) !void {
    if (isVectorPass(remark.pass)) {
        const verb = if (remark.action == .missed) "was not vectorized" else "was vectorized";
        try out.print(alloc, "# {s} in {s} {s}:\n", .{ remark.subject, remark.function, verb });
    } else if (std.mem.eql(u8, remark.pass, pass_inline)) {
        const verb = if (remark.action == .missed) "was not inlined" else "was inlined";
        try out.print(alloc, "# {s} {s}:\n", .{ remark.subject, verb });
    } else {
        const action = if (remark.action == .missed) "missed" else "applied";
        try out.print(alloc, "# {s} in {s} ({s}, {s}):\n", .{
            remark.subject,
            remark.function,
            remark.pass,
            action,
        });
    }

    try out.print(alloc, "#   {s}\n", .{remark.message});
    if (remark.hint) |hint| {
        if (hint.len > 0) try out.print(alloc, "#   hint: {s}\n", .{hint});
    }
}

fn isVectorPass(pass: []const u8) bool {
    return std.mem.eql(u8, pass, pass_vectorize_loop) or
        std.mem.eql(u8, pass, pass_vectorize_slp);
}

fn selectorMatches(remark: Remark, selector: []const u8) bool {
    if (std.mem.indexOf(u8, selector, "->")) |arrow| {
        const want_left = std.mem.trim(u8, selector[0..arrow], " \t");
        const want_right = std.mem.trim(u8, selector[arrow + 2 ..], " \t");
        const subject_arrow = std.mem.indexOf(u8, remark.subject, "->") orelse return false;
        const have_left = std.mem.trim(u8, remark.subject[0..subject_arrow], " \t");
        const have_right = std.mem.trim(u8, remark.subject[subject_arrow + 2 ..], " \t");
        return nameEql(have_left, want_left) and nameEql(have_right, want_right);
    }

    if (std.mem.indexOfScalar(u8, selector, ':')) |colon| {
        const want_function = std.mem.trim(u8, selector[0..colon], " \t");
        const want_subject = std.mem.trim(u8, selector[colon + 1 ..], " \t");
        if (!nameEql(remark.function, want_function)) return false;
        if (want_subject.len == 0) return true;
        return std.mem.startsWith(u8, remark.subject, want_subject);
    }

    if (selector.len > 0 and selector[0] == '@') {
        return nameEql(remark.function, selector);
    }
    return std.mem.startsWith(u8, remark.subject, selector);
}

fn nameEql(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    const a_bare = if (a.len > 0 and a[0] == '@') a[1..] else a;
    const b_bare = if (b.len > 0 and b[0] == '@') b[1..] else b;
    return std.mem.eql(u8, a_bare, b_bare);
}
