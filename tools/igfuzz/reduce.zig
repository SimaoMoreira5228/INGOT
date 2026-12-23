const std = @import("std");

const Allocator = std.mem.Allocator;

pub const default_max_attempts: usize = 512;

const Range = struct {
    start: usize,
    end: usize,
};

fn trimmed(line: []const u8) []const u8 {
    return std.mem.trim(u8, line, " \t\r\n");
}

fn isBlockHeader(line: []const u8) bool {
    if (line.len < 2) return false;
    if (!std.mem.endsWith(u8, line, ":")) return false;
    if (std.mem.indexOfScalar(u8, line, '=') != null) return false;
    return true;
}

fn splitLines(alloc: Allocator, text: []const u8) !std.ArrayList([]const u8) {
    var lines: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    for (text, 0..) |byte, index| {
        if (byte != '\n') continue;
        try lines.append(alloc, text[start .. index + 1]);
        start = index + 1;
    }
    if (start < text.len) {
        try lines.append(alloc, text[start..]);
    }
    return lines;
}

fn appendWithoutRange(
    alloc: Allocator,
    lines: []const []const u8,
    start: usize,
    end: usize,
    candidate: *std.ArrayList(u8),
) !void {
    candidate.clearRetainingCapacity();
    for (lines[0..start]) |line| {
        try candidate.appendSlice(alloc, line);
    }
    for (lines[end..]) |line| {
        try candidate.appendSlice(alloc, line);
    }
}

fn attemptRemoval(
    alloc: Allocator,
    current: *[]u8,
    lines: []const []const u8,
    start: usize,
    end: usize,
    ctx: anytype,
    predicate: anytype,
    attempts: *usize,
    max_attempts: usize,
    candidate: *std.ArrayList(u8),
) !bool {
    if (attempts.* >= max_attempts) return false;
    if (start == 0 and end >= lines.len) return false;

    try appendWithoutRange(alloc, lines, start, end, candidate);
    attempts.* += 1;
    if (!try predicate(alloc, candidate.items, ctx)) return false;

    const replacement = try alloc.dupe(u8, candidate.items);
    alloc.free(current.*);
    current.* = replacement;
    return true;
}

fn collectFunctionRanges(alloc: Allocator, lines: []const []const u8, ranges: *std.ArrayList(Range)) !void {
    var index: usize = 0;
    while (index < lines.len) : (index += 1) {
        const line = trimmed(lines[index]);
        if (!std.mem.startsWith(u8, line, "func ")) continue;

        const start = index;
        var depth: i32 = 0;
        var opened = false;
        var cursor = index;
        while (cursor < lines.len) : (cursor += 1) {
            for (lines[cursor]) |byte| {
                if (byte == '{') {
                    depth += 1;
                    opened = true;
                } else if (byte == '}') {
                    depth -= 1;
                }
            }
            if (opened and depth <= 0) break;
        }
        if (!opened or depth > 0) continue;

        try ranges.append(alloc, .{ .start = start, .end = cursor + 1 });
        index = cursor;
    }
}

fn collectBlockRanges(alloc: Allocator, lines: []const []const u8, ranges: *std.ArrayList(Range)) !void {
    var index: usize = 0;
    while (index < lines.len) {
        const line = trimmed(lines[index]);
        if (!isBlockHeader(line)) {
            index += 1;
            continue;
        }

        const start = index;
        var cursor = index + 1;
        while (cursor < lines.len) : (cursor += 1) {
            const next = trimmed(lines[cursor]);
            if (next.len == 0) continue;
            if (std.mem.eql(u8, next, "}")) break;
            if (std.mem.startsWith(u8, next, "func ")) break;
            if (isBlockHeader(next)) break;
        }

        try ranges.append(alloc, .{ .start = start, .end = cursor });
        index = cursor;
    }
}

fn reduceStructuralRanges(
    alloc: Allocator,
    current: *[]u8,
    ctx: anytype,
    predicate: anytype,
    attempts: *usize,
    max_attempts: usize,
    candidate: *std.ArrayList(u8),
) !void {
    var changed = true;
    while (changed and attempts.* < max_attempts) {
        changed = false;
        var lines = try splitLines(alloc, current.*);
        defer lines.deinit(alloc);

        var ranges: std.ArrayList(Range) = .empty;
        defer ranges.deinit(alloc);
        try collectFunctionRanges(alloc, lines.items, &ranges);
        try collectBlockRanges(alloc, lines.items, &ranges);

        for (ranges.items) |range| {
            if (attempts.* >= max_attempts) break;
            const accepted = try attemptRemoval(
                alloc,
                current,
                lines.items,
                range.start,
                range.end,
                ctx,
                predicate,
                attempts,
                max_attempts,
                candidate,
            );
            if (!accepted) continue;
            changed = true;
            break;
        }
    }
}

fn reduceLineChunks(
    alloc: Allocator,
    current: *[]u8,
    ctx: anytype,
    predicate: anytype,
    attempts: *usize,
    max_attempts: usize,
    candidate: *std.ArrayList(u8),
) !void {
    var granularity: usize = 2;
    while (attempts.* < max_attempts) {
        var lines = try splitLines(alloc, current.*);
        defer lines.deinit(alloc);
        const count = lines.items.len;
        if (count <= 1) break;
        if (granularity > count) granularity = count;

        const chunk = (count + granularity - 1) / granularity;
        var removed = false;
        var start: usize = 0;
        while (start < count and attempts.* < max_attempts) {
            const end = @min(start + chunk, count);
            const accepted = try attemptRemoval(
                alloc,
                current,
                lines.items,
                start,
                end,
                ctx,
                predicate,
                attempts,
                max_attempts,
                candidate,
            );
            if (accepted) {
                removed = true;
                break;
            }
            start = end;
        }
        if (removed) {
            if (granularity > 2) granularity -= 1;
            continue;
        }
        if (granularity >= count) break;
        granularity = @min(count, granularity * 2);
    }
}

pub fn reduceWithLimit(
    alloc: Allocator,
    input: []const u8,
    ctx: anytype,
    predicate: anytype,
    max_attempts: usize,
) ![]u8 {
    if (input.len == 0) return try alloc.dupe(u8, input);

    var current = try alloc.dupe(u8, input);
    errdefer alloc.free(current);

    if (max_attempts == 0) return current;
    if (!try predicate(alloc, current, ctx)) return current;

    var attempts: usize = 0;
    var candidate: std.ArrayList(u8) = .empty;
    defer candidate.deinit(alloc);

    try reduceStructuralRanges(alloc, &current, ctx, predicate, &attempts, max_attempts, &candidate);
    try reduceLineChunks(alloc, &current, ctx, predicate, &attempts, max_attempts, &candidate);
    return current;
}

pub fn reduce(
    alloc: Allocator,
    input: []const u8,
    ctx: anytype,
    predicate: anytype,
) ![]u8 {
    return reduceWithLimit(alloc, input, ctx, predicate, default_max_attempts);
}
