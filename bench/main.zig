const std = @import("std");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const harness_source = @embedFile("harness.c");
const runs_per_kernel = 5;
const loss_threshold = 0.85;

const Kernel = struct {
    name: []const u8,
    source: []const u8,
    n: u64,
    expected: u64,
    opt_level: u8 = 2,
};

const kernels = [_]Kernel{
    .{
        .name = "sum",
        .source = @embedFile("kernels/sum.c"),
        .n = 20_000_000,
        .expected = 1012815857821147869,
    },
    .{
        .name = "fib",
        .source = @embedFile("kernels/fib.c"),
        .n = 33,
        .expected = 3524578,
    },
    .{
        .name = "crc32",
        .source = @embedFile("kernels/crc32.c"),
        .n = 1_000_000,
        .expected = 3467130726,
    },
    .{
        .name = "sort",
        .source = @embedFile("kernels/sort.c"),
        .n = 8192,
        .expected = 3662344287826130912,
    },
    .{
        .name = "bitmix",
        .source = @embedFile("kernels/bitmix.c"),
        .n = 10_000_000,
        .expected = 17445178151591525298,
    },
    .{
        .name = "dot",
        .source = @embedFile("kernels/dot.c"),
        .n = 5_000_000,
        .expected = 85095767552,
    },
    .{
        .name = "vecadd",
        .source = @embedFile("kernels/vecadd.c"),
        .n = 65536,
        .expected = 1441792010092566,
        .opt_level = 3,
    },
};

const ToolOutput = struct {
    ok: bool,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: ToolOutput, gpa: Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
    }
};

const Measurement = struct {
    result: u64,
    min_ns: u64,
};

const Row = struct {
    kernel: Kernel,
    ingot: Measurement,
    gcc: Measurement,
    clang: ?Measurement,
    qbe: ?Measurement,
    ratio: f64,
};

const KernelPaths = struct {
    harness_c: []const u8,
    kernel_c: []const u8,
    qbe: []const u8,
    ir: []const u8,
    object: []const u8,
    ingot_exe: []const u8,
    gcc_exe: []const u8,
    clang_exe: []const u8,
    qbe_asm: []const u8,
    qbe_exe: []const u8,

    fn init(alloc: Allocator, root: []const u8, harness_c: []const u8, name: []const u8) !KernelPaths {
        const kernel_c = try artifactPath(alloc, root, name, ".c");
        const qbe = try artifactPath(alloc, root, name, ".qbe");
        const ir = try artifactPath(alloc, root, name, ".ig");
        const object = try artifactPath(alloc, root, name, ".o");
        const ingot_exe = try artifactPath(alloc, root, name, "_ingot");
        const gcc_exe = try artifactPath(alloc, root, name, "_gcc");
        const clang_exe = try artifactPath(alloc, root, name, "_clang");
        const qbe_asm = try artifactPath(alloc, root, name, ".s");
        const qbe_exe = try artifactPath(alloc, root, name, "_qbe");

        return .{
            .harness_c = harness_c,
            .kernel_c = kernel_c,
            .qbe = qbe,
            .ir = ir,
            .object = object,
            .ingot_exe = ingot_exe,
            .gcc_exe = gcc_exe,
            .clang_exe = clang_exe,
            .qbe_asm = qbe_asm,
            .qbe_exe = qbe_exe,
        };
    }
};

