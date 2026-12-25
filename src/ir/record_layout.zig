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
    // NOTE: `#pragma pack(n)`, which caps what members ask for. Zero means none.
    max_alignment: u32 = 0,
};

pub const Result = struct {
    size: u64,
    alignment: u32,
};

fn alignForward(value: u64, alignment: u64) Error!u64 {
    const bumped = std.math.add(u64, value, alignment - 1) catch return error.InvalidLayout;
    return bumped - bumped % alignment;
}

// NOTE: `pack` beats `packed` for a bitfield's share of the record alignment, as GCC and Clang have it.
fn naturalShare(member: Member, options: Options) u32 {
    const width = member.bit_width orelse return if (options.packed_members) 1 else capped(member.alignment, options);
    if (width == 0) return member.alignment;
    if (options.packed_members and options.max_alignment == 0) return 1;
    return capped(member.alignment, options);
}

fn memberBits(member: Member) Error!u64 {
    if (member.bit_width) |width| return width;
    return std.math.mul(u64, member.size, 8) catch return error.InvalidLayout;
}

// NOTE: the GCC rules shared by the three LP64 targets. Only AAPCS64 lets unnamed bitfields raise the alignment.
fn raisesAlignment(arch: TargetArch, member: Member) bool {
    return member.bit_width == null or member.named or arch == .aarch64;
}

fn capped(alignment: u32, options: Options) u32 {
    return if (options.max_alignment == 0) alignment else @min(alignment, options.max_alignment);
}

fn place(position: u64, member: Member, options: Options) Error!u64 {
    const packed_members = options.packed_members;
    const unit_alignment = @as(u64, capped(member.alignment, options)) * 8;
    const requested = @as(u64, capped(member.explicit_alignment, options)) * 8;
    const width = member.bit_width orelse {
        const natural = if (packed_members) 8 else unit_alignment;
        return alignForward(position, @max(natural, requested));
    };
    // NOTE: the pack cap does not apply to a zero-width bitfield.
    if (width == 0) return alignForward(position, @as(u64, member.alignment) * 8);

    const start = if (requested == 0) position else try alignForward(position, requested);
    // NOTE: under either form of packing a bitfield may straddle its unit.
    if (packed_members or options.max_alignment != 0) return start;
    if (start % unit_alignment + width > member.size * 8) return alignForward(start, unit_alignment);
    return start;
}

// NOTE: offsets are in bits, one per member.
pub fn compute(arch: TargetArch, members: []const Member, options: Options, offsets: []u64) Error!Result {
    if (offsets.len != members.len or !std.math.isPowerOfTwo(options.min_alignment)) return error.InvalidLayout;
    if (options.max_alignment != 0 and !std.math.isPowerOfTwo(options.max_alignment)) return error.InvalidLayout;

    var alignment = options.min_alignment;
    var position: u64 = 0;
    var end: u64 = 0;
    for (members, offsets) |member, *offset| {
        if (!std.math.isPowerOfTwo(member.alignment)) return error.InvalidLayout;
        if (member.bit_width) |width| {
            if (member.size == 0 or member.size > std.math.maxInt(u32) or width > member.size * 8) return error.InvalidLayout;
        }
        if (member.explicit_alignment != 0 and !std.math.isPowerOfTwo(member.explicit_alignment)) {
            return error.InvalidLayout;
        }
        if (raisesAlignment(arch, member)) {
            alignment = @max(alignment, naturalShare(member, options), capped(member.explicit_alignment, options));
        }

        offset.* = if (options.is_union) 0 else try place(position, member, options);
        position = std.math.add(u64, offset.*, try memberBits(member)) catch return error.InvalidLayout;
        end = @max(end, position);
    }

    const bytes = try alignForward(end, 8) / 8;
    return .{ .size = try alignForward(bytes, alignment), .alignment = alignment };
}
