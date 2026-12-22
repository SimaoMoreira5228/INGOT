const std = @import("std");
const ir = @import("../ir/ir.zig");
const text = @import("../ir/text.zig");
const object = @import("object.zig");
const object_types = @import("object_types.zig");
const codegen = @import("../target/x86_64/codegen.zig");

const debug_source =
    \\file @0 "src/foo.c"
    \\func @work(%a: i64, %b: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i64, align 8, loc 0:10:3
    \\  store.i64 %slot, %a, align 8, loc 0:11:3
    \\  %v = load.i64 %slot, align 8, loc 0:12:3
    \\  %s = add.i64 %v, %b, loc 0:13:5
    \\  ret %s, loc 0:14:3
    \\}
    \\func @leaf(%x: i64) -> i64 {
    \\entry:
    \\  %one = const.i64 1, loc 0:20:3
    \\  %r = add.i64 %x, %one, loc 0:21:3
    \\  ret %r, loc 0:22:3
    \\}
    \\func @caller(%x: i64) -> i64 {
    \\entry:
    \\  %slot = alloca.i64, align 8, loc 0:30:3
    \\  store.i64 %slot, %x, align 8, loc 0:31:3
    \\  %v = load.i64 %slot, align 8, loc 0:32:3
    \\  %r = call.i64 @leaf(%v), loc 0:33:3
    \\  ret %r, loc 0:34:3
    \\}
    \\
;

