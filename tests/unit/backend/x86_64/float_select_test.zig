const std = @import("std");
const builtin = @import("builtin");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const object = @import("../../../../src/emit/mod.zig");

const program = @embedFile("../../../fixtures/float_select/float.ig");
const harness = @embedFile("../../../fixtures/float_select/harness.c");

fn run(argv: []const []const u8) !void {
    const gpa = std.testing.allocator;
    const result = std.process.run(gpa, std.testing.io, .{ .argv = argv }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (!result.term.success()) {
        std.debug.print("{s} failed: {s}{s}\n", .{ argv[0], result.stdout, result.stderr });
        return error.TestUnexpectedResult;
    }
}

fn runWithGcc(options: object.CompileOptions) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try text.parseModule(gpa, &ctx, program);
    const bytes = try object.emitObjectBytes(gpa, module, options);
    defer gpa.free(bytes);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "float.o", .data = bytes });
    try tmp.dir.writeFile(io, .{ .sub_path = "harness.c", .data = harness });

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &path_buffer);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const root = path_buffer[0..length];
    const object_path = try std.fmt.allocPrint(arena.allocator(), "{s}/float.o", .{root});
    const harness_path = try std.fmt.allocPrint(arena.allocator(), "{s}/harness.c", .{root});
    const executable = try std.fmt.allocPrint(arena.allocator(), "{s}/float", .{root});

    try run(&.{
        "gcc", "-O1", "-no-pie", "-Wl,-z,noexecstack", harness_path, object_path, "-o", executable,
    });
    try run(&.{executable});
}

test "float selects, constants and sign operations agree with C" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag != .linux) return error.SkipZigTest;
    for ([_]u8{ 0, 1, 2, 3 }) |opt_level| {
        try runWithGcc(.{ .opt_level = opt_level });
    }
}

// NOTE: functions are not aligned when optimizing for size, which changes how sign masks are read.
test "float code optimized for size agrees with C" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag != .linux) return error.SkipZigTest;
    try runWithGcc(.{ .opt_level = 2, .optimize_size = true });
}

test "float code with vex encodings agrees with C" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag != .linux) return error.SkipZigTest;
    if (!std.Target.x86.featureSetHas(builtin.cpu.features, .avx2)) return error.SkipZigTest;
    try runWithGcc(.{ .opt_level = 2, .features = .{ .avx2 = true } });
}
