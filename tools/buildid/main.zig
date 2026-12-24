const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 4) return error.InvalidArguments;
    const output_path = args[1];
    const depfile_path = args[2];

    var files: std.ArrayList([]const u8) = .empty;
    for (args[3..]) |root| {
        try collectFiles(arena, io, root, &files);
    }
    std.mem.sort([]const u8, files.items, {}, lessThanString);

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var depfile: std.ArrayList(u8) = .empty;
    try depfile.appendSlice(arena, "build_id:");

    for (files.items) |path| {
        const contents = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 26));
        const lengths = [_]u64{ path.len, contents.len };
        hasher.update(std.mem.asBytes(&lengths));
        hasher.update(path);
        hasher.update(contents);

        try depfile.append(arena, ' ');
        for (path) |byte| {
            if (byte == ' ') try depfile.append(arena, '\\');
            try depfile.append(arena, byte);
        }
    }
    try depfile.append(arena, '\n');

    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    const source = try std.fmt.allocPrint(arena, "pub const source_hash = \"{x}\";\n", .{&digest});

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = output_path, .data = source });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = depfile_path, .data = depfile.items });
}

fn collectFiles(
    arena: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    files: *std.ArrayList([]const u8),
) !void {
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);

    var walker = try dir.walk(arena);
    defer walker.deinit();

    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        try files.append(arena, try std.fs.path.join(arena, &.{ root, entry.path }));
    }
}

fn lessThanString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}
