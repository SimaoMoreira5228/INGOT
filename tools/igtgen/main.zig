const std = @import("std");
const ast = @import("ast.zig");
const parser = @import("parser.zig");
const analyze = @import("analyze.zig");
const emit = @import("emit.zig");

pub fn main(init: std.process.Init) !void {
    run(init) catch |err| {
        std.debug.print("igtgen: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn usage() void {
    std.debug.print(
        \\usage: igtgen --zig <out.zig> <spec.igt>
        \\       igtgen --check <spec.igt>
        \\
    , .{});
}

const Options = struct {
    output: ?[]const u8 = null,
    check: bool = false,
    input: []const u8,
};

fn parseOptions(args: []const []const u8) !Options {
    if (args.len == 0) return error.InvalidArguments;
    if (std.mem.eql(u8, args[0], "--zig")) {
        if (args.len != 3) return error.InvalidArguments;
        return .{ .output = args[1], .input = args[2] };
    }
    if (std.mem.eql(u8, args[0], "--check")) {
        if (args.len != 2) return error.InvalidArguments;
        return .{ .check = true, .input = args[1] };
    }
    return error.InvalidArguments;
}

fn writeOutput(io: std.Io, path: []const u8, data: []const u8) !void {
    if (std.fs.path.isAbsolute(path)) {
        const file = try std.Io.Dir.createFileAbsolute(io, path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, data);
        return;
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn run(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    if (args.len < 2) {
        usage();
        return error.InvalidArguments;
    }
    const options = parseOptions(args[1..]) catch |err| {
        usage();
        return err;
    };
    const source = std.Io.Dir.cwd().readFileAlloc(init.io, options.input, alloc, .limited(1 << 24)) catch |err| {
        std.debug.print("igtgen: cannot read {s}: {s}\n", .{ options.input, @errorName(err) });
        return err;
    };
    const spec = parser.parseSpec(alloc, source) catch |err| {
        std.debug.print("igtgen: parse error in {s}: {s}\n", .{ options.input, @errorName(err) });
        return err;
    };
    const program = analyze.analyze(alloc, &spec) catch |err| {
        std.debug.print("igtgen: analysis error in {s}: {s}\n", .{ options.input, @errorName(err) });
        return err;
    };
    if (options.check) {
        std.debug.print("igtgen: checked {s}: {d} instructions, {d} patterns\n", .{ spec.target_name, spec.insts.len, program.patterns.len });
        return;
    }
    const generated = try emit.generate(alloc, &program);
    try writeOutput(init.io, options.output.?, generated);
}

pub const ParserForTests = parser;
pub const AnalyzeForTests = analyze;
pub const AstForTests = ast;
