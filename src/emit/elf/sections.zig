const std = @import("std");

pub const section_header_size: usize = 64;

pub const section_index = struct {
    pub const text: u16 = 1;
    pub const rela_text: u16 = 2;
    pub const data: u16 = 3;
    pub const traps: u16 = 4;
    pub const rela_traps: u16 = 5;
    pub const symtab: u16 = 6;
    pub const strtab: u16 = 7;
    pub const shstrtab: u16 = 8;
    pub const eh_frame: u16 = 9;
    pub const rela_eh_frame: u16 = 10;
    pub const gnu_stack: u16 = 11;
};

const symbol_size: u64 = 24;
const trap_entry_size: u64 = 24;
const rela_size: u64 = 24;
const shf_write: u64 = 0x1;
const shf_alloc: u64 = 0x2;
const shf_execinstr: u64 = 0x4;
const shf_info_link: u64 = 0x40;
const shf_tls: u64 = 0x400;

pub const Layout = struct {
    headers_offset: usize,
    first_global_symbol: u32,
    has_debug_line: bool,
    has_debug_info: bool,
    has_stackmaps: bool,

    text_name_off: u32,
    rela_text_name_off: u32,
    data_name_off: u32,
    traps_name_off: u32,
    rela_traps_name_off: u32,
    symtab_name_off: u32,
    strtab_name_off: u32,
    shstrtab_name_off: u32,
    eh_frame_name_off: u32,
    rela_eh_frame_name_off: u32,
    gnu_stack_name_off: u32,
    stackmaps_name_off: u32,
    debug_line_name_off: u32,
    rela_debug_line_name_off: u32,
    debug_info_name_off: u32,
    debug_abbrev_name_off: u32,
    debug_str_name_off: u32,
    rela_debug_info_name_off: u32,

    text_offset: usize,
    text_bytes: usize,
    rela_text_offset: usize,
    rela_text_bytes: usize,
    data_offset: usize,
    data_bytes: usize,
    traps_offset: usize,
    traps_bytes: usize,
    rela_traps_offset: usize,
    rela_traps_bytes: usize,
    eh_frame_offset: usize,
    eh_frame_bytes: usize,
    rela_eh_frame_offset: usize,
    rela_eh_frame_bytes: usize,
    symtab_offset: usize,
    symtab_bytes: usize,
    strtab_offset: usize,
    strtab_bytes: usize,
    shstrtab_offset: usize,
    shstrtab_bytes: usize,

    stackmaps_section: u16,
    stackmaps_offset: usize,
    stackmaps_bytes: usize,
    rela_stackmaps_name_off: u32,
    rela_stackmaps_offset: usize,
    rela_stackmaps_bytes: usize,

    tdata_section: u16,
    tdata_name_off: u32,
    tdata_offset: usize,
    tdata_bytes: usize,
    tdata_alignment: u32,

    init_array_section: u16,
    init_array_name_off: u32,
    init_array_offset: usize,
    init_array_bytes: usize,
    init_array_alignment: u32,
    rela_init_array_section: u16,
    rela_init_array_name_off: u32,
    rela_init_array_offset: usize,
    rela_init_array_bytes: usize,

    fini_array_section: u16,
    fini_array_name_off: u32,
    fini_array_offset: usize,
    fini_array_bytes: usize,
    fini_array_alignment: u32,
    rela_fini_array_section: u16,
    rela_fini_array_name_off: u32,
    rela_fini_array_offset: usize,
    rela_fini_array_bytes: usize,

    rela_data_section: u16,
    rela_data_name_off: u32,
    rela_data_offset: usize,
    rela_data_bytes: usize,

    property_section: u16,
    property_name_off: u32,
    property_offset: usize,
    property_bytes: usize,

    debug_line_section: u16,
    rela_debug_line_section: u16,
    debug_line_offset: usize,
    debug_line_bytes: usize,
    rela_debug_line_offset: usize,
    rela_debug_line_bytes: usize,

    debug_info_section: u16,
    debug_abbrev_section: u16,
    debug_str_section: u16,
    rela_debug_info_section: u16,
    debug_info_offset: usize,
    debug_info_bytes: usize,
    debug_abbrev_offset: usize,
    debug_abbrev_bytes: usize,
    debug_str_offset: usize,
    debug_str_bytes: usize,
    rela_debug_info_offset: usize,
    rela_debug_info_bytes: usize,
};

fn putU32(buf: []u8, offset: usize, value: u32) void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    @memcpy(buf[offset..][0..4], &bytes);
}

