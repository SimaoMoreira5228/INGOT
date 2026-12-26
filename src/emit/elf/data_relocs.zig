const std = @import("std");
const object_types = @import("../types.zig");
const target = @import("target.zig");

const GlobalInfo = object_types.GlobalInfo;
const Arch = object_types.Arch;

pub const section_name = ".rela.data";
pub const rela_size: usize = 24;

pub const DataReloc = struct {
    offset: u64,
    symbol: []const u8,
    addend: i64,
    symbol_index: u32 = 0,
};

fn belongs(global: GlobalInfo, section: ?[]const u8) bool {
    if (global.is_extern) return false;
    if (section) |wanted| {
        return if (global.section) |name| std.mem.eql(u8, name, wanted) else false;
    }
    return global.section == null and !global.thread_local;
}

pub fn collect(
    arena: std.mem.Allocator,
    globals: []const GlobalInfo,
    section: ?[]const u8,
) ![]DataReloc {
    var list: std.ArrayList(DataReloc) = .empty;
    for (globals) |global| {
        if (!belongs(global, section)) continue;
        for (global.relocs) |reloc| {
            try list.append(arena, .{
                .offset = @as(u64, global.offset) + reloc.offset,
                .symbol = reloc.symbol,
                .addend = reloc.addend,
            });
        }
    }
    return list.toOwnedSlice(arena);
}

pub fn write(out: []u8, relocs: []const DataReloc, arch: Arch) void {
    for (relocs, 0..) |reloc, index| {
        const entry = out[index * rela_size ..][0..rela_size];
        const info = (@as(u64, reloc.symbol_index) << 32) | target.abs64RelocType(arch);
        std.mem.writeInt(u64, entry[0..8], reloc.offset, .little);
        std.mem.writeInt(u64, entry[8..16], info, .little);
        std.mem.writeInt(i64, entry[16..24], reloc.addend, .little);
    }
}
