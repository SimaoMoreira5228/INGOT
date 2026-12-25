const std = @import("std");
const callconv_mod = @import("callconv.zig");

const TargetArch = callconv_mod.TargetArch;

pub const Error = error{InvalidLayout};

pub const Member = struct {
    size: u64,
    alignment: u32,
    // NOTE: from `_Alignas` or `aligned`, which packing does not remove. Zero means none.
    explicit_alignment: u32 = 0,
    // NOTE: null for an ordinary member. A bitfield's `size` and `alignment` are those of its declared type.
    bit_width: ?u32 = null,
    named: bool = true,
};

pub const Options = struct {
    is_union: bool = false,
    packed_members: bool = false,
    min_alignment: u32 = 1,
};

pub const Result = struct {
    size: u64,
    alignment: u32,
};

fn alignForward(value: u64, alignment: u64) Error!u64 {
    const bumped = std.math.add(u64, value, alignment - 1) catch return error.InvalidLayout;
    return bumped - bumped % alignment;
}

fn memberBits(member: Member) Error!u64 {
    if (member.bit_width) |width| return width;
    return std.math.mul(u64, member.size, 8) catch return error.InvalidLayout;
}

// NOTE: the GCC rules shared by the three LP64 targets. Only AAPCS64 lets unnamed bitfields raise the alignment.
fn raisesAlignment(arch: TargetArch, member: Member) bool {
    return member.bit_width == null or member.named or arch == .aarch64;
}

fn place(position: u64, member: Member, packed_members: bool) Error!u64 {
    const unit_alignment = @as(u64, member.alignment) * 8;
    const requested = @as(u64, member.explicit_alignment) * 8;
    const width = member.bit_width orelse {
        const natural = if (packed_members) 8 else unit_alignment;
        return alignForward(position, @max(natural, requested));
    };
    if (width == 0) return alignForward(position, unit_alignment);

    const start = if (requested == 0) position else try alignForward(position, requested);
    if (packed_members) return start;
    if (start % unit_alignment + width > member.size * 8) return alignForward(start, unit_alignment);
    return start;
}

// NOTE: offsets are in bits, one per member.
pub fn compute(arch: TargetArch, members: []const Member, options: Options, offsets: []u64) Error!Result {
    if (offsets.len != members.len or !std.math.isPowerOfTwo(options.min_alignment)) return error.InvalidLayout;

    var alignment = options.min_alignment;
    var position: u64 = 0;
    var end: u64 = 0;
    for (members, offsets) |member, *offset| {
        if (!std.math.isPowerOfTwo(member.alignment)) return error.InvalidLayout;
        if (member.bit_width) |width| {
            if (member.size == 0 or member.size > 16 or width > member.size * 8) return error.InvalidLayout;
        }
        if (member.explicit_alignment != 0 and !std.math.isPowerOfTwo(member.explicit_alignment)) {
            return error.InvalidLayout;
        }
        if (raisesAlignment(arch, member)) {
            const natural = if (options.packed_members and member.bit_width != 0) 1 else member.alignment;
            alignment = @max(alignment, natural, member.explicit_alignment);
        }

        offset.* = if (options.is_union) 0 else try place(position, member, options.packed_members);
        position = std.math.add(u64, offset.*, try memberBits(member)) catch return error.InvalidLayout;
        end = @max(end, position);
    }

    const bytes = try alignForward(end, 8) / 8;
    return .{ .size = try alignForward(bytes, alignment), .alignment = alignment };
}
