const std = @import("std");

const Io = std.Io;

pub const log_name = "child.log";
const timeout_exit_status = 124;

pub const Usage = struct {
    term: std.process.Child.Term,
    wall_ns: u64,
    cpu_ns: u64,
    peak_rss: u64,

    pub fn timedOut(self: Usage) bool {
        return switch (self.term) {
            .exited => |code| code == timeout_exit_status,
            else => false,
        };
    }
};

pub fn run(io: Io, dir: Io.Dir, argv: []const []const u8) !Usage {
    const log = try dir.createFile(io, log_name, .{});
    defer log.close(io);

    const start = Io.Timestamp.now(io, .awake);
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .dir = dir },
        .stdin = .ignore,
        .stdout = .{ .file = log },
        .stderr = .{ .file = log },
        .request_resource_usage_statistics = true,
    });
    const term = try child.wait(io);
    const wall = start.untilNow(io, .awake).toNanoseconds();

    const usage = child.resource_usage_statistics.rusage orelse return error.NoResourceUsage;
    const cpu_us = (usage.utime.sec + usage.stime.sec) * std.time.us_per_s + usage.utime.usec + usage.stime.usec;

    return .{
        .term = term,
        .wall_ns = @intCast(wall),
        .cpu_ns = @as(u64, @intCast(cpu_us)) * std.time.ns_per_us,
        .peak_rss = child.resource_usage_statistics.getMaxRss() orelse return error.NoResourceUsage,
    };
}

pub fn output(io: Io, dir: Io.Dir, buffer: []u8) ![]const u8 {
    return try dir.readFile(io, log_name, buffer);
}
