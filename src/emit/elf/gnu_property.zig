const std = @import("std");
const object_types = @import("../types.zig");

const x86_feature_1_and: u32 = 0xc0000002;
const x86_feature_ibt: u32 = 1;
const x86_feature_shstk: u32 = 2;

const aarch64_feature_1_and: u32 = 0xc0000000;
const aarch64_feature_bti: u32 = 1;
const aarch64_feature_pac: u32 = 2;

const note_type_property: u32 = 5;

pub const section_name = ".note.gnu.property";
pub const note_size = 32;

pub const Note = [note_size]u8;

// SECURITY: the linker keeps enforcement only when every input object carries the feature bits.
pub fn build(arch: object_types.Arch, hardening: object_types.HardeningOptions) ?Note {
    var features: u32 = 0;
    const property: u32 = switch (arch) {
        .x86_64 => blk: {
            if (hardening.cet) features = x86_feature_ibt | x86_feature_shstk;
            break :blk x86_feature_1_and;
        },
        .aarch64 => blk: {
            if (hardening.bti) features |= aarch64_feature_bti;
            if (hardening.pac) features |= aarch64_feature_pac;
            break :blk aarch64_feature_1_and;
        },
        .riscv64 => return null,
    };
    if (features == 0) return null;

    const name_size = 4;
    const descriptor_size = 16;
    var note = std.mem.zeroes(Note);

    std.mem.writeInt(u32, note[0..4], name_size, .little);
    std.mem.writeInt(u32, note[4..8], descriptor_size, .little);
    std.mem.writeInt(u32, note[8..12], note_type_property, .little);
    @memcpy(note[12..16], "GNU\x00");
    std.mem.writeInt(u32, note[16..20], property, .little);
    std.mem.writeInt(u32, note[20..24], 4, .little);
    std.mem.writeInt(u32, note[24..28], features, .little);

    return note;
}
