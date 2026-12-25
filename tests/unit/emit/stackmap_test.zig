const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const object = @import("../../../src/emit/mod.zig");
const stackmap = @import("../../../src/runtime/stackmap.zig");
const x86_codegen = @import("../../../src/backend/x86_64/mod.zig");

const alloc = std.testing.allocator;
const Arch = object.Arch;

const gc_source =
    \\gcstrategy "toy" {
    \\  poll: @ingot_gc_poll
    \\  load: @ingot_gc_load_barrier when @ingot_gc_load_barrier_active
    \\  store: @ingot_gc_store_barrier when @ingot_gc_store_barrier_active
    \\}
    \\func @collect(%p: ref, %q: ref, %n: i64) -> ref gc "toy" {
    \\entry:
    \\  %v = call.i64 @ext_call(%n)
    \\  safepoint.poll
    \\  call.void @touch_ref(%p, %q)
    \\  %r = call.ref @make_ref(%p)
    \\  ret %r
    \\}
    \\
;

const plain_source =
    \\func @plain(%x: i64) -> i64 {
    \\entry:
    \\  %a = add.i64 %x, 1
    \\  ret %a
    \\}
    \\
;

const Section = struct {
    section_type: u32,
    flags: u64,
    offset: usize,
    size: usize,
    addralign: u64,
    bytes: []const u8,
};

fn readU16(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn readU32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn readU64(bytes: []const u8, offset: usize) u64 {
    return std.mem.readInt(u64, bytes[offset..][0..8], .little);
}

fn findSection(bytes: []const u8, name: []const u8) ?Section {
    if (bytes.len < 64) return null;
    const shoff: usize = @intCast(readU64(bytes, 40));
    const count: usize = readU16(bytes, 60);
    const shstrndx: usize = readU16(bytes, 62);
    if (shstrndx >= count) return null;
    const shstr_header = shoff + shstrndx * 64;
    const shstr_offset: usize = @intCast(readU64(bytes, shstr_header + 24));
    const shstr_size: usize = @intCast(readU64(bytes, shstr_header + 32));
    if (shstr_offset + shstr_size > bytes.len) return null;
    const shstr = bytes[shstr_offset..][0..shstr_size];

    for (0..count) |index| {
        const header = shoff + index * 64;
        if (header + 64 > bytes.len) return null;
        const name_off: usize = readU32(bytes, header);
        if (name_off >= shstr.len) continue;
        const end = std.mem.indexOfScalarPos(u8, shstr, name_off, 0) orelse continue;
        if (!std.mem.eql(u8, shstr[name_off..end], name)) continue;
        const section_offset: usize = @intCast(readU64(bytes, header + 24));
        const section_size: usize = @intCast(readU64(bytes, header + 32));
        if (section_offset + section_size > bytes.len) return null;
        return .{
            .section_type = readU32(bytes, header + 4),
            .flags = readU64(bytes, header + 8),
            .offset = section_offset,
            .size = section_size,
            .addralign = readU64(bytes, header + 48),
            .bytes = bytes[section_offset..][0..section_size],
        };
    }
    return null;
}

const stackmap_address: u64 = 0x10000;

const LinkedSection = struct {
    bytes: []u8,
};

fn linkSection(object_bytes: []const u8, name: []const u8) !LinkedSection {
    const section = findSection(object_bytes, name).?;
    var rela_name_buffer: [64]u8 = undefined;
    const rela_name = try std.fmt.bufPrint(&rela_name_buffer, ".rela{s}", .{name});
    const rela = findSection(object_bytes, rela_name).?;

    const image = try alloc.dupe(u8, section.bytes);
    var offset: usize = 0;
    while (offset < rela.bytes.len) : (offset += 24) {
        const position = readU64(rela.bytes, offset);
        const addend: i64 = @bitCast(readU64(rela.bytes, offset + 16));
        const value = addend - @as(i64, @intCast(stackmap_address + position));
        std.mem.writeInt(i32, image[@intCast(position)..][0..4], @intCast(value), .little);
    }
    return .{ .bytes = image };
}

fn readWord(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

test "elf objects emit decodable stackmaps for all targets" {
    for ([_]Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const module = try text.parseModule(alloc, &ctx, gc_source);
        const bytes = try object.emitObjectBytesForArch(alloc, module, .{ .opt_level = 1 }, arch);
        defer alloc.free(bytes);

        const text_section = findSection(bytes, ".text").?;
        const stackmap_section = findSection(bytes, "ingot_stackmaps").?;
        try std.testing.expectEqual(@as(u32, 1), stackmap_section.section_type);
        try std.testing.expectEqual(@as(u64, 0x2), stackmap_section.flags);
        try std.testing.expect(stackmap_section.addralign >= 4);
        try std.testing.expectEqual(@as(usize, 0), stackmap_section.offset % 8);

        const image = try linkSection(bytes, "ingot_stackmaps");
        defer alloc.free(image.bytes);
        const decoded = try stackmap.decode(alloc, image.bytes, .{ .linked = stackmap_address });
        defer decoded.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 4), decoded.entries.len);

        const expected_root_counts = [_]usize{ 2, 2, 1, 0 };
        for (decoded.entries, expected_root_counts, 0..) |entry, root_count, index| {
            try std.testing.expect(entry.code_address > 0);
            try std.testing.expect(entry.code_address <= text_section.bytes.len);
            try std.testing.expect(entry.frame_size > 0);
            try std.testing.expectEqual(root_count, entry.roots.len);
            for (entry.roots) |root| {
                try std.testing.expect(root >= 0);
                try std.testing.expect(@as(u32, @intCast(root)) < entry.frame_size);
            }
            if (entry.roots.len > 1) {
                try std.testing.expect(entry.roots[0] <= entry.roots[1]);
            }
            const offset: usize = @intCast(entry.code_address);
            switch (arch) {
                .x86_64 => {
                    try std.testing.expect(offset >= 5);
                    try std.testing.expectEqual(@as(u8, 0xE8), text_section.bytes[offset - 5]);
                },
                .aarch64 => {
                    try std.testing.expect(offset >= 4);
                    const word = readWord(text_section.bytes, offset - 4);
                    try std.testing.expectEqual(@as(u32, 0x25), (word >> 26) & 0x3f);
                },
                .riscv64 => {
                    try std.testing.expect(offset >= 4);
                    const word = readWord(text_section.bytes, offset - 4);
                    try std.testing.expectEqual(@as(u32, 0x67), word & 0x7f);
                },
            }
            if (index > 0) {
                try std.testing.expect(decoded.entries[index - 1].code_address < entry.code_address);
            }
        }
    }
}

