const std = @import("std");
const ast = @import("ast.zig");
const parser = @import("parser.zig");
const analyze = @import("analyze.zig");
const codegen = @import("codegen.zig");
const smt = @import("smt.zig");

const Mode = enum {
    zig,
    smt,
    check,
};

const Options = struct {
    mode: Mode,
    output: ?[]const u8 = null,
    z3_path: []const u8 = "/usr/bin/z3",
    inputs: []const []const u8,
};

pub fn main(init: std.process.Init) !void {
    run(init) catch |err| {
        std.debug.print("igrc: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn usage() void {
    std.debug.print(
        \\usage: igrc --zig <out.zig> <rule file or dir>...
        \\       igrc --smt [--z3 <path>] <rule file or dir>...
        \\       igrc --check <rule file or dir>...
        \\
    , .{});
}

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
        } else if (std.mem.eql(u8, arg, "--smt")) {
            if (mode != null) return error.InvalidArguments;
            mode = .smt;
        } else if (std.mem.eql(u8, arg, "--check")) {
            if (mode != null) return error.InvalidArguments;
            mode = .check;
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
    if (selected == .zig and output == null) return error.InvalidArguments;
    if (inputs.items.len == 0) return error.InvalidArguments;
    return .{
        .mode = selected,
        .output = output,
        .z3_path = z3_path,
        .inputs = try inputs.toOwnedSlice(alloc),
    };
}

fn collectInputs(alloc: std.mem.Allocator, io: std.Io, inputs: []const []const u8) ![]const []const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    for (inputs) |input| {
        var dir = std.Io.Dir.cwd().openDir(io, input, .{ .iterate = true }) catch |err| switch (err) {
            error.NotDir => {
                try files.append(alloc, input);
                continue;
            },
            else => return err,
        };
        defer dir.close(io);

        var names: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, ".igr")) continue;
            try names.append(alloc, try alloc.dupe(u8, entry.name));
        }
        std.mem.sort([]const u8, names.items, {}, lessThanString);
        for (names.items) |name| {
            try files.append(alloc, try std.fs.path.join(alloc, &.{ input, name }));
        }
    }
    return files.toOwnedSlice(alloc);
}

fn lessThanString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

const Loaded = struct {
    rules: []ast.Rule,
    analyses: []analyze.Analysis,
};

fn loadRules(alloc: std.mem.Allocator, io: std.Io, files: []const []const u8) !Loaded {
    var rules: std.ArrayList(ast.Rule) = .empty;
    var analyses: std.ArrayList(analyze.Analysis) = .empty;
    var names: std.StringHashMap(void) = .init(alloc);

    for (files) |path| {
        const source = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 24)) catch |err| {
            std.debug.print("igrc: cannot read {s}: {s}\n", .{ path, @errorName(err) });
            return err;
        };
        const parsed = parser.parseRules(alloc, source) catch |err| {
            std.debug.print("igrc: parse error in {s}: {s}\n", .{ path, @errorName(err) });
            return err;
        };
        for (parsed) |rule| {
            if (names.contains(rule.name)) {
                std.debug.print("igrc: duplicate rule '{s}' in {s}\n", .{ rule.name, path });
                return error.DuplicateRule;
            }
            try names.put(rule.name, {});
            const analysis = analyze.analyze(alloc, &rule) catch |err| {
                std.debug.print("igrc: invalid rule '{s}' in {s}: {s}\n", .{ rule.name, path, @errorName(err) });
                return err;
            };
            try rules.append(alloc, rule);
            try analyses.append(alloc, analysis);
        }
    }

    return .{
        .rules = try rules.toOwnedSlice(alloc),
        .analyses = try analyses.toOwnedSlice(alloc),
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
    const files = try collectInputs(alloc, init.io, options.inputs);
    const loaded = try loadRules(alloc, init.io, files);

    switch (options.mode) {
        .zig => {
            const generated = try codegen.generate(alloc, loaded.rules, loaded.analyses);
            try writeOutput(init.io, options.output.?, generated);
        },
        .check => {
            std.debug.print("igrc: checked {d} rules\n", .{loaded.rules.len});
        },
        .smt => {
            var failed: usize = 0;
            var total_queries: usize = 0;
            for (loaded.rules, loaded.analyses) |*rule, *analysis| {
                const result = smt.verifyRule(alloc, init.io, options.z3_path, rule, analysis) catch |err| {
                    std.debug.print("igrc: verification error for rule '{s}': {s}\n", .{ rule.name, @errorName(err) });
                    failed += 1;
                    continue;
                };
                switch (result) {
                    .ok => |count| total_queries += count,
                    .failed => |width| {
                        std.debug.print("FAIL {s} width {d}\n", .{ rule.name, width });
                        failed += 1;
                    },
                }
            }
            if (failed != 0) {
                std.debug.print("igrc: {d} of {d} rules failed verification\n", .{ failed, loaded.rules.len });
                return error.VerificationFailed;
            }
            std.debug.print("igrc: verified {d} rules ({d} SMT queries)\n", .{ loaded.rules.len, total_queries });
        },
    }
}
