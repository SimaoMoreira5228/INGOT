const std = @import("std");
const encode = @import("x86_64_gen");

pub const Entry = struct {
    bits: [2]u64,
    size: u8,
    label: u32,
};

pub const address = encode.AddrMode{ .base = .rbp, .rip = true };

// NOTE: must follow the instruction that reads the constant, whose last four bytes are the displacement.
pub fn reference(ctx: anytype, bits: [2]u64, size: u8) !void {
    const label = for (ctx.pool.items) |entry| {
        if (entry.size == size and std.mem.eql(u64, &entry.bits, &bits)) break entry.label;
    } else blk: {
        const added = try ctx.newLabel();
        try ctx.pool.append(ctx.arena, .{ .bits = bits, .size = size, .label = added });
        break :blk added;
    };
    try ctx.addFixup(ctx.enc.len() - 4, label, null);
}

// NOTE: the pool follows the code, the widest constants first so that only one gap needs padding.
pub fn emit(ctx: anytype) !void {
    for ([_]u8{ 16, 8, 4 }) |size| {
        for (ctx.pool.items) |entry| {
            if (entry.size != size) continue;

            // NOTE: without padded functions nothing is aligned, and the readers allow for that.
            while (!ctx.optimize_size and ctx.enc.len() % size != 0) {
                try ctx.enc.byte(0xcc);
            }
            try ctx.bindLabel(entry.label);

            const bytes = std.mem.toBytes([2]u64{
                std.mem.nativeToLittle(u64, entry.bits[0]),
                std.mem.nativeToLittle(u64, entry.bits[1]),
            });
            for (bytes[0..size]) |byte| {
                try ctx.enc.byte(byte);
            }
        }
    }
}