test "nogc calls are not safepoints on any target" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const source =
        \\gcstrategy "toy" {
        \\}
        \\func @quiet(%p: ref, %x: i64) -> ref gc "toy" {
        \\entry:
        \\  %y = call.i64 nogc @helper(%x)
        \\  %z = call.i64 nogc @helper(%y)
        \\  ret %p
        \\}
    ;
    const module = try text.parseModule(alloc, &ctx, source);
    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "call.i64 nogc @helper") != null);

    for ([_]object.Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        const bytes = try object.emitObjectBytesForArch(alloc, module, .{}, arch);
        defer alloc.free(bytes);
        try std.testing.expect(findSection(bytes, "ingot_stackmaps") == null);
    }
}

test "non-gc objects omit the stackmap section" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, plain_source);
    const bytes = try object.emitObjectBytes(alloc, module, .{});
    defer alloc.free(bytes);
    try std.testing.expect(findSection(bytes, ".text") != null);
    try std.testing.expect(findSection(bytes, "ingot_stackmaps") == null);
}

test "compiled module exposes encoded stackmaps" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, gc_source);
    const compiled = try x86_codegen.compileModule(alloc, module, .{ .opt_level = 1 });
    defer {
        alloc.free(compiled.text);
        alloc.free(compiled.functions);
        alloc.free(compiled.relocs);
        alloc.free(compiled.data);
        alloc.free(compiled.globals);
        alloc.free(compiled.traps);
        if (compiled.stackmaps.len > 0) alloc.free(compiled.stackmaps);
    }
    try std.testing.expect(compiled.stackmaps.len > 0);
    const decoded = try stackmap.decode(alloc, compiled.stackmaps, .compiled);
    defer decoded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 4), decoded.entries.len);
}

const derived_gc_source =
    \\gcstrategy "toy" {
    \\  poll: @ingot_gc_poll
    \\  load: @ingot_gc_load_barrier when @ingot_gc_load_barrier_active
    \\  store: @ingot_gc_store_barrier when @ingot_gc_store_barrier_active
    \\}
    \\func @derive_roots(%base: ref) -> ref gc "toy" {
    \\entry:
    \\  %off = const.i64 8
    \\  %d1 = ref.derive %base, %off
    \\  %d2 = ref.derive %d1, %off
    \\  safepoint.poll
    \\  ret %d2
    \\}
    \\
;

const barrier_source =
    \\gcstrategy "toy" {
    \\  poll: @ingot_gc_poll
    \\  load: @ingot_gc_load_barrier when @ingot_gc_load_barrier_active
    \\  store: @ingot_gc_store_barrier when @ingot_gc_store_barrier_active
    \\}
    \\func @barrier_user(%p: ref) -> ref gc "toy" {
    \\entry:
    \\  %slot = alloca.ref, align 8
    \\  gc.store_ref %slot, %p
    \\  %r = gc.load_ref %slot
    \\  safepoint.poll
    \\  ret %r
    \\}
    \\
;

