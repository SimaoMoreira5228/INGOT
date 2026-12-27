const std = @import("std");
const kernel_table = @import("kernels.zig");
const process = @import("process.zig");
const report = @import("report.zig");
const toolchain_module = @import("toolchain.zig");

const Io = std.Io;
const Writer = std.Io.Writer;
const Kernel = kernel_table.Kernel;
const Compiler = toolchain_module.Compiler;
const Compiled = toolchain_module.Compiled;
const Status = toolchain_module.Status;
const Toolchain = toolchain_module.Toolchain;
const compilers = toolchain_module.compilers;

const runs_per_kernel = 7;
const compile_repeats = 5;
const loss_threshold = 0.85;

const Row = struct {
    status: Status = .missing,
    compiled: Compiled = .{},
    run_ns: u64 = 0,
    spread: f64 = 0,
};

const Rows = [compilers.len]Row;

const Metric = enum {
    speed,
    total_time,
    backend_time,
    peak_rss,
    text_size,
};

const metrics = std.enums.values(Metric);

pub fn run(io: Io, dir: Io.Dir, toolchain: Toolchain, writer: *Writer, only: ?[]const u8) !void {
    var rows: [kernel_table.kernels.len]Rows = undefined;
    var selected: [kernel_table.kernels.len]bool = @splat(false);
    var failures: u32 = 0;

    try writer.print(
        "{s:<10} {s:<3} {s:<6} {s:<14} {s:>9} {s:>8} {s:>9} {s:>9} {s:>9} {s:>9} {s:>9} {s:>9}\n",
        .{ "kernel", "opt", "cc", "status", "run ms", "spread%", "front ms", "back ms", "total ms", "cpu ms", "rss MB", "text B" },
    );
    for (kernel_table.kernels, 0..) |kernel, index| {
        if (only) |name| {
            if (!std.mem.eql(u8, name, kernel.name)) continue;
        }
        selected[index] = true;
        try dir.writeFile(io, .{ .sub_path = "kernel.c", .data = kernel.source });

        for (compilers) |compiler| {
            const row = try measure(io, dir, toolchain, kernel, compiler);
            rows[index][@backingInt(compiler)] = row;
            if (row.status != .ok and row.status != .missing) {
                failures += 1;
            }
            try printRow(writer, kernel, compiler, row);
            try writer.flush();
        }
    }

    try printRatios(writer, &rows, &selected);
    try writer.print("failures: {d}\n", .{failures});
    try writer.flush();

    if (failures != 0) return error.BenchFailed;
}

fn measure(io: Io, dir: Io.Dir, toolchain: Toolchain, kernel: Kernel, compiler: Compiler) !Row {
    const compiled = try toolchain.compile(io, dir, compiler, "kernel.c", kernel.opt_level, .{
        .repeats = compile_repeats,
        .guarded = false,
    });
    var row: Row = .{ .status = compiled.status, .compiled = compiled };
    if (compiled.status != .ok) return row;

    row.status = try toolchain.link(io, dir, compiler);
    if (row.status != .ok) return row;

    var n_buffer: [24]u8 = undefined;
    const n = try std.fmt.bufPrint(&n_buffer, "{d}", .{kernel.n});
    var fastest: u64 = std.math.maxInt(u64);
    var slowest: u64 = 0;
    var index: u32 = 0;
    while (index < runs_per_kernel) : (index += 1) {
        const usage = try process.run(io, dir, &.{ toolchain_module.executableName(compiler), n });
        if (!usage.term.success()) {
            row.status = .crashed;
            return row;
        }

        var buffer: [128]u8 = undefined;
        var tokens = std.mem.tokenizeAny(u8, try process.output(io, dir, &buffer), " \n");
        const result = try std.fmt.parseInt(u64, tokens.next() orelse return error.InvalidHarnessOutput, 10);
        const elapsed = try std.fmt.parseInt(u64, tokens.next() orelse return error.InvalidHarnessOutput, 10);
        if (result != kernel.expected) {
            std.debug.print("bench: {s} returned {d}, expected {d}\n", .{ kernel.name, result, kernel.expected });
            row.status = .wrong_result;
            return row;
        }
        fastest = @min(fastest, elapsed);
        slowest = @max(slowest, elapsed);
    }

    row.run_ns = fastest;
    row.spread = 100.0 * ((report.ratio(slowest, fastest) orelse 1.0) - 1.0);
    return row;
}

