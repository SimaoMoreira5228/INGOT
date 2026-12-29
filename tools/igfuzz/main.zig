const std = @import("std");
const generator = @import("generator.zig");
const reducer = @import("reduce.zig");
const cross = @import("cross.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const Options = struct {
    ingot: []const u8,
    iterations: u32 = 20,
    seed: u64 = 1,
    opt: ?u8 = null,
    verbose: bool = false,
    keep: bool = false,
    target: ?cross.Target = null,
    features: ?[]const u8 = null,
    jobs: ?u32 = null,
};

const CommandResult = struct {
    success: bool,
    stdout: []u8,
    stderr: []u8,
    compile_failed: bool = false,

    fn deinit(self: CommandResult, alloc: Allocator) void {
        alloc.free(self.stdout);
        alloc.free(self.stderr);
    }
};

const RunContext = struct {
    gpa: Allocator,
    io: Io,
    ingot: []const u8,
    temp_dir: Io.Dir,
    case_path: []const u8,
    object_path: []const u8,
    compile_failed: bool = false,
    opt_level: u8 = 0,
    defined_mismatch: bool = false,
    cross_target: ?cross.Cross = null,
    features: ?[]const u8 = null,
};

// NOTE: a reduction that reads uninitialized memory makes the interpreter result poison.
const defined_result = "mismatch: interp poison=false";

pub fn main(init: std.process.Init) !void {
    run(init) catch |err| {
        if (err != error.FuzzMismatch) {
            std.debug.print("igfuzz: {s}\n", .{@errorName(err)});
        }
        std.process.exit(1);
    };
}

fn usage() void {
    std.debug.print(
        \\usage: igfuzz --ingot <path> [--iterations N] [--seed S] [--opt O0..O3] [--verbose] [--keep] [--jobs N] [--target aarch64|riscv64] [--features=avx2]
        \\
    , .{});
}

fn parseOptLevel(arg: []const u8) ?u8 {
    var text = arg;
    if (text.len > 0 and text[0] == '-') {
        text = text[1..];
    }
    if (text.len != 2) return null;
    if (text[0] != 'O' and text[0] != 'o') return null;
    if (text[1] < '0' or text[1] > '3') return null;
    return text[1] - '0';
}

fn parseOptions(args: []const []const u8) !Options {
    var options = Options{ .ingot = "" };
    var have_ingot = false;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--ingot")) {
            index += 1;
            if (index >= args.len) return error.MissingIngotPath;
            options.ingot = args[index];
            have_ingot = true;
        } else if (std.mem.eql(u8, arg, "--target")) {
            index += 1;
            if (index >= args.len) return error.MissingTarget;
            options.target = std.meta.stringToEnum(cross.Target, args[index]) orelse return error.UnknownTarget;
        } else if (std.mem.eql(u8, arg, "--iterations")) {
            index += 1;
            if (index >= args.len) return error.MissingIterations;
            options.iterations = try std.fmt.parseInt(u32, args[index], 10);
        } else if (std.mem.eql(u8, arg, "--seed")) {
            index += 1;
            if (index >= args.len) return error.MissingSeed;
            options.seed = try std.fmt.parseInt(u64, args[index], 10);
        } else if (std.mem.eql(u8, arg, "--jobs")) {
            index += 1;
            if (index >= args.len) return error.MissingJobs;
            options.jobs = try std.fmt.parseInt(u32, args[index], 10);
        } else if (std.mem.eql(u8, arg, "--opt")) {
            index += 1;
            if (index >= args.len) return error.MissingOptLevel;
            options.opt = parseOptLevel(args[index]) orelse return error.InvalidOptLevel;
        } else if (std.mem.startsWith(u8, arg, "--features=")) {
            options.features = arg;
        } else if (std.mem.eql(u8, arg, "--verbose")) {
            options.verbose = true;
        } else if (std.mem.eql(u8, arg, "--keep")) {
            options.keep = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            usage();
            return error.HelpRequested;
        } else {
            return error.UnknownOption;
        }
    }
    if (!have_ingot or options.ingot.len == 0) return error.MissingIngotPath;
    if (options.features != null and options.target != null) return error.UnsupportedTargetFeature;
    return options;
}

