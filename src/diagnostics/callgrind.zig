const std = @import("std");

pub const Function = struct {
    name: []const u8,
    // NOTE: executions of each instruction, by address.
    executed: std.AutoArrayHashMapUnmanaged(u64, u64) = .empty,

    pub fn start(self: *const Function) u64 {
        var lowest: u64 = std.math.maxInt(u64);
        for (self.executed.keys()) |address| lowest = @min(lowest, address);
        return lowest;
    }

    pub fn total(self: *const Function) u64 {
        var sum: u64 = 0;
        for (self.executed.values()) |count| sum += count;
        return sum;
    }
};

const Names = std.AutoHashMapUnmanaged(u32, []const u8);

// NOTE: reads what `valgrind --tool=callgrind --dump-instr=yes` writes. Every allocation goes to
// `arena`, and names point into `text`.
pub fn parse(arena: std.mem.Allocator, text: []const u8) ![]Function {
    var functions: std.StringArrayHashMapUnmanaged(Function) = .empty;
    var objects: Names = .empty;
    var names: Names = .empty;
    var object: []const u8 = "";
    var current: ?usize = null;
    var positions: usize = 1;
    var last: u64 = 0;
    var call_cost = false;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.ascii.isDigit(line[0]) or line[0] == '+' or line[0] == '-' or line[0] == '*') {
            var fields = std.mem.tokenizeScalar(u8, line, ' ');
            last = try position(fields.next().?, last);
            for (1..positions) |_| _ = fields.next();
            const events = fields.next() orelse continue;
            // NOTE: the line after `calls=` holds the cost of the callee.
            if (call_cost) {
                call_cost = false;
                continue;
            }
            const function = &functions.values()[current orelse continue];
            const entry = try function.executed.getOrPutValue(arena, last, 0);
            entry.value_ptr.* += try std.fmt.parseInt(u64, events, 10);
        } else if (std.mem.startsWith(u8, line, "ob=")) {
            object = try named(arena, &objects, line[3..]);
        } else if (std.mem.startsWith(u8, line, "cob=")) {
            _ = try named(arena, &objects, line[4..]);
        } else if (std.mem.startsWith(u8, line, "fn=")) {
            const name = try named(arena, &names, line[3..]);
            const key = try std.mem.concat(arena, u8, &.{ object, "\t", name });
            const entry = try functions.getOrPutValue(arena, key, .{ .name = name });
            current = entry.index;
        } else if (std.mem.startsWith(u8, line, "cfn=")) {
            _ = try named(arena, &names, line[4..]);
        } else if (std.mem.startsWith(u8, line, "calls=")) {
            call_cost = true;
        } else if (std.mem.startsWith(u8, line, "positions:")) {
            var fields = std.mem.tokenizeScalar(u8, line["positions:".len..], ' ');
            const first = fields.next() orelse return error.InvalidProfile;
            if (!std.mem.eql(u8, first, "instr")) return error.ProfileWithoutInstructions;
            positions = 1;
            while (fields.next()) |_| positions += 1;
        }
    }
    return functions.values();
}

fn position(field: []const u8, last: u64) !u64 {
    return switch (field[0]) {
        '*' => last,
        '+' => last + try std.fmt.parseInt(u64, field[1..], 0),
        '-' => last - try std.fmt.parseInt(u64, field[1..], 0),
        else => try std.fmt.parseInt(u64, field, 0),
    };
}

// NOTE: a name is written as `(id) name` once and as `(id)` afterwards.
fn named(arena: std.mem.Allocator, table: *Names, text: []const u8) ![]const u8 {
    if (text.len == 0 or text[0] != '(') return text;
    const close = std.mem.indexOfScalar(u8, text, ')') orelse return text;
    const id = std.fmt.parseInt(u32, text[1..close], 10) catch return text;
    if (close + 2 >= text.len) return table.get(id) orelse error.InvalidProfile;
    const name = text[close + 2 ..];
    try table.put(arena, id, name);
    return name;
}
