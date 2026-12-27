const std = @import("std");
const encode = @import("x86_64_gen");
const mir = @import("../../../mir/mod.zig");

pub const line_bytes = 64;

const small_loop_insts = 16;

const nops = [_][]const u8{
    &.{0x90},
    &.{ 0x66, 0x90 },
    &.{ 0x0f, 0x1f, 0x00 },
    &.{ 0x0f, 0x1f, 0x40, 0x00 },
    &.{ 0x0f, 0x1f, 0x44, 0x00, 0x00 },
    &.{ 0x66, 0x0f, 0x1f, 0x44, 0x00, 0x00 },
    &.{ 0x0f, 0x1f, 0x80, 0x00, 0x00, 0x00, 0x00 },
    &.{ 0x0f, 0x1f, 0x84, 0x00, 0x00, 0x00, 0x00, 0x00 },
    &.{ 0x66, 0x0f, 0x1f, 0x84, 0x00, 0x00, 0x00, 0x00, 0x00 },
};

// NOTE: a short loop that straddles a 64 byte line can run a third slower, so each one starts a line.
pub fn smallLoopHeaders(
    arena: std.mem.Allocator,
    func: *const mir.Function,
    order: []const u32,
    targets: []const u32,
) ![]const bool {
    const headers = try arena.alloc(bool, func.blocks.len);
    @memset(headers, false);

    const unplaced = std.math.maxInt(usize);
    const positions = try arena.alloc(usize, func.blocks.len);
    @memset(positions, unplaced);
    for (order, 0..) |block, position| {
        positions[block] = position;
    }

    for (order, 0..) |block, position| {
        const insts = func.blocks[block].insts;
        const terminator = insts[insts.len - 1];
        const successors: [2]?u32 = switch (terminator.extra) {
            .edge => |edge| .{ edge.target, null },
            .brif => |info| .{ info.then_edge.target, info.else_edge.target },
            else => .{ null, null },
        };

        for (successors) |successor| {
            const target = targets[successor orelse continue];
            const header_position = positions[target];
            if (header_position == unplaced or header_position > position) continue;

            var count: usize = 0;
            for (order[header_position .. position + 1]) |member| {
                count += func.blocks[member].insts.len;
            }
            if (count <= small_loop_insts) headers[target] = true;
        }
    }

    return headers;
}

pub fn padToLine(enc: *encode.Encoder) !void {
    try padTo(enc, line_bytes);
}

pub fn padTo(enc: *encode.Encoder, alignment: usize) !void {
    while (enc.len() % alignment != 0) {
        const gap = alignment - enc.len() % alignment;
        try enc.code.appendSlice(enc.gpa, nops[@min(gap, nops.len) - 1]);
    }
}
