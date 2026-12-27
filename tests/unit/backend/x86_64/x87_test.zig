const std = @import("std");
const builtin = @import("builtin");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const binary = @import("../../../../src/ir/binary/mod.zig");
const interp = @import("../../../../src/interp/mod.zig");
const object = @import("../../../../src/emit/mod.zig");

const program = @embedFile("../../../fixtures/x87/x87.ig");
const harness = @embedFile("../../../fixtures/x87/harness.c");

fn runCompiler(argv: []const []const u8) !void {
    const gpa = std.testing.allocator;
    const result = std.process.run(gpa, std.testing.io, .{ .argv = argv }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (!result.term.success()) {
        std.debug.print("{s} failed: {s}\n", .{ argv[0], result.stderr });
        return error.TestUnexpectedResult;
    }
}

fn runWithGcc(opt_level: u8, harness_level: []const u8) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try text.parseModule(gpa, &ctx, program);
    const bytes = try object.emitObjectBytes(gpa, module, .{ .opt_level = opt_level });
    defer gpa.free(bytes);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "x87.o", .data = bytes });
    try tmp.dir.writeFile(io, .{ .sub_path = "harness.c", .data = harness });

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &path_buffer);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const root = path_buffer[0..length];
    const object_path = try std.fmt.allocPrint(arena.allocator(), "{s}/x87.o", .{root});
    const harness_path = try std.fmt.allocPrint(arena.allocator(), "{s}/harness.c", .{root});
    const executable = try std.fmt.allocPrint(arena.allocator(), "{s}/x87", .{root});

    try runCompiler(&.{
        "gcc", harness_level, "-no-pie", "-Wl,-z,noexecstack", harness_path, object_path, "-o", executable,
    });
    try runCompiler(&.{executable});
}

test "x87 code calls and is called by gcc code" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag != .linux) return error.SkipZigTest;
    for ([_]u8{ 0, 1, 2, 3 }) |opt_level| {
        try runWithGcc(opt_level, "-O0");
        try runWithGcc(opt_level, "-O2");
    }
}

test "x87 survives the text and binary formats" {
    const gpa = std.testing.allocator;
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try text.parseModule(gpa, &ctx, program);

    const encoded = try binary.encodeModule(gpa, module);
    defer gpa.free(encoded);
    var other = try ir.Context.init(gpa);
    defer other.deinit();
    const decoded = try binary.decodeModule(gpa, &other, encoded);

    const before = try text.printModule(gpa, module);
    defer gpa.free(before);
    const after = try text.printModule(gpa, decoded);
    defer gpa.free(after);
    try std.testing.expect(std.mem.indexOf(u8, before, "x87") != null);
    try std.testing.expectEqualStrings(before, after);
}

const small =
    \\func @f(%a: x87, %b: x87) -> x87 {
    \\entry:
    \\  %s = fadd.x87 %a, %b
    \\  ret %s
    \\}
;

test "x87 is refused where it is not implemented" {
    const gpa = std.testing.allocator;
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try text.parseModule(gpa, &ctx, small);

    for ([_]object.Arch{ .aarch64, .riscv64 }) |arch| {
        const result = object.emitObjectBytesForArch(gpa, module, .{}, arch);
        try std.testing.expectError(error.LongDoubleUnsupported, result);
    }
    const func = module.findFunction("f") orelse return error.MissingFunction;
    try std.testing.expectError(error.LongDoubleUnsupported, interp.evalFunction(gpa, func, &.{}));
}

test "the verifier keeps x87 apart from the other float types" {
    const sources = [_][]const u8{
        "func @f(%a: x87, %b: f64) -> x87 {\nentry:\n  %s = fadd.x87 %a, %b\n  ret %s\n}",
        "func @f(%a: x87) -> i64 {\nentry:\n  %s = bitcast.i64 %a\n  ret %s\n}",
        "func @f(%a: x87) -> f64 {\nentry:\n  %s = bitcast.f64 %a\n  ret %s\n}",
        "func @f(%a: x87) -> i128 {\nentry:\n  %s = fptosi.i128 %a\n  ret %s\n}",
    };
    for (sources) |source| {
        const gpa = std.testing.allocator;
        var ctx = try ir.Context.init(gpa);
        defer ctx.deinit();
        const module = text.parseModule(gpa, &ctx, source) catch continue;
        const result = object.emitObjectBytes(gpa, module, .{});
        if (result) |bytes| {
            gpa.free(bytes);
            std.debug.print("accepted: {s}\n", .{source});
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}
