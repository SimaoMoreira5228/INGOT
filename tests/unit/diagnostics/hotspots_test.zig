const std = @import("std");
const hotspots = @import("../../../src/diagnostics/mod.zig").hotspots;

const report =
    "F\tkernel\t64\n" ++
    "S\t8\treload\tdropped_at_join\t1\n" ++
    "S\t16\tregister_copy\targument\t2\n" ++
    "S\t24\tcall\thelper\t1\n" ++
    "R\tkernel\tinline\tmissed\t@kernel -> @helper\ttoo large\n";

const profile =
    "positions: instr line\n" ++
    "events: Ir\n" ++
    "ob=(1) /tmp/program\n" ++
    "fn=(1) kernel\n" ++
    "0x1000 1 5\n" ++
    "+8 1 7\n" ++
    "+8 2 11\n" ++
    "cfn=(2) helper\n" ++
    "calls=3 0x2000 1\n" ++
    "+8 3 900\n" ++
    "* 3 3\n" ++
    "fn=(2)\n" ++
    "0x2000 1 100\n";

fn expectLine(output: []const u8, line: []const u8) !void {
    if (std.mem.indexOf(u8, output, line) != null) return;
    std.debug.print("missing \"{s}\" in:\n{s}\n", .{ line, output });
    return error.TestExpectedEqual;
}

test "a profile weighs each site by the executions of its instruction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const output = try hotspots.format(arena.allocator(), report, profile, null);

    try expectLine(output, "26 instructions executed");
    try expectLine(output, "22  register_copy  argument");
    try expectLine(output, "7  reload         dropped_at_join");
    try expectLine(output, "3  helper (1 sites, mostly kernel): too large");
}

test "without a profile each site counts once per instruction emitted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const output = try hotspots.format(arena.allocator(), report, null, "kernel");

    try expectLine(output, "2  register_copy  argument");
    try expectLine(output, "+0x8      reload");
}
