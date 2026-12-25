const capi = @import("mod.zig");
const record_layout = @import("../ir/record_layout.zig");

const Status = capi.Status;

pub const MemberDesc = extern struct {
    size: u64,
    alignment: u32,
    explicit_alignment: u32,
    bit_width: i32,
    named: i32,
};

pub const layout_union: u32 = 1;
pub const layout_packed: u32 = 2;

const max_members = 4096;

pub export fn ig_layout_compute(
    arch: capi.TargetArch,
    members: ?[*]const MemberDesc,
    count: usize,
    flags: u32,
    min_alignment: u32,
    max_alignment: u32,
    offsets: ?[*]u64,
    size: ?*u64,
    alignment: ?*u32,
) Status {
    const descriptions = members orelse return .invalid_argument;
    const out_offsets = offsets orelse return .invalid_argument;
    const out_size = size orelse return .invalid_argument;
    const out_alignment = alignment orelse return .invalid_argument;
    if (count > max_members) return .invalid_argument;

    var buffer: [max_members]record_layout.Member = undefined;
    for (descriptions[0..count], buffer[0..count]) |description, *member| {
        member.* = .{
            .size = description.size,
            .alignment = description.alignment,
            .explicit_alignment = description.explicit_alignment,
            .bit_width = if (description.bit_width < 0) null else @intCast(description.bit_width),
            .named = description.named != 0,
        };
    }
    const target = capi.mapTarget(arch) orelse return .invalid_argument;
    const result = record_layout.compute(target, buffer[0..count], .{
        .is_union = flags & layout_union != 0,
        .packed_members = flags & layout_packed != 0,
        .min_alignment = @max(1, min_alignment),
        .max_alignment = max_alignment,
    }, out_offsets[0..count]) catch return .invalid_argument;

    out_size.* = result.size;
    out_alignment.* = result.alignment;
    return .ok;
}