pub fn main(init: std.process.Init) !void {
    run(init) catch |err| switch (err) {
        error.BenchFailed => std.process.exit(1),
        else => {
            std.debug.print("bench: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        },
    };
}

fn run(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    if (args.len < 2) {
        std.debug.print("bench: missing ingot executable path\nusage: bench <ingot-path>\n", .{});
        return error.BenchFailed;
    }
    const ingot = args[1];

    if (!try toolAvailable(gpa, io, &.{ "cproc", "-h" })) {
        std.debug.print("bench: required tool not found: cproc\n", .{});
        return error.BenchFailed;
    }
    if (!try toolAvailable(gpa, io, &.{ "gcc", "--version" })) {
        std.debug.print("bench: required tool not found: gcc\n", .{});
        return error.BenchFailed;
    }
    const have_clang = try toolAvailable(gpa, io, &.{ "clang", "--version" });
    const have_qbe = try toolAvailable(gpa, io, &.{ "qbe", "-h" });

    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const nonce_hex = std.fmt.bytesToHex(nonce, .lower);
    const temp_name = try std.fmt.allocPrint(arena, "bench-tmp-{s}", .{nonce_hex});
    const temp_rel = try std.fs.path.join(arena, &.{ ".zig-cache", temp_name });
    const temp_dir = try Io.Dir.cwd().createDirPathOpen(io, temp_rel, .{});
    defer Io.Dir.cwd().deleteTree(io, temp_rel) catch {};
    defer temp_dir.close(io);

    try temp_dir.writeFile(io, .{ .sub_path = "harness.c", .data = harness_source });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try temp_dir.realPath(io, &root_buf);
    const root = try arena.dupe(u8, root_buf[0..root_len]);
    const harness_c = try joinPath(arena, root, "harness.c");

    var rows: [kernels.len]Row = undefined;
    var row_count: usize = 0;

    for (kernels) |kernel| {
        const paths = try KernelPaths.init(arena, root, harness_c, kernel.name);
        const kernel_file = try std.fmt.allocPrint(arena, "{s}.c", .{kernel.name});
        try temp_dir.writeFile(io, .{ .sub_path = kernel_file, .data = kernel.source });

        try compileIngot(gpa, io, ingot, paths, kernel.opt_level);
        try compileGcc(gpa, io, paths, kernel.opt_level);

        var clang_measurement: ?Measurement = null;
        if (have_clang) {
            try compileClang(gpa, io, paths, kernel.opt_level);
        }

        var qbe_measurement: ?Measurement = null;
        if (have_qbe) {
            try compileQbe(gpa, io, paths);
        }

        const gcc_measurement = try measure(gpa, io, paths.gcc_exe, kernel, "gcc");
        const ingot_measurement = try measure(gpa, io, paths.ingot_exe, kernel, "ingot");
        if (ingot_measurement.result != gcc_measurement.result) {
            std.debug.print(
                "bench: {s} result mismatch: ingot {d}, gcc {d}\n",
                .{ kernel.name, ingot_measurement.result, gcc_measurement.result },
            );
            return error.BenchFailed;
        }

        if (have_clang) {
            clang_measurement = try measure(gpa, io, paths.clang_exe, kernel, "clang");
        }
        if (have_qbe) {
            qbe_measurement = try measure(gpa, io, paths.qbe_exe, kernel, "qbe");
        }

        var best_ns = gcc_measurement.min_ns;
        if (clang_measurement) |clang| {
            if (clang.result != gcc_measurement.result) {
                std.debug.print("bench: {s} result mismatch between gcc and clang\n", .{kernel.name});
                return error.BenchFailed;
            }
            best_ns = @min(best_ns, clang.min_ns);
        }
        const baseline_ns = @as(f64, @floatFromInt(best_ns));
        const ingot_ns = @as(f64, @floatFromInt(@max(ingot_measurement.min_ns, 1)));
        rows[row_count] = .{
            .kernel = kernel,
            .ingot = ingot_measurement,
            .gcc = gcc_measurement,
            .clang = clang_measurement,
            .qbe = qbe_measurement,
            .ratio = baseline_ns / ingot_ns,
        };
        row_count += 1;
    }

    try printTable(io, rows[0..row_count], have_clang, have_qbe);
}

fn toolAvailable(gpa: Allocator, io: Io, argv: []const []const u8) !bool {
    var output = runProcess(gpa, io, argv) catch |err| switch (err) {
        error.ToolNotFound => return false,
        else => return err,
    };
    output.deinit(gpa);
    return true;
}

fn runProcess(gpa: Allocator, io: Io, argv: []const []const u8) !ToolOutput {
    const result = std.process.run(gpa, io, .{ .argv = argv }) catch |err| switch (err) {
        error.FileNotFound => return error.ToolNotFound,
        else => return err,
    };

    return .{
        .ok = result.term.success(),
        .stdout = result.stdout,
        .stderr = result.stderr,
    };
}

fn runChecked(gpa: Allocator, io: Io, argv: []const []const u8, label: []const u8) !void {
    var output = try runProcess(gpa, io, argv);
    defer output.deinit(gpa);

    if (!output.ok) {
        std.debug.print("bench: {s} failed\n{s}\n", .{ label, output.stderr });
        return error.BenchFailed;
    }
}

fn joinPath(alloc: Allocator, root: []const u8, name: []const u8) ![]const u8 {
    return try std.fs.path.join(alloc, &.{ root, name });
}

fn artifactPath(alloc: Allocator, root: []const u8, stem: []const u8, suffix: []const u8) ![]const u8 {
    const file_name = try std.fmt.allocPrint(alloc, "{s}{s}", .{ stem, suffix });
    return try joinPath(alloc, root, file_name);
}

fn compileIngot(gpa: Allocator, io: Io, ingot: []const u8, paths: KernelPaths, opt_level: u8) !void {
    var opt_buf: [8]u8 = undefined;
    const opt_flag = try std.fmt.bufPrint(&opt_buf, "-O{d}", .{opt_level});
    try runChecked(gpa, io, &.{ "cproc", "-emit-qbe", "-o", paths.qbe, paths.kernel_c }, "cproc");
    try runChecked(gpa, io, &.{ ingot, "from-qbe", paths.qbe, "-o", paths.ir }, "ingot from-qbe");
    try runChecked(gpa, io, &.{ ingot, "compile", opt_flag, paths.ir, "-o", paths.object }, "ingot compile");
    try runChecked(gpa, io, &.{ "gcc", "-O2", paths.harness_c, paths.object, "-o", paths.ingot_exe }, "ingot link");
}

fn compileGcc(gpa: Allocator, io: Io, paths: KernelPaths, opt_level: u8) !void {
    var opt_buf: [8]u8 = undefined;
    const opt_flag = try std.fmt.bufPrint(&opt_buf, "-O{d}", .{opt_level});
    try runChecked(gpa, io, &.{ "gcc", opt_flag, paths.harness_c, paths.kernel_c, "-o", paths.gcc_exe }, "gcc baseline");
}

fn compileClang(gpa: Allocator, io: Io, paths: KernelPaths, opt_level: u8) !void {
    var opt_buf: [8]u8 = undefined;
    const opt_flag = try std.fmt.bufPrint(&opt_buf, "-O{d}", .{opt_level});
    try runChecked(gpa, io, &.{ "clang", opt_flag, paths.harness_c, paths.kernel_c, "-o", paths.clang_exe }, "clang baseline");
}

fn compileQbe(gpa: Allocator, io: Io, paths: KernelPaths) !void {
    try runChecked(gpa, io, &.{ "qbe", "-o", paths.qbe_asm, paths.qbe }, "qbe compile");
    try runChecked(gpa, io, &.{ "gcc", "-O2", paths.harness_c, paths.qbe_asm, "-o", paths.qbe_exe }, "qbe link");
}

fn parseHarnessOutput(stdout: []const u8) !Measurement {
    const trimmed = std.mem.trim(u8, stdout, " \t\r\n");
    var tokens = std.mem.tokenizeAny(u8, trimmed, " \t\r\n");
    const result_token = tokens.next() orelse return error.InvalidHarnessOutput;
    const time_token = tokens.next() orelse return error.InvalidHarnessOutput;
    if (tokens.next() != null) {
        return error.InvalidHarnessOutput;
    }

    const result = std.fmt.parseInt(u64, result_token, 10) catch return error.InvalidHarnessOutput;
    const elapsed_ns = std.fmt.parseInt(u64, time_token, 10) catch return error.InvalidHarnessOutput;
    return .{
        .result = result,
        .min_ns = elapsed_ns,
    };
}

fn runHarness(gpa: Allocator, io: Io, exe_path: []const u8, n: u64) !Measurement {
    var n_buf: [32]u8 = undefined;
    const n_arg = try std.fmt.bufPrint(&n_buf, "{d}", .{n});
    var output = try runProcess(gpa, io, &.{ exe_path, n_arg });
    defer output.deinit(gpa);

    if (!output.ok) {
        std.debug.print("bench: harness failed for {s}: {s}\n", .{ exe_path, output.stderr });
        return error.BenchFailed;
    }

    return parseHarnessOutput(output.stdout) catch |err| {
        std.debug.print("bench: invalid harness output for {s}: {s} ({s})\n", .{ exe_path, output.stdout, @errorName(err) });
        return error.BenchFailed;
    };
}

fn measure(gpa: Allocator, io: Io, exe_path: []const u8, kernel: Kernel, label: []const u8) !Measurement {
    var best: ?Measurement = null;
    var run_index: usize = 0;
    while (run_index < runs_per_kernel) : (run_index += 1) {
        const current = try runHarness(gpa, io, exe_path, kernel.n);
        if (current.result != kernel.expected) {
            std.debug.print(
                "bench: {s} {s} returned {d}, expected {d}\n",
                .{ kernel.name, label, current.result, kernel.expected },
            );
            return error.BenchFailed;
        }
        if (best == null or current.min_ns < best.?.min_ns) {
            best = current;
        }
    }

    return best.?;
}

fn nsToMs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

fn printTable(io: Io, rows: []const Row, have_clang: bool, have_qbe: bool) !void {
    var out_buf: [8192]u8 = undefined;
    var file_writer: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const w = &file_writer.interface;

    try w.print("{s:<8} {s:>10} {s:>20} {s:>10}", .{ "kernel", "n", "result", "ingot ms" });
    if (have_clang) {
        try w.writeAll("   clang ms");
    }
    try w.print(" {s:>10}", .{"gcc ms"});
    if (have_qbe) {
        try w.writeAll("     qbe ms");
    }
    try w.writeAll("    ratio  status\n");

    for (rows) |row| {
        try w.print("{s:<8} {d:>10} {d:>20} {d:>10.3}", .{
            row.kernel.name,
            row.kernel.n,
            row.ingot.result,
            nsToMs(row.ingot.min_ns),
        });
        if (have_clang) {
            const clang_measurement = row.clang orelse return error.InvalidBenchmarkRow;
            try w.print(" {d:>10.3}", .{nsToMs(clang_measurement.min_ns)});
        }
        try w.print(" {d:>10.3}", .{nsToMs(row.gcc.min_ns)});
        if (have_qbe) {
            const qbe_measurement = row.qbe orelse return error.InvalidBenchmarkRow;
            try w.print(" {d:>10.3}", .{nsToMs(qbe_measurement.min_ns)});
        }
        const status = if (row.ratio < loss_threshold) "loss" else "ok";
        try w.print(" {d:>8.3}  {s}\n", .{ row.ratio, status });
    }

    var log_sum: f64 = 0.0;
    var worst = rows[0];
    for (rows) |row| {
        log_sum += @log(row.ratio);
        if (row.ratio < worst.ratio) {
            worst = row;
        }
    }
    const count_f: f64 = @floatFromInt(rows.len);
    const geomean = @exp(log_sum / count_f);
    try w.print("geomean fastest C compiler/ingot: {d:.4}   worst: {s} {d:.3}\n", .{ geomean, worst.kernel.name, worst.ratio });
    try w.flush();
}