test "elf stackmaps encode derived root slot pairs for all targets" {
    for ([_]Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const module = try text.parseModule(alloc, &ctx, derived_gc_source);
        const bytes = try object.emitObjectBytesForArch(alloc, module, .{}, arch);
        defer alloc.free(bytes);

        const image = try linkSection(bytes, "ingot_stackmaps");
        defer alloc.free(image.bytes);
        const decoded = try stackmap.decode(alloc, image.bytes, .{ .linked = stackmap_address });
        defer decoded.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), decoded.entries.len);

        const entry = decoded.entries[0];
        try std.testing.expect(entry.frame_size > 0);
        try std.testing.expectEqual(@as(usize, 3), entry.roots.len);
        try std.testing.expectEqual(@as(usize, 2), entry.derived.len);
        for (entry.roots) |slot| {
            try std.testing.expect(slot >= 0);
            try std.testing.expect(@as(u32, @intCast(slot)) < entry.frame_size);
        }
        for (entry.derived) |pair| {
            try std.testing.expect(pair.derived_slot >= 0);
            try std.testing.expect(pair.base_slot >= 0);
            try std.testing.expect(@as(u32, @intCast(pair.derived_slot)) < entry.frame_size);
            try std.testing.expect(@as(u32, @intCast(pair.base_slot)) < entry.frame_size);
            var derived_in_roots = false;
            var base_in_roots = false;
            for (entry.roots) |slot| {
                if (slot == pair.derived_slot) derived_in_roots = true;
                if (slot == pair.base_slot) base_in_roots = true;
            }
            try std.testing.expect(derived_in_roots and base_in_roots);
        }
    }
}

const barrier_live_source =
    \\gcstrategy "toy" {
    \\  poll: @ingot_gc_poll
    \\  load: @ingot_gc_load_barrier when @ingot_gc_load_barrier_active
    \\  store: @ingot_gc_store_barrier when @ingot_gc_store_barrier_active
    \\}
    \\func @barrier_live(%p: ref) -> ref gc "toy" {
    \\entry:
    \\  %slot = alloca.ref, align 8
    \\  gc.store_ref %slot, %p
    \\  %r = gc.load_ref %slot
    \\  call.void @touch_ref(%p)
    \\  ret %r
    \\}
    \\
;

test "elf stackmaps include live roots at barrier slow paths" {
    for ([_]Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const module = try text.parseModule(alloc, &ctx, barrier_live_source);
        const bytes = try object.emitObjectBytesForArch(alloc, module, .{}, arch);
        defer alloc.free(bytes);

        const image = try linkSection(bytes, "ingot_stackmaps");
        defer alloc.free(image.bytes);
        const decoded = try stackmap.decode(alloc, image.bytes, .{ .linked = stackmap_address });
        defer decoded.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 3), decoded.entries.len);
        for (decoded.entries) |entry| {
            try std.testing.expectEqual(@as(usize, 1), entry.roots.len);
            try std.testing.expectEqual(@as(usize, 0), entry.derived.len);
            try std.testing.expect(entry.roots[0] >= 0);
            try std.testing.expect(@as(u32, @intCast(entry.roots[0])) < entry.frame_size);
        }
    }
}

test "gc barriers emit runtime symbol relocations for all targets" {
    const names = [_][]const u8{
        "ingot_gc_load_barrier_active",
        "ingot_gc_load_barrier",
        "ingot_gc_store_barrier_active",
        "ingot_gc_store_barrier",
    };

    for ([_]Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const module = try text.parseModule(alloc, &ctx, barrier_source);
        const compiled = try object.compileModuleForArch(alloc, module, .{}, arch);
        defer {
            alloc.free(compiled.text);
            alloc.free(compiled.functions);
            alloc.free(compiled.relocs);
            alloc.free(compiled.data);
            alloc.free(compiled.globals);
            alloc.free(compiled.traps);
            if (compiled.debug_lines.len > 0) alloc.free(compiled.debug_lines);
            if (compiled.source_files.len > 0) {
                for (compiled.source_files) |path| alloc.free(path);
                alloc.free(compiled.source_files);
            }
            const debug_info = @import("../../../src/emit/dwarf/debug_info.zig");
            debug_info.freeDebug(alloc, &compiled.debug);
            if (compiled.stackmaps.len > 0) alloc.free(compiled.stackmaps);
        }

        for (names) |symbol| {
            var found = false;
            for (compiled.relocs) |reloc| {
                if (std.mem.eql(u8, reloc.symbol, symbol)) {
                    found = true;
                    break;
                }
            }
            try std.testing.expect(found);
        }

        const decoded = try stackmap.decode(alloc, compiled.stackmaps, .compiled);
        defer decoded.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 3), decoded.entries.len);
        for (decoded.entries, 0..) |entry, index| {
            try std.testing.expect(entry.code_address > 0);
            try std.testing.expect(entry.code_address <= compiled.text.len);
            try std.testing.expect(entry.frame_size > 0);
            if (index > 0) {
                try std.testing.expect(decoded.entries[index - 1].code_address < entry.code_address);
            }
        }
        try std.testing.expectEqual(@as(usize, 0), decoded.entries[0].roots.len);
        try std.testing.expectEqual(@as(usize, 0), decoded.entries[1].roots.len);
        try std.testing.expectEqual(@as(usize, 1), decoded.entries[2].roots.len);
    }
}
