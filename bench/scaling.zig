const std = @import("std");
const process = @import("process.zig");
const report = @import("report.zig");
const sources = @import("scaling_sources.zig");
const toolchain_module = @import("toolchain.zig");

const Io = std.Io;
const Writer = std.Io.Writer;
const Compiler = toolchain_module.Compiler;
const Compiled = toolchain_module.Compiled;
const Toolchain = toolchain_module.Toolchain;
const compilers = toolchain_module.compilers;

const scales = [_]u32{ 1, 2, 4, 8 };
const run_argument = "5";
const limits: toolchain_module.Limits = .{ .repeats = 3, .guarded = true };
const trivial_source = "#include <stdint.h>\n\nuint64_t bench_kernel(uint64_t n) {\n    return n;\n}\n";

const Points = [scales.len][compilers.len]Compiled;

const Quantity = enum {
    frontend_time,
    backend_time,
    total_time,
    peak_rss,
    backend_rss,
    text_size,
};

pub fn run(io: Io, dir: Io.Dir, toolchain: Toolchain, writer: *Writer, only: ?[]const u8) !void {
    var floor: [compilers.len]Compiled = undefined;
    try dir.writeFile(io, .{ .sub_path = "scale.c", .data = trivial_source });
    for (compilers) |compiler| {
        floor[@backingInt(compiler)] = try toolchain.compile(io, dir, compiler, "scale.c", 2, limits);
    }

    var failures: u32 = 0;
    for (sources.shapes) |shape| {
        if (only) |name| {
            if (!std.mem.eql(u8, name, shape.name)) continue;
        }
        failures += try runShape(io, dir, toolchain, writer, shape, &floor);
    }

    try writer.print("failures: {d}\n", .{failures});
    try writer.flush();

    if (failures != 0) return error.BenchFailed;
}

fn runShape(
    io: Io,
    dir: Io.Dir,
    toolchain: Toolchain,
    writer: *Writer,
    shape: sources.Shape,
    floor: []const Compiled,
) !u32 {
    var points: Points = @splat(@splat(.{ .status = .missing }));
    var failures: u32 = 0;

    try writer.print("\n{s} (1x = {d}), -O2\n", .{ shape.name, shape.base });
    try writer.print(
        "{s:<5} {s:<6} {s:<14} {s:>10} {s:>10} {s:>10} {s:>9} {s:>11} {s:>9}\n",
        .{ "size", "cc", "status", "front ms", "back ms", "total ms", "rss MB", "back rss MB", "text B" },
    );
    for (scales, 0..) |scale, index| {
        try writeSource(io, dir, shape, scale);

        var expected: ?u64 = null;
        for ([_]Compiler{ .gcc, .clang, .ingot }) |compiler| {
            const column = @backingInt(compiler);
            var compiled: Compiled = .{ .status = .missing };
            const previous_failed = index > 0 and points[index - 1][column].status != .ok;
            if (!previous_failed) {
                compiled = try toolchain.compile(io, dir, compiler, "scale.c", 2, limits);
                if (compiled.status == .ok) {
                    compiled.status = try verify(io, dir, toolchain, compiler, &expected);
                }
                if (compiled.status != .ok and compiled.status != .missing) {
                    failures += 1;
                }
            }
            points[index][column] = compiled;

            try printPoint(writer, scale, compiler, compiled, previous_failed);
            try writer.flush();
        }
    }

    try printExponents(writer, &points, floor);
    try writer.flush();
    return failures;
}

fn writeSource(io: Io, dir: Io.Dir, shape: sources.Shape, scale: u32) !void {
    const file = try dir.createFile(io, "scale.c", .{});
    defer file.close(io);

    var buffer: [4096]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    try shape.emit(&file_writer.interface, shape.base * scale);
    try file_writer.interface.flush();
}

