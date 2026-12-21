const std = @import("std");
const ast = @import("ast.zig");
const parser = @import("parser.zig");
const analyze = @import("analyze.zig");
const emit = @import("emit.zig");
const verify = @import("verify.zig");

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
        \\       igtgen --smt [--z3 <path>] <spec.igt>...
        \\
    , .{});
}

const Mode = enum {
    zig,
    check,
    smt,
};

const Options = struct {
    mode: Mode,
    output: ?[]const u8 = null,
    z3_path: []const u8 = "/usr/bin/z3",
    inputs: []const []const u8,
};

fn parseOptions(alloc: std.mem.Allocator, args: []const []const u8) !Options {
    if (args.len == 0) return error.InvalidArguments;
    var mode: ?Mode = null;
    var output: ?[]const u8 = null;
    var z3_path: []const u8 = "/usr/bin/z3";
    var inputs: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--zig")) {
            if (mode != null or i + 1 >= args.len) return error.InvalidArguments;
            mode = .zig;
            i += 1;
            output = args[i];
        } else if (std.mem.eql(u8, arg, "--check")) {
            if (mode != null) return error.InvalidArguments;
            mode = .check;
        } else if (std.mem.eql(u8, arg, "--smt")) {
            if (mode != null) return error.InvalidArguments;
            mode = .smt;
        } else if (std.mem.eql(u8, arg, "--z3")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            z3_path = args[i];
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return error.InvalidArguments;
        } else {
            try inputs.append(alloc, arg);
        }
    }
    const selected = mode orelse return error.InvalidArguments;
    if (inputs.items.len == 0) return error.InvalidArguments;
    if (selected != .smt and inputs.items.len != 1) return error.InvalidArguments;
    if (selected == .zig and output == null) return error.InvalidArguments;
    return .{
        .mode = selected,
        .output = output,
        .z3_path = z3_path,
        .inputs = try inputs.toOwnedSlice(alloc),
    };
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

fn loadSpec(alloc: std.mem.Allocator, io: std.Io, path: []const u8) !struct {
    spec: ast.Spec,
    program: analyze.Program,
} {
    const source = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 24)) catch |err| {
        std.debug.print("igtgen: cannot read {s}: {s}\n", .{ path, @errorName(err) });
        return err;
    };
    const spec = parser.parseSpec(alloc, source) catch |err| {
        std.debug.print("igtgen: parse error in {s}: {s}\n", .{ path, @errorName(err) });
        return err;
    };
    const program = analyze.analyze(alloc, &spec) catch |err| {
        std.debug.print("igtgen: analysis error in {s}: {s}\n", .{ path, @errorName(err) });
        return err;
    };
    return .{ .spec = spec, .program = program };
}

fn run(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    if (args.len < 2) {
        usage();
        return error.InvalidArguments;
    }
    const options = parseOptions(alloc, args[1..]) catch |err| {
        usage();
        return err;
    };

    if (options.mode == .smt) {
        var total_failed: usize = 0;
        for (options.inputs) |input| {
            var loaded = try loadSpec(alloc, init.io, input);
            loaded.program.spec = &loaded.spec;
            const summary = try verify.verifySpec(alloc, init.io, options.z3_path, &loaded.program);
            total_failed += summary.failed;
        }
        if (total_failed != 0) return error.VerificationFailed;
        return;
    }

    var loaded = try loadSpec(alloc, init.io, options.inputs[0]);
    loaded.program.spec = &loaded.spec;
    if (options.mode == .check) {
        std.debug.print(
            "igtgen: checked {s}: {d} instructions, {d} patterns\n",
            .{ loaded.spec.target_name, loaded.spec.insts.len, loaded.program.patterns.len },
        );
        return;
    }
    const generated = try emit.generate(alloc, &loaded.program);
    try writeOutput(init.io, options.output.?, generated);
}

pub const ParserForTests = parser;
pub const AnalyzeForTests = analyze;
pub const AstForTests = ast;