fn toolAvailable(io: std.Io, argv: []const []const u8) !bool {
    const result = std.process.run(std.testing.allocator, io, .{ .argv = argv }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    return result.term.success();
}

fn runTool(alloc: std.mem.Allocator, io: std.Io, argv: []const []const u8) ![]u8 {
    const result = try std.process.run(alloc, io, .{ .argv = argv });
    defer alloc.free(result.stderr);
    if (!result.term.success()) {
        alloc.free(result.stdout);
        return error.TestUnexpectedResult;
    }
    return result.stdout;
}

fn sectionName(bytes: []const u8, index: usize) []const u8 {
    const shoff: usize = @intCast(std.mem.readInt(u64, bytes[40..][0..8], .little));
    const shstrndx: usize = std.mem.readInt(u16, bytes[62..][0..2], .little);
    const name_off = std.mem.readInt(u32, bytes[shoff + index * 64 ..][0..4], .little);
    const strings_off: usize = @intCast(std.mem.readInt(u64, bytes[shoff + shstrndx * 64 + 24 ..][0..8], .little));
    const start = strings_off + name_off;
    const end = std.mem.indexOfScalarPos(u8, bytes, start, 0).?;
    return bytes[start..end];
}

fn findSection(bytes: []const u8, name: []const u8) ?usize {
    const count = std.mem.readInt(u16, bytes[60..][0..2], .little);
    for (0..count) |index| {
        if (std.mem.eql(u8, sectionName(bytes, index), name)) return index;
    }
    return null;
}

test "x86-64 debug lines match emitted offsets and leave text unchanged" {
    const alloc = std.testing.allocator;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, debug_source);

    const plain = try codegen.compileModule(alloc, module, .{ .opt_level = 1 });
    defer freeCompiled(alloc, plain);
    const debug = try codegen.compileModule(alloc, module, .{ .opt_level = 1, .debug_info = true });
    defer freeCompiled(alloc, debug);

    try std.testing.expectEqualSlices(u8, plain.text, debug.text);
    try std.testing.expectEqual(@as(usize, 0), plain.debug_lines.len);
    try std.testing.expectEqual(@as(usize, 0), plain.source_files.len);
    try std.testing.expect(debug.debug_lines.len > 0);
    try std.testing.expectEqual(@as(usize, 1), debug.source_files.len);
    try std.testing.expectEqualStrings("src/foo.c", debug.source_files[0]);

    var previous: u32 = 0;
    for (debug.debug_lines, 0..) |line, index| {
        try std.testing.expect(line.file == 0);
        try std.testing.expect(line.line >= 10 and line.line <= 34);
        try std.testing.expect(line.offset < debug.text.len);
        if (index > 0) try std.testing.expect(line.offset > previous);
        previous = line.offset;
    }

    const plain_obj = try object.emitObjectBytes(alloc, module, .{ .opt_level = 1 });
    defer alloc.free(plain_obj);
    const debug_obj = try object.emitObjectBytes(alloc, module, .{ .opt_level = 1, .debug_info = true });
    defer alloc.free(debug_obj);

    try std.testing.expect(findSection(plain_obj, ".eh_frame") != null);
    try std.testing.expect(findSection(plain_obj, ".debug_line") == null);
    try std.testing.expect(findSection(debug_obj, ".eh_frame") != null);
    try std.testing.expect(findSection(debug_obj, ".rela.eh_frame") != null);
    try std.testing.expect(findSection(debug_obj, ".debug_line") != null);
    try std.testing.expect(findSection(debug_obj, ".rela.debug_line") != null);

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "debug.o", .data = debug_obj });
    const object_path = try tmp.dir.realPathFileAlloc(io, "debug.o", alloc);
    defer alloc.free(object_path);

    if (try toolAvailable(io, &.{ "readelf", "--version" })) {
        const frames = try runTool(alloc, io, &.{ "readelf", "--debug-dump=frames", object_path });
        defer alloc.free(frames);
        try std.testing.expect(std.mem.indexOf(u8, frames, "CIE") != null);
        try std.testing.expect(std.mem.indexOf(u8, frames, "FDE") != null);
        try std.testing.expect(std.mem.indexOf(u8, frames, "DW_CFA_def_cfa") != null);

        const lines = try runTool(alloc, io, &.{ "readelf", "--debug-dump=decodedline", object_path });
        defer alloc.free(lines);
        try std.testing.expect(std.mem.indexOf(u8, lines, "src/foo.c") != null);

        const relocs = try runTool(alloc, io, &.{ "readelf", "-r", object_path });
        defer alloc.free(relocs);
        try std.testing.expect(std.mem.indexOf(u8, relocs, "R_X86_64_PC32") != null);
        try std.testing.expect(std.mem.indexOf(u8, relocs, "R_X86_64_64") != null);
    }

    if (try toolAvailable(io, &.{ "llvm-dwarfdump", "--version" })) {
        const frames = try runTool(alloc, io, &.{ "llvm-dwarfdump", "--eh-frame", object_path });
        defer alloc.free(frames);
        try std.testing.expect(std.mem.indexOf(u8, frames, "CIE") != null);
        try std.testing.expect(std.mem.indexOf(u8, frames, "FDE") != null);
        try std.testing.expect(std.mem.indexOf(u8, frames, "DW_CFA_def_cfa_offset") != null);

        const lines = try runTool(alloc, io, &.{ "llvm-dwarfdump", "--debug-line", object_path });
        defer alloc.free(lines);
        try std.testing.expect(std.mem.indexOf(u8, lines, "src/foo.c") != null);
        try std.testing.expect(std.mem.indexOf(u8, lines, "version: 5") != null);
    }
}

test "x86-64 debug object links and runs" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    if (!try toolAvailable(io, &.{ "gcc", "--version" })) return;

    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, debug_source);
    const obj = try object.emitObjectBytes(alloc, module, .{ .debug_info = true });
    defer alloc.free(obj);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "case.o", .data = obj });
    const harness =
        \\long work(long a, long b);
        \\long caller(long x);
        \\int main(void) {
        \\    return work(2, 40) == 42 && caller(5) == 6 ? 0 : 1;
        \\}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "harness.c", .data = harness });
    const object_path = try tmp.dir.realPathFileAlloc(io, "case.o", alloc);
    defer alloc.free(object_path);
    const harness_path = try tmp.dir.realPathFileAlloc(io, "harness.c", alloc);
    defer alloc.free(harness_path);
    const exe_path = try std.fmt.allocPrint(alloc, "{s}.exe", .{object_path});
    defer alloc.free(exe_path);

    const link = try std.process.run(alloc, io, .{
        .argv = &.{ "gcc", "-no-pie", "-Wl,-z,noexecstack", object_path, harness_path, "-o", exe_path },
    });
    defer alloc.free(link.stdout);
    defer alloc.free(link.stderr);
    if (!link.term.success()) {
        std.debug.print("debug link failed: {s}\n", .{link.stderr});
        return error.TestUnexpectedResult;
    }

    const run = try std.process.run(alloc, io, .{ .argv = &.{exe_path} });
    defer alloc.free(run.stdout);
    defer alloc.free(run.stderr);
    try std.testing.expect(run.term.success());
}

