const std = @import("std");
const object_types = @import("../types.zig");
const elf_sections = @import("sections.zig");

const FunctionInfo = object_types.FunctionInfo;
const Reloc = object_types.Reloc;
const TrapInfo = object_types.TrapInfo;
const DebugLine = object_types.DebugLine;
const DebugInfo = object_types.DebugInfo;
const section_index = elf_sections.section_index;

// NOTE: functions keep their offset modulo this, which the padding in front of loops relies on.
pub const alignment = 64;
const text_name = ".text";

pub const Section = struct {
    name: []const u8,
    // NOTE: where its code lies in `Layout.text`, which holds the sections one after another.
    start: u32 = 0,
    size: u32 = 0,
    first_reloc: usize = 0,
    reloc_count: usize = 0,
    index: u16 = 0,
    rela_index: u16 = 0,
    symbol: u32 = 0,
    name_off: u32 = 0,
    rela_name_off: u32 = 0,
    offset: usize = 0,
    rela_offset: usize = 0,
};

pub const Location = struct {
    section: *const Section,
    offset: u32,
};

pub const Input = struct {
    text: []const u8,
    functions: []const FunctionInfo,
    relocs: []const Reloc,
    traps: []const TrapInfo,
    debug_lines: []const DebugLine,
    debug: DebugInfo,
};

const Move = struct {
    from: u32,
    to: u32,
    size: u32,
};

pub const Layout = struct {
    // NOTE: `.text` comes first, even when nothing is left in it.
    sections: []Section,
    text: []const u8,
    functions: []const FunctionInfo,
    // NOTE: grouped by section, with offsets into `text`.
    relocs: []const Reloc,
    traps: []const TrapInfo,
    debug_lines: []const DebugLine,
    debug: DebugInfo,
    // NOTE: empty when no code moved, and otherwise ordered by `from`.
    moves: []const Move = &.{},

    pub fn split(self: *const Layout) bool {
        return self.sections.len > 1;
    }

    // NOTE: where an offset into the code as compiled lies in `text` now.
    pub fn moved(self: *const Layout, offset: u32) error{InvalidCodeSection}!u32 {
        if (!self.split()) return offset;
        return movedBy(self.moves, offset) orelse error.InvalidCodeSection;
    }

    pub fn locate(self: *const Layout, at: u32) Location {
        var found = &self.sections[0];
        for (self.sections[1..]) |*section| {
            if (section.start > at) break;
            found = section;
        }
        return .{ .section = found, .offset = at - found.start };
    }
};

fn movedBy(moves: []const Move, offset: u32) ?u32 {
    var low: usize = 0;
    var high: usize = moves.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (moves[middle].from <= offset) {
            low = middle + 1;
        } else {
            high = middle;
        }
    }
    if (low == 0) return null;
    const move = moves[low - 1];
    if (offset - move.from > move.size) return null;
    return move.to + (offset - move.from);
}

fn sectionName(names: []const ?[]const u8, function: usize) []const u8 {
    if (function >= names.len) return text_name;
    return names[function] orelse text_name;
}

// NOTE: `names` holds the section of each function, in the order of `input.functions`.
pub fn arrange(
    arena: std.mem.Allocator,
    input: Input,
    names: []const ?[]const u8,
    padding: u8,
) error{ OutOfMemory, OutputTooLarge, InvalidCodeSection }!Layout {
    var by_name: std.StringArrayHashMapUnmanaged(void) = .empty;
    try by_name.put(arena, text_name, {});
    for (input.functions, 0..) |function, index| {
        if (function.size != 0) try by_name.put(arena, sectionName(names, index), {});
    }

    const sections = try arena.alloc(Section, by_name.count());
    for (sections, by_name.keys()) |*section, name| {
        section.* = .{ .name = name };
    }
    sections[0].index = section_index.text;
    sections[0].rela_index = section_index.rela_text;

    var layout = Layout{
        .sections = sections,
        .text = input.text,
        .functions = input.functions,
        .relocs = input.relocs,
        .traps = input.traps,
        .debug_lines = input.debug_lines,
        .debug = input.debug,
    };
    if (sections.len == 1) {
        sections[0].size = std.math.cast(u32, input.text.len) orelse return error.OutputTooLarge;
        sections[0].reloc_count = input.relocs.len;
        return layout;
    }

    try placeCode(arena, &layout, input, names, &by_name, padding);
    try moveReferences(arena, &layout, input);
    return layout;
}

