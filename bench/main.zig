const std = @import("std");
const process = @import("process.zig");
const runtime = @import("runtime.zig");
const scaling = @import("scaling.zig");
const toolchain_module = @import("toolchain.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Toolchain = toolchain_module.Toolchain;
const Frontend = toolchain_module.Frontend;

const harness_source = @embedFile("harness.c");

const usage =
    \\usage: bench <ingot> [--crucible <path> | --cproc <path>] [--scaling] [--only <row>] [--work <dir>] [--avx2]
    \\
;

const Options = struct {
    ingot: []const u8,
    frontend: ?Frontend = null,
    work: []const u8 = ".zig-cache",
    only: ?[]const u8 = null,
    scaling: bool = false,
    avx2: bool = false,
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
    const arena = init.arena.allocator();
    const options = try parseOptions(try init.minimal.args.toSlice(arena));
    const search_path = init.environ_map.get("PATH") orelse "";

    const frontend = try resolveFrontend(arena, io, search_path, options.frontend);
    const toolchain: Toolchain = .{
        .ingot = try absolutePath(arena, io, options.ingot),
        .frontend = frontend,
        .avx2 = options.avx2,
        .gcc = try findTool(arena, io, search_path, "gcc") orelse return missing("gcc"),
        .clang = try findTool(arena, io, search_path, "clang"),
    };

    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const work_path = try std.fmt.allocPrint(arena, "{s}/bench-tmp-{s}", .{ options.work, std.fmt.bytesToHex(nonce, .lower) });
    const dir = try Io.Dir.cwd().createDirPathOpen(io, work_path, .{});
    defer Io.Dir.cwd().deleteTree(io, work_path) catch {};
    defer dir.close(io);

    try dir.writeFile(io, .{ .sub_path = "harness.c", .data = harness_source });
    const harness = try process.run(io, dir, &.{ toolchain.gcc, "-O2", "-c", "harness.c", "-o", toolchain_module.harness_object });
    if (!harness.term.success()) return error.HarnessFailed;

    var buffer: [4096]u8 = undefined;
    var file_writer: Io.File.Writer = .initStreaming(.stdout(), io, &buffer);
    const writer = &file_writer.interface;
    switch (frontend) {
        .crucible => |path| try writer.print("ingot: {s} compile --no-hardening, frontend: {s} --emit-ir\n", .{ toolchain.ingot, path }),
        .cproc => |path| try writer.print("ingot: {s} compile --no-hardening, frontend: {s} -emit-qbe, from-qbe\n", .{ toolchain.ingot, path }),
    }
    try writer.print("gcc: {s}, clang: {s}\n", .{ toolchain.gcc, toolchain.clang orelse "not found" });
    try writer.writeAll("best of repeated runs; other load on the machine makes timings noisy.\n\n");
    try writer.flush();

    if (options.scaling) {
        try scaling.run(io, dir, toolchain, writer, options.only);
        return;
    }
    try runtime.run(io, dir, toolchain, writer, options.only);
}

fn parseOptions(args: []const []const u8) !Options {
    if (args.len < 2) return invalidUsage();

    var options: Options = .{ .ingot = args[1] };
    var index: usize = 2;
    while (index < args.len) : (index += 1) {
        const argument = args[index];
        if (std.mem.eql(u8, argument, "--scaling")) {
            options.scaling = true;
            continue;
        }
        if (std.mem.eql(u8, argument, "--avx2")) {
            options.avx2 = true;
            continue;
        }

        index += 1;
        if (index >= args.len) return invalidUsage();
        const value = args[index];
        if (std.mem.eql(u8, argument, "--crucible")) {
            options.frontend = .{ .crucible = value };
        } else if (std.mem.eql(u8, argument, "--cproc")) {
            options.frontend = .{ .cproc = value };
        } else if (std.mem.eql(u8, argument, "--only")) {
            options.only = value;
        } else if (std.mem.eql(u8, argument, "--work")) {
            options.work = value;
        } else {
            return invalidUsage();
        }
    }

    return options;
}

fn invalidUsage() error{BenchFailed} {
    std.debug.print(usage, .{});
    return error.BenchFailed;
}

fn missing(name: []const u8) error{BenchFailed} {
    std.debug.print("bench: required tool not found: {s}\n", .{name});
    return error.BenchFailed;
}

fn resolveFrontend(arena: Allocator, io: Io, search_path: []const u8, requested: ?Frontend) !Frontend {
    if (requested) |frontend| {
        return switch (frontend) {
            .crucible => |path| .{ .crucible = try absolutePath(arena, io, path) },
            .cproc => |path| .{ .cproc = try absolutePath(arena, io, path) },
        };
    }

    if (try findTool(arena, io, search_path, "crucible")) |path| return .{ .crucible = path };
    if (try findTool(arena, io, search_path, "cproc")) |path| return .{ .cproc = path };
    return missing("crucible or cproc");
}

// NOTE: compiler caches are skipped, since a cache hit would be timed as a compilation.
fn findTool(arena: Allocator, io: Io, search_path: []const u8, name: []const u8) !?[]const u8 {
    var directories = std.mem.tokenizeScalar(u8, search_path, ':');
    while (directories.next()) |directory| {
        if (std.mem.indexOf(u8, directory, "ccache") != null) continue;
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const candidate = std.fmt.bufPrint(&buffer, "{s}/{s}", .{ directory, name }) catch continue;
        Io.Dir.cwd().access(io, candidate, .{}) catch continue;
        return try arena.dupe(u8, candidate);
    }

    return null;
}

// NOTE: children run inside the work directory, so relative tool paths would not resolve.
fn absolutePath(arena: Allocator, io: Io, path: []const u8) ![]const u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const length = try Io.Dir.cwd().realPathFile(io, path, &buffer);
    return try arena.dupe(u8, buffer[0..length]);
}