test "aarch64 and riscv64 unwind and line sections parse with external tools" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    if (!try toolAvailable(io, &.{ "readelf", "--version" })) return;

    const cases = [_]struct {
        arch: object_types.Arch,
        reloc: []const u8,
    }{
        .{ .arch = .aarch64, .reloc = "R_AARCH64_PREL32" },
        .{ .arch = .riscv64, .reloc = "R_RISCV_32_PCREL" },
    };

    for (cases) |case| {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const module = try text.parseModule(alloc, &ctx, debug_source);
        const obj = try object.emitObjectBytesForArchFormat(
            alloc,
            module,
            .{ .debug_info = true },
            case.arch,
            .elf,
        );
        defer alloc.free(obj);

        try std.testing.expect(findSection(obj, ".eh_frame") != null);
        try std.testing.expect(findSection(obj, ".debug_line") != null);

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "case.o", .data = obj });
        const object_path = try tmp.dir.realPathFileAlloc(io, "case.o", alloc);
        defer alloc.free(object_path);

        const frames = try runTool(alloc, io, &.{ "readelf", "--debug-dump=frames", object_path });
        defer alloc.free(frames);
        try std.testing.expect(std.mem.indexOf(u8, frames, "CIE") != null);
        try std.testing.expect(std.mem.indexOf(u8, frames, "FDE") != null);
        try std.testing.expect(std.mem.indexOf(u8, frames, "DW_CFA_def_cfa_offset") != null);
        try std.testing.expect(std.mem.indexOf(u8, frames, "DW_CFA_offset") != null);

        const relocs = try runTool(alloc, io, &.{ "readelf", "-r", object_path });
        defer alloc.free(relocs);
        try std.testing.expect(std.mem.indexOf(u8, relocs, case.reloc) != null);

        const lines = try runTool(alloc, io, &.{ "readelf", "--debug-dump=decodedline", object_path });
        defer alloc.free(lines);
        try std.testing.expect(std.mem.indexOf(u8, lines, "src/foo.c") != null);

        if (try toolAvailable(io, &.{ "llvm-dwarfdump", "--version" })) {
            const llvm_frames = try runTool(alloc, io, &.{ "llvm-dwarfdump", "--eh-frame", object_path });
            defer alloc.free(llvm_frames);
            try std.testing.expect(std.mem.indexOf(u8, llvm_frames, "FDE") != null);
            const llvm_lines = try runTool(alloc, io, &.{ "llvm-dwarfdump", "--debug-line", object_path });
            defer alloc.free(llvm_lines);
            try std.testing.expect(std.mem.indexOf(u8, llvm_lines, "src/foo.c") != null);
        }
    }
}

fn freeCompiled(alloc: std.mem.Allocator, compiled: codegen.CompiledModule) void {
    alloc.free(compiled.text);
    alloc.free(compiled.functions);
    alloc.free(compiled.relocs);
    alloc.free(compiled.data);
    alloc.free(compiled.globals);
    alloc.free(compiled.traps);
    if (compiled.debug_lines.len > 0) alloc.free(compiled.debug_lines);
    if (compiled.source_files.len > 0) {
        for (compiled.source_files) |path| alloc.free(path);
        alloc.free(compiled.source_files);
    }
}