fn putU64(buf: []u8, offset: usize, value: u64) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .little);
    @memcpy(buf[offset..][0..8], &bytes);
}

fn putSectionHeader(
    out: []u8,
    offset: usize,
    name_off: u32,
    section_type: u32,
    flags: u64,
    section_offset: usize,
    section_size: usize,
    link: u32,
    info: u32,
    addralign: u64,
    entsize: u64,
) void {
    putU32(out, offset + 0, name_off);
    putU32(out, offset + 4, section_type);
    putU64(out, offset + 8, flags);
    putU64(out, offset + 16, 0);
    putU64(out, offset + 24, @intCast(section_offset));
    putU64(out, offset + 32, @intCast(section_size));
    putU32(out, offset + 40, link);
    putU32(out, offset + 44, info);
    putU64(out, offset + 48, addralign);
    putU64(out, offset + 56, entsize);
}

fn headerAt(layout: Layout, index: u16) usize {
    return layout.headers_offset + @as(usize, index) * section_header_size;
}

pub fn write(out: []u8, layout: Layout) void {
    if (layout.tdata_section != 0) {
        putSectionHeader(
            out,
            headerAt(layout, layout.tdata_section),
            layout.tdata_name_off,
            1,
            shf_alloc | shf_write | shf_tls,
            layout.tdata_offset,
            layout.tdata_bytes,
            0,
            0,
            layout.tdata_alignment,
            0,
        );
    }

    if (layout.init_array_section != 0) {
        putSectionHeader(
            out,
            headerAt(layout, layout.init_array_section),
            layout.init_array_name_off,
            14,
            shf_alloc | shf_write,
            layout.init_array_offset,
            layout.init_array_bytes,
            0,
            0,
            layout.init_array_alignment,
            8,
        );
    }

    if (layout.rela_init_array_section != 0) {
        putSectionHeader(
            out,
            headerAt(layout, layout.rela_init_array_section),
            layout.rela_init_array_name_off,
            4,
            shf_info_link,
            layout.rela_init_array_offset,
            layout.rela_init_array_bytes,
            section_index.symtab,
            layout.init_array_section,
            8,
            rela_size,
        );
    }

    if (layout.fini_array_section != 0) {
        putSectionHeader(
            out,
            headerAt(layout, layout.fini_array_section),
            layout.fini_array_name_off,
            15,
            shf_alloc | shf_write,
            layout.fini_array_offset,
            layout.fini_array_bytes,
            0,
            0,
            layout.fini_array_alignment,
            8,
        );
    }

    if (layout.rela_fini_array_section != 0) {
        putSectionHeader(
            out,
            headerAt(layout, layout.rela_fini_array_section),
            layout.rela_fini_array_name_off,
            4,
            shf_info_link,
            layout.rela_fini_array_offset,
            layout.rela_fini_array_bytes,
            section_index.symtab,
            layout.fini_array_section,
            8,
            rela_size,
        );
    }

    putSectionHeader(
        out,
        headerAt(layout, section_index.text),
        layout.text_name_off,
        1,
        shf_alloc | shf_execinstr,
        layout.text_offset,
        layout.text_bytes,
        0,
        0,
        64,
        0,
    );

    putSectionHeader(
        out,
        headerAt(layout, section_index.rela_text),
        layout.rela_text_name_off,
        4,
        shf_info_link,
        layout.rela_text_offset,
        layout.rela_text_bytes,
        section_index.symtab,
        section_index.text,
        8,
        rela_size,
    );

    putSectionHeader(
        out,
        headerAt(layout, section_index.data),
        layout.data_name_off,
        1,
        shf_alloc | shf_write,
        layout.data_offset,
        layout.data_bytes,
        0,
        0,
        16,
        0,
    );

    putSectionHeader(
        out,
        headerAt(layout, section_index.traps),
        layout.traps_name_off,
        1,
        shf_alloc,
        layout.traps_offset,
        layout.traps_bytes,
        0,
        0,
        8,
        trap_entry_size,
    );

    putSectionHeader(
        out,
        headerAt(layout, section_index.rela_traps),
        layout.rela_traps_name_off,
        4,
        shf_info_link,
        layout.rela_traps_offset,
        layout.rela_traps_bytes,
        section_index.symtab,
        section_index.traps,
        8,
        rela_size,
    );

    putSectionHeader(
        out,
        headerAt(layout, section_index.symtab),
        layout.symtab_name_off,
        2,
        0,
        layout.symtab_offset,
        layout.symtab_bytes,
        section_index.strtab,
        layout.first_global_symbol,
        8,
        symbol_size,
    );

    putSectionHeader(
        out,
        headerAt(layout, section_index.strtab),
        layout.strtab_name_off,
        3,
        0,
        layout.strtab_offset,
        layout.strtab_bytes,
        0,
        0,
        1,
        0,
    );

    putSectionHeader(
        out,
        headerAt(layout, section_index.shstrtab),
        layout.shstrtab_name_off,
        3,
        0,
        layout.shstrtab_offset,
        layout.shstrtab_bytes,
        0,
        0,
        1,
        0,
    );

    putSectionHeader(
        out,
        headerAt(layout, section_index.eh_frame),
        layout.eh_frame_name_off,
        1,
        shf_alloc,
        layout.eh_frame_offset,
        layout.eh_frame_bytes,
        0,
        0,
        8,
        0,
    );

    putSectionHeader(
        out,
        headerAt(layout, section_index.rela_eh_frame),
        layout.rela_eh_frame_name_off,
        4,
        shf_info_link,
        layout.rela_eh_frame_offset,
        layout.rela_eh_frame_bytes,
        section_index.symtab,
        section_index.eh_frame,
        8,
        rela_size,
    );

    putSectionHeader(
        out,
        headerAt(layout, section_index.gnu_stack),
        layout.gnu_stack_name_off,
        1,
        0,
        layout.text_offset,
        0,
        0,
        0,
        1,
        0,
    );

    if (layout.has_stackmaps) {
        putSectionHeader(
            out,
            headerAt(layout, layout.stackmaps_section),
            layout.stackmaps_name_off,
            1,
            shf_alloc,
            layout.stackmaps_offset,
            layout.stackmaps_bytes,
            0,
            0,
            4,
            0,
        );

        putSectionHeader(
            out,
            headerAt(layout, layout.stackmaps_section + 1),
            layout.rela_stackmaps_name_off,
            4,
            shf_info_link,
            layout.rela_stackmaps_offset,
            layout.rela_stackmaps_bytes,
            section_index.symtab,
            layout.stackmaps_section,
            8,
            rela_size,
        );
    }

    if (layout.rela_data_bytes > 0) {
        putSectionHeader(
            out,
            headerAt(layout, layout.rela_data_section),
            layout.rela_data_name_off,
            4,
            shf_info_link,
            layout.rela_data_offset,
            layout.rela_data_bytes,
            section_index.symtab,
            section_index.data,
            8,
            rela_size,
        );
    }

    if (layout.property_bytes > 0) {
        putSectionHeader(
            out,
            headerAt(layout, layout.property_section),
            layout.property_name_off,
            7,
            shf_alloc,
            layout.property_offset,
            layout.property_bytes,
            0,
            0,
            8,
            0,
        );
    }

    if (layout.has_debug_line) {
        putSectionHeader(
            out,
            headerAt(layout, layout.debug_line_section),
            layout.debug_line_name_off,
            1,
            0,
            layout.debug_line_offset,
            layout.debug_line_bytes,
            0,
            0,
            1,
            0,
        );

        putSectionHeader(
            out,
            headerAt(layout, layout.rela_debug_line_section),
            layout.rela_debug_line_name_off,
            4,
            shf_info_link,
            layout.rela_debug_line_offset,
            layout.rela_debug_line_bytes,
            section_index.symtab,
            layout.debug_line_section,
            8,
            rela_size,
        );
    }

    if (layout.has_debug_info) {
        putSectionHeader(
            out,
            headerAt(layout, layout.debug_info_section),
            layout.debug_info_name_off,
            1,
            0,
            layout.debug_info_offset,
            layout.debug_info_bytes,
            0,
            0,
            1,
            0,
        );

        putSectionHeader(
            out,
            headerAt(layout, layout.debug_abbrev_section),
            layout.debug_abbrev_name_off,
            1,
            0,
            layout.debug_abbrev_offset,
            layout.debug_abbrev_bytes,
            0,
            0,
            1,
            0,
        );

        putSectionHeader(
            out,
            headerAt(layout, layout.debug_str_section),
            layout.debug_str_name_off,
            1,
            0,
            layout.debug_str_offset,
            layout.debug_str_bytes,
            0,
            0,
            1,
            0,
        );

        putSectionHeader(
            out,
            headerAt(layout, layout.rela_debug_info_section),
            layout.rela_debug_info_name_off,
            4,
            shf_info_link,
            layout.rela_debug_info_offset,
            layout.rela_debug_info_bytes,
            section_index.symtab,
            layout.debug_info_section,
            8,
            rela_size,
        );
    }
}