fn writeOutput(io: Io, bytes: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var writer: Io.File.Writer = .init(.stdout(), io, &buffer);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

fn printSummary(io: Io, iterations: u32, base_seed: u64) !void {
    var buffer: [512]u8 = undefined;
    var writer: Io.File.Writer = .init(.stdout(), io, &buffer);
    if (iterations == 0) {
        try writer.interface.writeAll("igfuzz: 0 iterations passed\n");
    } else {
        const last_seed = base_seed +% @as(u64, iterations - 1);
        try writer.interface.print(
            "igfuzz: {d} iterations passed (seeds {d}..{d})\n",
            .{ iterations, base_seed, last_seed },
        );
    }
    try writer.interface.flush();
}

fn runDiffCommand(ctx: *RunContext, level: u8) !CommandResult {
    if (ctx.cross_target) |target| {
        const text = try ctx.temp_dir.readFileAlloc(ctx.io, "case.ig", ctx.gpa, .limited(1 << 24));
        defer ctx.gpa.free(text);
        const outcome = try target.diff(text, level);
        return .{ .success = outcome.success, .stdout = outcome.stdout, .stderr = outcome.stderr };
    }
    var opt_buffer: [8]u8 = undefined;
    const opt_flag = try std.fmt.bufPrint(&opt_buffer, "-O{d}", .{level});
    var compile_argv: std.ArrayList([]const u8) = .empty;
    defer compile_argv.deinit(ctx.gpa);
    try compile_argv.appendSlice(ctx.gpa, &.{ ctx.ingot, "compile", "-g", opt_flag, ctx.case_path, "-o", ctx.object_path });
    var diff_argv: std.ArrayList([]const u8) = .empty;
    defer diff_argv.deinit(ctx.gpa);
    try diff_argv.appendSlice(ctx.gpa, &.{ ctx.ingot, "diff", opt_flag, ctx.case_path });
    if (ctx.features) |flag| {
        try compile_argv.append(ctx.gpa, flag);
        try diff_argv.append(ctx.gpa, flag);
    }

    // NOTE: `diff` compiles without debug info, which takes other paths through the optimizer.
    const compiled = try std.process.run(ctx.gpa, ctx.io, .{ .argv = compile_argv.items });
    if (!compiled.term.success()) {
        return .{ .success = false, .stdout = compiled.stdout, .stderr = compiled.stderr, .compile_failed = true };
    }
    ctx.gpa.free(compiled.stdout);
    ctx.gpa.free(compiled.stderr);

    const result = try std.process.run(ctx.gpa, ctx.io, .{ .argv = diff_argv.items });
    return .{
        .success = result.term.success(),
        .stdout = result.stdout,
        .stderr = result.stderr,
    };
}

fn runDiffAtLevel(ctx: *RunContext, text: []const u8, level: u8) !CommandResult {
    try ctx.temp_dir.writeFile(ctx.io, .{ .sub_path = "case.ig", .data = text });
    return runDiffCommand(ctx, level);
}

fn verifyText(ctx: *RunContext, text: []const u8) !bool {
    try ctx.temp_dir.writeFile(ctx.io, .{ .sub_path = "case.ig", .data = text });
    const result = try std.process.run(ctx.gpa, ctx.io, .{
        .argv = &.{ ctx.ingot, "verify", ctx.case_path },
    });
    defer ctx.gpa.free(result.stdout);
    defer ctx.gpa.free(result.stderr);
    return result.term.success();
}

fn stillFails(alloc: Allocator, text: []const u8, ctx: *RunContext) anyerror!bool {
    _ = alloc;
    if (!try verifyText(ctx, text)) return false;
    const result = try runDiffCommand(ctx, ctx.opt_level);
    defer result.deinit(ctx.gpa);
    // NOTE: a reduction must not trade a compiler crash for a module `diff` rejects.
    if (ctx.compile_failed) return result.compile_failed;
    if (ctx.defined_mismatch) return std.mem.indexOf(u8, result.stderr, defined_result) != null;
    return !result.success;
}

fn failSeed(
    alloc: Allocator,
    ctx: *RunContext,
    options: Options,
    seed: u64,
    level: u8,
    text: []const u8,
    result: CommandResult,
    root_path: []const u8,
) !void {
    std.debug.print(
        "igfuzz: seed {d} failed at -O{d} (exit failure)\n{s}",
        .{ seed, level, result.stderr },
    );
    ctx.opt_level = level;
    ctx.compile_failed = result.compile_failed;
    ctx.defined_mismatch = std.mem.indexOf(u8, result.stderr, defined_result) != null;
    try ctx.temp_dir.writeFile(ctx.io, .{ .sub_path = "original.ig", .data = text });
    const reduced = try reducer.reduce(alloc, text, ctx, stillFails);
    try ctx.temp_dir.writeFile(ctx.io, .{ .sub_path = "reduced.ig", .data = reduced });
    std.debug.print("igfuzz: reduced {d} bytes to {d} bytes\n", .{ text.len, reduced.len });
    if (options.keep) {
        std.debug.print("igfuzz: kept files in {s}\n", .{root_path});
    }
    try writeOutput(ctx.io, reduced);
    return error.FuzzMismatch;
}

fn run(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const options = parseOptions(args[1..]) catch |err| switch (err) {
        error.HelpRequested => return,
        else => {
            std.debug.print("igfuzz: {s}\n", .{@errorName(err)});
            usage();
            return error.InvalidArguments;
        },
    };

    var shared = Shared{ .gpa = gpa, .io = io, .options = options };
    const jobs = @min(options.jobs orelse @as(u32, @intCast(std.Thread.getCpuCount() catch 1)), options.iterations);
    const threads = try arena.alloc(std.Thread, jobs -| 1);
    var spawned: usize = 0;
    for (threads) |*thread| {
        thread.* = std.Thread.spawn(.{}, work, .{&shared}) catch break;
        spawned += 1;
    }
    work(&shared);
    for (threads[0..spawned]) |thread| thread.join();

    if (shared.failure) |failure| return failure;
    try printSummary(io, options.iterations, options.seed);
}

const Shared = struct {
    gpa: Allocator,
    io: Io,
    options: Options,
    next: std.atomic.Value(u32) = .init(0),
    // NOTE: set by the first worker to fail, which alone reports and reduces.
    failed: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,
};

fn work(shared: *Shared) void {
    fuzz(shared) catch |err| {
        if (err != error.FuzzMismatch and shared.failed.swap(true, .acq_rel)) return;
        shared.failure = err;
    };
}

fn fuzz(shared: *Shared) !void {
    const gpa = shared.gpa;
    const io = shared.io;
    const options = shared.options;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const nonce_hex = std.fmt.bytesToHex(nonce, .lower);
    const temp_name = try std.fmt.allocPrint(arena, "igfuzz-tmp-{s}", .{nonce_hex});
    const temp_rel = try std.fs.path.join(arena, &.{ ".zig-cache", temp_name });
    const temp_dir = try Io.Dir.cwd().createDirPathOpen(io, temp_rel, .{});
    defer if (!options.keep) Io.Dir.cwd().deleteTree(io, temp_rel) catch {};
    defer temp_dir.close(io);

    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try temp_dir.realPath(io, &root_buffer);
    const root_path = try arena.dupe(u8, root_buffer[0..root_len]);
    const case_path = try std.fs.path.join(arena, &.{ root_path, "case.ig" });

    var ctx = RunContext{
        .gpa = gpa,
        .io = io,
        .ingot = options.ingot,
        .temp_dir = temp_dir,
        .case_path = case_path,
        .object_path = try std.fs.path.join(arena, &.{ root_path, "case.o" }),
        .features = options.features,
    };

    if (options.target) |target| {
        ctx.cross_target = .{
            .gpa = gpa,
            .io = io,
            .dir = temp_dir,
            .root = root_path,
            .ingot = options.ingot,
            .target = target,
        };
        try ctx.cross_target.?.setUp();
    }

    var levels: [4]u8 = .{ 0, 1, 2, 3 };
    var level_count: usize = levels.len;
    if (options.opt) |level| {
        levels[0] = level;
        level_count = 1;
    }

    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    while (!shared.failed.load(.acquire)) {
        const iteration = shared.next.fetchAdd(1, .monotonic);
        if (iteration >= options.iterations) break;
        _ = scratch.reset(.retain_capacity);
        const seed = options.seed +% @as(u64, iteration);
        const text = try generator.generate(scratch.allocator(), seed, .{
            .win64 = options.target == null,
        });
        for (levels[0..level_count]) |level| {
            const result = try runDiffAtLevel(&ctx, text, level);
            defer result.deinit(gpa);
            if (result.success) continue;
            if (shared.failed.swap(true, .acq_rel)) return;
            try failSeed(scratch.allocator(), &ctx, options, seed, level, text, result, root_path);
        }
        if (options.verbose) {
            std.debug.print("igfuzz: seed {d} passed\n", .{seed});
        }
    }

    if (options.keep) {
        std.debug.print("igfuzz: kept files in {s}\n", .{root_path});
    }
}