fn verify(
    io: Io,
    dir: Io.Dir,
    toolchain: Toolchain,
    compiler: Compiler,
    expected: *?u64,
) !toolchain_module.Status {
    const linked = try toolchain.link(io, dir, compiler);
    if (linked != .ok) return linked;

    const usage = try process.run(io, dir, &.{ toolchain_module.executableName(compiler), run_argument });
    if (!usage.term.success()) return .crashed;

    var buffer: [128]u8 = undefined;
    var tokens = std.mem.tokenizeAny(u8, try process.output(io, dir, &buffer), " \n");
    const result = try std.fmt.parseInt(u64, tokens.next() orelse return error.InvalidHarnessOutput, 10);
    if (expected.*) |value| {
        if (value != result) return .wrong_result;
    }
    expected.* = result;
    return .ok;
}

fn printPoint(writer: *Writer, scale: u32, compiler: Compiler, compiled: Compiled, skipped: bool) Writer.Error!void {
    const status = if (skipped) "skipped" else @tagName(compiled.status);
    try writer.print("{d:>4}x {s:<6} {s:<14}", .{ scale, @tagName(compiler), status });
    if (compiled.status != .ok) {
        try writer.writeAll("\n");
        return;
    }

    try writer.print(" {d:>10.1} {d:>10.1} {d:>10.1} {d:>9.1} {d:>11.1} {d:>9}\n", .{
        report.milliseconds(compiled.frontend.cpu_ns),
        report.milliseconds(compiled.backend.cpu_ns),
        report.milliseconds(compiled.total.cpu_ns),
        report.megabytes(compiled.total.peak_rss),
        report.megabytes(compiled.backend.peak_rss),
        compiled.text_size,
    });
}

fn quantityOf(quantity: Quantity, compiled: Compiled) u64 {
    return switch (quantity) {
        .frontend_time => compiled.frontend.cpu_ns,
        .backend_time => compiled.backend.cpu_ns,
        .total_time => compiled.total.cpu_ns,
        .peak_rss => compiled.total.peak_rss,
        .backend_rss => compiled.backend.peak_rss,
        .text_size => compiled.text_size,
    };
}

fn excess(quantity: Quantity, compiled: Compiled, floor: Compiled) ?f64 {
    if (compiled.status != .ok) return null;
    const value: f64 = @floatFromInt(quantityOf(quantity, compiled));
    const base: f64 = @floatFromInt(quantityOf(quantity, floor));
    if (value <= base * 1.1) return null;
    return value - base;
}

const Exponent = struct {
    fit: ?f64,
    last: ?f64,
};

fn exponent(points: *const Points, column: usize, quantity: Quantity, floor: Compiled) Exponent {
    var count: f64 = 0;
    var sum_x: f64 = 0;
    var sum_y: f64 = 0;
    var sum_xx: f64 = 0;
    var sum_xy: f64 = 0;
    var previous: ?f64 = null;
    var last: ?f64 = null;
    for (scales, 0..) |scale, index| {
        const value = excess(quantity, points[index][column], floor);
        last = null;
        if (value != null and previous != null) {
            last = @log2(value.? / previous.?);
        }
        previous = value;

        const y = @log(value orelse continue);
        const x = @log(@as(f64, @floatFromInt(scale)));
        count += 1;
        sum_x += x;
        sum_y += y;
        sum_xx += x * x;
        sum_xy += x * y;
    }

    if (count < 2) return .{ .fit = null, .last = last };

    const fit = (count * sum_xy - sum_x * sum_y) / (count * sum_xx - sum_x * sum_x);
    return .{ .fit = fit, .last = last };
}

fn printExponents(writer: *Writer, points: *const Points, floor: []const Compiled) Writer.Error!void {
    try writer.writeAll("exponent: least squares fit over the sizes, then 4x to 8x\n");
    try writer.print("{s:<14}", .{"quantity"});
    for (compilers) |compiler| {
        try writer.print(" {s:>19}", .{@tagName(compiler)});
    }
    try writer.writeAll("\n");

    for (std.enums.values(Quantity)) |quantity| {
        try writer.print("{s:<14}", .{@tagName(quantity)});
        for (compilers) |compiler| {
            const column = @backingInt(compiler);
            const value = exponent(points, column, quantity, floor[column]);
            try report.cell(writer, value.fit);
            try report.cell(writer, value.last);
        }
        try writer.writeAll("\n");
    }
}