fn printRow(writer: *Writer, kernel: Kernel, compiler: Compiler, row: Row) Writer.Error!void {
    try writer.print("{s:<10} O{d:<2} {s:<6} {s:<14}", .{ kernel.name, kernel.opt_level, @tagName(compiler), @tagName(row.status) });
    if (row.status != .ok) {
        try writer.writeAll("\n");
        return;
    }

    const compiled = row.compiled;
    try writer.print(" {d:>9.2} {d:>8.1} {d:>9.2} {d:>9.2} {d:>9.2} {d:>9.2} {d:>9.1} {d:>9}\n", .{
        report.milliseconds(row.run_ns),
        row.spread,
        report.milliseconds(compiled.frontend.wall_ns),
        report.milliseconds(compiled.backend.wall_ns),
        report.milliseconds(compiled.total.wall_ns),
        report.milliseconds(compiled.total.cpu_ns),
        report.megabytes(compiled.total.peak_rss),
        compiled.text_size,
    });
}

fn compare(metric: Metric, rows: Rows, other: Compiler) ?f64 {
    const ingot = rows[@backingInt(Compiler.ingot)];
    const baseline = rows[@backingInt(other)];
    if (ingot.status != .ok) return null;
    if (baseline.status != .ok) return null;

    return switch (metric) {
        .speed => report.ratio(baseline.run_ns, ingot.run_ns),
        .total_time => report.ratio(ingot.compiled.total.cpu_ns, baseline.compiled.total.cpu_ns),
        .backend_time => report.ratio(ingot.compiled.backend.cpu_ns, baseline.compiled.backend.cpu_ns),
        .peak_rss => report.ratio(ingot.compiled.total.peak_rss, baseline.compiled.total.peak_rss),
        .text_size => report.ratio(ingot.compiled.text_size, baseline.compiled.text_size),
    };
}

fn printRatios(writer: *Writer, rows: []const Rows, selected: []const bool) Writer.Error!void {
    try writer.writeAll("\nspeed: other/ingot, higher is better. time (cpu), rss, text: ingot/other, lower is better.\n");
    try writer.print("{s:<10}", .{"kernel"});
    for (metrics) |metric| {
        try writer.print(" {s:>19}", .{@tagName(metric)});
    }
    try writer.writeAll("\n");
    try writer.print("{s:<10}", .{""});
    for (metrics) |_| {
        try writer.print(" {s:>9} {s:>9}", .{ "gcc", "clang" });
    }
    try writer.writeAll("\n");

    var means: [metrics.len][2]report.Geomean = @splat(@splat(.{}));
    for (rows, selected, 0..) |row, include, index| {
        if (!include) continue;
        try writer.print("{s:<10}", .{kernel_table.kernels[index].name});
        var loss = false;
        for (metrics, 0..) |metric, column| {
            for ([_]Compiler{ .gcc, .clang }, 0..) |other, side| {
                const value = compare(metric, row, other);
                means[column][side].add(value);
                try report.cell(writer, value);
                if (metric == .speed and value != null and value.? < loss_threshold) {
                    loss = true;
                }
            }
        }
        if (row[@backingInt(Compiler.ingot)].status != .ok) {
            try writer.writeAll("  FAILED");
        } else if (loss) {
            try writer.writeAll("  loss");
        }
        try writer.writeAll("\n");
    }

    try writer.print("{s:<10}", .{"geomean"});
    for (means) |column| {
        for (column) |mean| {
            try report.cell(writer, mean.get());
        }
    }
    try writer.writeAll("\n");
    try writer.print("{s:<10}", .{"rows"});
    for (means) |column| {
        for (column) |mean| {
            try writer.print(" {d:>9}", .{mean.count});
        }
    }
    try writer.writeAll("\n");
}