fn placeCode(
    arena: std.mem.Allocator,
    layout: *Layout,
    input: Input,
    names: []const ?[]const u8,
    by_name: *const std.StringArrayHashMapUnmanaged(void),
    padding: u8,
) !void {
    var text: std.ArrayList(u8) = .empty;
    var moves: std.ArrayList(Move) = .empty;
    const functions = try arena.dupe(FunctionInfo, input.functions);
    for (layout.sections) |*section| {
        try text.appendNTimes(arena, padding, std.mem.alignForward(usize, text.items.len, alignment) - text.items.len);
        section.start = std.math.cast(u32, text.items.len) orelse return error.OutputTooLarge;

        for (input.functions, functions, 0..) |function, *placed, index| {
            if (function.size == 0 or by_name.getIndex(sectionName(names, index)).? != by_name.getIndex(section.name).?) {
                continue;
            }
            while (text.items.len % alignment != function.offset % alignment) {
                try text.append(arena, padding);
            }
            placed.offset = std.math.cast(u32, text.items.len) orelse return error.OutputTooLarge;
            try text.appendSlice(arena, input.text[function.offset..][0..function.size]);
            try moves.append(arena, .{ .from = function.offset, .to = placed.offset, .size = function.size });
        }
        section.size = std.math.cast(u32, text.items.len - section.start) orelse return error.OutputTooLarge;
    }

    std.mem.sort(Move, moves.items, {}, movesFromLess);
    layout.text = text.items;
    layout.functions = functions;
    layout.moves = moves.items;
}

fn movesFromLess(_: void, a: Move, b: Move) bool {
    return a.from < b.from;
}

fn relocLess(_: void, a: Reloc, b: Reloc) bool {
    return a.offset < b.offset;
}

fn moveReferences(arena: std.mem.Allocator, layout: *Layout, input: Input) !void {
    const relocs = try arena.dupe(Reloc, input.relocs);
    for (relocs) |*reloc| {
        reloc.offset = try layout.moved(reloc.offset);
        if (reloc.anchor) |anchor| reloc.anchor = try layout.moved(anchor);
    }
    // NOTE: the sections follow one another in `text`, so this also groups them.
    std.mem.sort(Reloc, relocs, {}, relocLess);
    for (relocs) |reloc| {
        const section = &layout.sections[layout.locate(reloc.offset).section - layout.sections.ptr];
        section.reloc_count += 1;
    }
    var first: usize = 0;
    for (layout.sections) |*section| {
        section.first_reloc = first;
        first += section.reloc_count;
    }

    const traps = try arena.dupe(TrapInfo, input.traps);
    for (traps) |*trap| {
        trap.offset = try layout.moved(trap.offset);
    }

    var lines: std.ArrayList(DebugLine) = .empty;
    for (input.debug_lines) |line| {
        var placed = line;
        placed.offset = movedBy(layout.moves, line.offset) orelse continue;
        try lines.append(arena, placed);
    }

    const functions = try arena.dupe(object_types.DebugFunction, input.debug.functions);
    for (functions) |*function| {
        // NOTE: a function with no code has no place to move to.
        function.offset = movedBy(layout.moves, function.offset) orelse function.offset;
    }

    layout.relocs = relocs;
    layout.traps = traps;
    layout.debug_lines = lines.items;
    layout.debug.functions = functions;
}
