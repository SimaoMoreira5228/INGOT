const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const binary = @import("../../../src/ir/binary/mod.zig");
const object = @import("../../../src/emit/mod.zig");

const alloc = std.testing.allocator;

const source =
    \\module @m {
    \\func @plain(%x: i32) -> i32 {
    \\entry:
    \\  ret %x
    \\}
    \\func @checked(%x: i32) -> i32 section "apart" {
    \\entry:
    \\  %r = add.trap.s.i32 %x, %x, trap 7
    \\  %s = call.i32 @plain(%r)
    \\  ret %s
    \\}
    \\}
;

const Header = extern struct {
    name: u32,
    kind: u32,
    flags: u64,
    address: u64,
    offset: u64,
    size: u64,
    link: u32,
    info: u32,
    alignment: u64,
    entry_size: u64,
};

fn read(comptime T: type, bytes: []const u8, offset: u64) T {
    return std.mem.bytesToValue(T, bytes[@intCast(offset)..][0..@sizeOf(T)]);
}

fn headerAt(bytes: []const u8, index: u64) Header {
    return read(Header, bytes, read(u64, bytes, 40) + index * @sizeOf(Header));
}

fn sectionNamed(bytes: []const u8, name: []const u8) ?u16 {
    const names = headerAt(bytes, read(u16, bytes, 62));
    for (0..read(u16, bytes, 60)) |index| {
        const start: usize = @intCast(names.offset + headerAt(bytes, index).name);
        if (std.mem.eql(u8, std.mem.sliceTo(bytes[start..], 0), name)) return @intCast(index);
    }
    return null;
}

// NOTE: the section that the symbol of a relocation entry belongs to.
fn targetSection(bytes: []const u8, relocations: u16, entry: u64) u16 {
    const table = headerAt(bytes, relocations);
    const info = read(u64, bytes, table.offset + entry * 24 + 8);
    const symbols = headerAt(bytes, table.link);
    return read(u16, bytes, symbols.offset + (info >> 32) * 24 + 6);
}

test "a function's section holds its code, relocations, traps and unwind entry" {
    for ([_]object.Arch{ .x86_64, .aarch64, .riscv64 }) |arch| {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const module = try text.parseModule(alloc, &ctx, source);
        const bytes = try object.emitObjectBytesForArch(alloc, module, .{ .opt_level = 0, .debug_info = true }, arch);
        defer alloc.free(bytes);

        const main = sectionNamed(bytes, ".text").?;
        const apart = sectionNamed(bytes, "apart").?;
        try std.testing.expect(headerAt(bytes, apart).size != 0);
        try std.testing.expect(sectionNamed(bytes, ".relaapart") != null);
        try std.testing.expectEqual(apart, targetSection(bytes, sectionNamed(bytes, ".rela.ingot_traps").?, 0));

        // NOTE: one unwind entry for each function, in the order they were given.
        const unwind = sectionNamed(bytes, ".rela.eh_frame").?;
        try std.testing.expectEqual(main, targetSection(bytes, unwind, 0));
        try std.testing.expectEqual(apart, targetSection(bytes, unwind, 1));
    }
}

test "a function's section survives the text and binary formats" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    const bytes = try binary.encodeModule(alloc, module);
    defer alloc.free(bytes);

    var other = try ir.Context.init(alloc);
    defer other.deinit();
    const decoded = try binary.decodeModule(alloc, &other, bytes);
    try std.testing.expectEqualStrings("apart", decoded.findFunction("checked").?.section.?);
    try std.testing.expectEqual(null, decoded.findFunction("plain").?.section);

    const printed = try text.printModule(alloc, decoded);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "section \"apart\"") != null);
}
