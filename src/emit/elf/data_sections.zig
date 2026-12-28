const std = @import("std");
const object_types = @import("../types.zig");
const data_relocs = @import("data_relocs.zig");

const GlobalInfo = object_types.GlobalInfo;
const DataReloc = data_relocs.DataReloc;

const sht_progbits: u32 = 1;
const sht_note: u32 = 7;
pub const sht_nobits: u32 = 8;
const sht_init_array: u32 = 14;
const sht_fini_array: u32 = 15;
const sht_preinit_array: u32 = 16;

pub const Named = struct {
    name: []const u8,
    section_type: u32,
    writable: bool,
    alignment: u32 = 1,
    bytes: std.ArrayList(u8) = .empty,
    relocs: std.ArrayList(DataReloc) = .empty,
    index: u16 = 0,
    rela_index: u16 = 0,
    name_off: u32 = 0,
    rela_name_off: u32 = 0,
    offset: usize = 0,
    rela_offset: usize = 0,
};

pub const Split = struct {
    data: []const u8,
    data_alignment: u32,
    data_relocs: []DataReloc,
    thread_data: []const u8,
    thread_alignment: u32,
    named: []Named,
    by_name: std.StringArrayHashMapUnmanaged(void),
    globals: []const GlobalInfo,

    pub fn sectionOf(self: *const Split, name: []const u8) ?u16 {
        const position = self.by_name.getIndex(name) orelse return null;
        return self.named[position].index;
    }
};

fn sectionType(name: []const u8) u32 {
    if (std.mem.startsWith(u8, name, ".init_array")) return sht_init_array;
    if (std.mem.startsWith(u8, name, ".fini_array")) return sht_fini_array;
    if (std.mem.startsWith(u8, name, ".preinit_array")) return sht_preinit_array;
    if (std.mem.startsWith(u8, name, ".note")) return sht_note;
    if (std.mem.eql(u8, name, ".bss")) return sht_nobits;
    return sht_progbits;
}

// NOTE: null is `.data`, which takes what is written to and not all zero.
fn namedSection(global: GlobalInfo, bytes: []const u8) ?[]const u8 {
    if (global.section) |name| {
        if (std.mem.eql(u8, name, ".data") or std.mem.eql(u8, name, ".bss")) return null;
        return name;
    }
    if (global.is_const) return if (global.relocs.len > 0) ".data.rel.ro" else ".rodata";
    if (global.relocs.len == 0 and std.mem.allEqual(u8, bytes, 0)) return ".bss";
    return null;
}

pub fn split(arena: std.mem.Allocator, data: []const u8, globals: []const GlobalInfo) !Split {
    var shared: std.ArrayList(u8) = .empty;
    var shared_relocs: std.ArrayList(DataReloc) = .empty;
    var per_thread: std.ArrayList(u8) = .empty;
    var thread_alignment: u32 = 1;
    var data_alignment: u32 = 16;
    var named: std.ArrayList(Named) = .empty;
    var by_name: std.StringArrayHashMapUnmanaged(void) = .empty;
    const moved = try arena.dupe(GlobalInfo, globals);
    for (moved) |*global| {
        if (global.is_extern) continue;
        const bytes = data[global.offset..][0..global.size];
        var target = &shared;
        var relocs: ?*std.ArrayList(DataReloc) = &shared_relocs;
        if (global.thread_local) {
            target = &per_thread;
            relocs = null;
            thread_alignment = @max(thread_alignment, global.alignment);
        } else if (namedSection(global.*, bytes)) |name| {
            global.section = name;
            const entry = try by_name.getOrPut(arena, name);
            if (!entry.found_existing) {
                const section_type = sectionType(name);
                try named.append(arena, .{
                    .name = name,
                    .section_type = section_type,
                    .writable = section_type != sht_progbits and section_type != sht_note,
                });
            }
            const section = &named.items[entry.index];
            section.alignment = @max(section.alignment, global.alignment);
            section.writable = section.writable or !global.is_const or global.relocs.len > 0;
            target = &section.bytes;
            relocs = &section.relocs;
        } else {
            data_alignment = @max(data_alignment, global.alignment);
        }

        const offset = std.mem.alignForward(usize, target.items.len, global.alignment);
        try target.appendNTimes(arena, 0, offset - target.items.len);
        try target.appendSlice(arena, bytes);
        global.offset = std.math.cast(u32, offset) orelse return error.OutputTooLarge;
        if (relocs) |list| try data_relocs.append(arena, list, global.*);
    }
    return .{
        .data = shared.items,
        .data_alignment = data_alignment,
        .data_relocs = shared_relocs.items,
        .thread_data = per_thread.items,
        .thread_alignment = thread_alignment,
        .named = named.items,
        .by_name = by_name,
        .globals = moved,
    };
}
