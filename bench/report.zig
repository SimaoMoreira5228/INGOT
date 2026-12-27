const std = @import("std");

const Writer = std.Io.Writer;

pub fn milliseconds(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

pub fn megabytes(bytes: u64) f64 {
    return @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
}

pub fn ratio(numerator: u64, denominator: u64) ?f64 {
    if (numerator == 0) return null;
    if (denominator == 0) return null;
    return @as(f64, @floatFromInt(numerator)) / @as(f64, @floatFromInt(denominator));
}

pub fn cell(writer: *Writer, value: ?f64) Writer.Error!void {
    if (value) |number| {
        try writer.print(" {d:>9.2}", .{number});
        return;
    }
    try writer.print(" {s:>9}", .{"-"});
}

pub const Geomean = struct {
    log_sum: f64 = 0,
    count: u32 = 0,

    pub fn add(self: *Geomean, value: ?f64) void {
        const number = value orelse return;
        self.log_sum += @log(number);
        self.count += 1;
    }

    pub fn get(self: Geomean) ?f64 {
        if (self.count == 0) return null;
        return @exp(self.log_sum / @as(f64, @floatFromInt(self.count)));
    }
};
