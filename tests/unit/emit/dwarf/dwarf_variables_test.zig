const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const object = @import("../../../../src/emit/mod.zig");
const object_types = @import("../../../../src/emit/types.zig");

const vars_source =
    \\file @0 "src/vars.c"
    \\func @simple(%sa: i64, %sb: i64) -> i64 {
    \\entry:
    \\  %st = add.i64 %sa, %sb, loc 0:4:3
    \\  ret %st, loc 0:5:3
    \\}
    \\func @helper(%hx: i64) -> i64 {
    \\entry:
    \\  %hr = add.i64 %hx, %hx, loc 0:8:3
    \\  ret %hr, loc 0:9:3
    \\}
    \\func @pressure(%pa: i64, %pb: i64) -> i64 {
    \\entry:
    \\  %pv0 = add.i64 %pa, %pb, loc 0:12:3
    \\  %pv1 = add.i64 %pv0, %pa, loc 0:13:3
    \\  %pv2 = add.i64 %pv1, %pb, loc 0:14:3
    \\  %pv3 = add.i64 %pv2, %pa, loc 0:15:3
    \\  %pv4 = add.i64 %pv3, %pb, loc 0:16:3
    \\  %pv5 = add.i64 %pv4, %pa, loc 0:17:3
    \\  %pv6 = add.i64 %pv5, %pb, loc 0:18:3
    \\  %pv7 = add.i64 %pv6, %pa, loc 0:19:3
    \\  %pv8 = add.i64 %pv7, %pb, loc 0:20:3
    \\  %pv9 = add.i64 %pv8, %pa, loc 0:21:3
    \\  %pv10 = add.i64 %pv9, %pb, loc 0:22:3
    \\  %pv11 = add.i64 %pv10, %pa, loc 0:23:3
    \\  %pv12 = add.i64 %pv11, %pb, loc 0:24:3
    \\  %pcall = call.i64 @helper(%pv0), loc 0:25:3
    \\  %ps0 = add.i64 %pv0, %pcall, loc 0:26:3
    \\  %ps1 = add.i64 %ps0, %pv1, loc 0:27:3
    \\  %ps2 = add.i64 %ps1, %pv2, loc 0:28:3
    \\  %ps3 = add.i64 %ps2, %pv3, loc 0:29:3
    \\  %ps4 = add.i64 %ps3, %pv4, loc 0:30:3
    \\  %ps5 = add.i64 %ps4, %pv5, loc 0:31:3
    \\  %ps6 = add.i64 %ps5, %pv6, loc 0:32:3
    \\  %ps7 = add.i64 %ps6, %pv7, loc 0:33:3
    \\  %ps8 = add.i64 %ps7, %pv8, loc 0:34:3
    \\  %ps9 = add.i64 %ps8, %pv9, loc 0:35:3
    \\  %ps10 = add.i64 %ps9, %pv10, loc 0:36:3
    \\  %ps11 = add.i64 %ps10, %pv11, loc 0:37:3
    \\  %ps12 = add.i64 %ps11, %pv12, loc 0:38:3
    \\  ret %ps12, loc 0:39:3
    \\}
    \\func @floats(%fpa: f64, %fpb: f64) -> f64 {
    \\entry:
    \\  %fpr = fadd.f64 %fpa, %fpb, loc 0:42:3
    \\  ret %fpr, loc 0:43:3
    \\}
    \\
;

const fallback_source =
    \\file @0 "src/fallback.c"
    \\func @fallback(%fp: ptr, %fx: i64) -> i64 {
    \\entry:
    \\  check.null %fp, trap 3, loc 0:4:3
    \\  %fr = add.i64 %fx, %fx, loc 0:5:3
    \\  ret %fr, loc 0:6:3
    \\}
    \\
;

const dw_tag_formal_parameter: u64 = 0x05;
const dw_tag_subprogram: u64 = 0x2e;
const dw_tag_variable: u64 = 0x34;

const dw_at_location: u64 = 0x02;
const dw_at_name: u64 = 0x03;
const dw_at_frame_base: u64 = 0x40;

const dw_form_addr: u64 = 0x01;
const dw_form_data2: u64 = 0x05;
const dw_form_data8: u64 = 0x07;
const dw_form_data1: u64 = 0x0b;
const dw_form_strp: u64 = 0x0e;
const dw_form_udata: u64 = 0x0f;
const dw_form_ref4: u64 = 0x13;
const dw_form_sec_offset: u64 = 0x17;
const dw_form_exprloc: u64 = 0x18;
const dw_form_flag_present: u64 = 0x19;

const dw_op_regx: u8 = 0x90;
const dw_op_fbreg: u8 = 0x91;
const dw_op_call_frame_cfa: u8 = 0x9c;

fn toolAvailable(io: std.Io, argv: []const []const u8) !bool {
    const result = std.process.run(std.testing.allocator, io, .{ .argv = argv }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    return result.term.success();
}

fn runTool(alloc: std.mem.Allocator, io: std.Io, argv: []const []const u8) ![]u8 {
    const result = try std.process.run(alloc, io, .{ .argv = argv });
    defer alloc.free(result.stderr);
    if (!result.term.success()) {
        alloc.free(result.stdout);
        return error.TestUnexpectedResult;
    }
    return result.stdout;
}

fn sectionName(bytes: []const u8, index: usize) []const u8 {
    const shoff: usize = @intCast(std.mem.readInt(u64, bytes[40..][0..8], .little));
    const shstrndx: usize = std.mem.readInt(u16, bytes[62..][0..2], .little);
    const name_off = std.mem.readInt(u32, bytes[shoff + index * 64 ..][0..4], .little);
    const strings_off: usize = @intCast(std.mem.readInt(u64, bytes[shoff + shstrndx * 64 + 24 ..][0..8], .little));
    const start = strings_off + name_off;
    const end = std.mem.indexOfScalarPos(u8, bytes, start, 0).?;
    return bytes[start..end];
}

fn findSection(bytes: []const u8, name: []const u8) ?usize {
    const count = std.mem.readInt(u16, bytes[60..][0..2], .little);
    for (0..count) |index| {
        if (std.mem.eql(u8, sectionName(bytes, index), name)) return index;
    }
    return null;
}

fn sectionBytes(bytes: []const u8, name: []const u8) ?[]const u8 {
    const index = findSection(bytes, name) orelse return null;
    const shoff: usize = @intCast(std.mem.readInt(u64, bytes[40..][0..8], .little));
    const base = shoff + index * 64;
    const offset: usize = @intCast(std.mem.readInt(u64, bytes[base + 24 ..][0..8], .little));
    const size: usize = @intCast(std.mem.readInt(u64, bytes[base + 32 ..][0..8], .little));
    return bytes[offset..][0..size];
}

fn readUleb(bytes: []const u8, pos: *usize) !u64 {
    var value: u64 = 0;
    var shift: u6 = 0;
    while (pos.* < bytes.len) {
        const byte = bytes[pos.*];
        pos.* += 1;
        value |= @as(u64, byte & 0x7f) << shift;
        if ((byte & 0x80) == 0) return value;
        if (shift >= 56) return error.InvalidLeb;
        shift += 7;
    }
    return error.UnexpectedEnd;
}

fn readSleb(bytes: []const u8, pos: *usize) !i64 {
    var value: i64 = 0;
    var shift: u6 = 0;
    while (pos.* < bytes.len) {
        const byte = bytes[pos.*];
        pos.* += 1;
        const chunk: i64 = @intCast(byte & 0x7f);
        value |= chunk << shift;
        if ((byte & 0x80) == 0) {
            if ((byte & 0x40) != 0 and shift + 7 < 64) {
                value |= @as(i64, -1) << @intCast(shift + 7);
            }
            return value;
        }
        if (shift >= 56) return error.InvalidLeb;
        shift += 7;
    }
    return error.UnexpectedEnd;
}

const AttrDef = struct {
    attr: u64,
    form: u64,
};

const Abbrev = struct {
    tag: u64,
    children: bool,
    count: usize,
    attrs: [10]AttrDef,
};

fn parseAbbrevs(alloc: std.mem.Allocator, bytes: []const u8) !std.AutoHashMap(u64, Abbrev) {
    var table = std.AutoHashMap(u64, Abbrev).init(alloc);
    errdefer table.deinit();
    var pos: usize = 0;
    while (pos < bytes.len) {
        const code = try readUleb(bytes, &pos);
        if (code == 0) break;
        const tag = try readUleb(bytes, &pos);
        if (pos >= bytes.len) return error.UnexpectedEnd;
        const children = bytes[pos] != 0;
        pos += 1;
        var abbrev = Abbrev{
            .tag = tag,
            .children = children,
            .count = 0,
            .attrs = undefined,
        };
        while (true) {
            const attr = try readUleb(bytes, &pos);
            const form = try readUleb(bytes, &pos);
            if (attr == 0 and form == 0) break;
            if (abbrev.count >= abbrev.attrs.len) return error.TooManyAttrs;
            abbrev.attrs[abbrev.count] = .{ .attr = attr, .form = form };
            abbrev.count += 1;
        }
        try table.put(code, abbrev);
    }
    return table;
}

const Die = struct {
    tag: u64,
    name: ?[]const u8 = null,
    location: ?[]const u8 = null,
    frame_base: ?[]const u8 = null,
};

fn readU32At(bytes: []const u8, pos: usize) !u32 {
    if (pos + 4 > bytes.len) return error.UnexpectedEnd;
    return std.mem.readInt(u32, bytes[pos..][0..4], .little);
}

fn parseDies(alloc: std.mem.Allocator, obj: []const u8) ![]Die {
    const info = sectionBytes(obj, ".debug_info") orelse return error.MissingSection;
    const abbrev_bytes = sectionBytes(obj, ".debug_abbrev") orelse return error.MissingSection;
    const strings = sectionBytes(obj, ".debug_str") orelse return error.MissingSection;
    var abbrevs = try parseAbbrevs(alloc, abbrev_bytes);
    defer abbrevs.deinit();

    var dies: std.ArrayList(Die) = .empty;
    errdefer dies.deinit(alloc);
    const unit_end: usize = 4 + try readU32At(info, 0);
    if (unit_end > info.len) return error.InvalidUnit;
    var pos: usize = 12;
    var depth: u32 = 0;
    while (pos < unit_end) {
        const code = try readUleb(info, &pos);
        if (code == 0) {
            if (depth == 0) break;
            depth -= 1;
            continue;
        }
        const abbrev = abbrevs.get(code) orelse return error.InvalidAbbrev;
        var die = Die{ .tag = abbrev.tag };
        for (abbrev.attrs[0..abbrev.count]) |def| {
            if ((def.attr == dw_at_location or def.attr == dw_at_frame_base) and def.form != dw_form_exprloc) {
                return error.UnexpectedForm;
            }
            switch (def.form) {
                dw_form_addr, dw_form_data8 => pos += 8,
                dw_form_data2 => pos += 2,
                dw_form_data1 => pos += 1,
                dw_form_ref4, dw_form_sec_offset => pos += 4,
                dw_form_flag_present => {},
                dw_form_udata => _ = try readUleb(info, &pos),
                dw_form_strp => {
                    const offset: usize = @intCast(try readU32At(info, pos));
                    pos += 4;
                    if (def.attr == dw_at_name) {
                        if (offset >= strings.len) return error.InvalidString;
                        const stop = std.mem.indexOfScalarPos(u8, strings, offset, 0) orelse strings.len;
                        die.name = strings[offset..stop];
                    }
                },
                dw_form_exprloc => {
                    const length: usize = @intCast(try readUleb(info, &pos));
                    if (pos + length > info.len) return error.UnexpectedEnd;
                    const expr = info[pos..][0..length];
                    pos += length;
                    if (def.attr == dw_at_location) die.location = expr;
                    if (def.attr == dw_at_frame_base) die.frame_base = expr;
                },
                else => return error.UnsupportedForm,
            }
            if (pos > unit_end) return error.UnexpectedEnd;
        }
        try dies.append(alloc, die);
        if (abbrev.children) depth += 1;
    }
    return try dies.toOwnedSlice(alloc);
}

const DecodedLocation = union(enum) {
    reg: u16,
    frame_offset: i64,
};

fn decodeLocation(expr: []const u8) !DecodedLocation {
    if (expr.len == 0) return error.EmptyLocation;
    if (expr.len == 1 and expr[0] >= 0x50 and expr[0] <= 0x6f) {
        return .{ .reg = expr[0] - 0x50 };
    }
    var pos: usize = 1;
    if (expr[0] == dw_op_regx) {
        const reg = try readUleb(expr, &pos);
        if (pos != expr.len) return error.TrailingLocation;
        if (reg > std.math.maxInt(u16)) return error.InvalidRegister;
        return .{ .reg = @intCast(reg) };
    }
    if (expr[0] == dw_op_fbreg) {
        const offset = try readSleb(expr, &pos);
        if (pos != expr.len) return error.TrailingLocation;
        return .{ .frame_offset = offset };
    }
    return error.UnexpectedOpcode;
}

fn findDie(dies: []const Die, tag: u64, name: []const u8) ?Die {
    for (dies) |die| {
        if (die.tag != tag) continue;
        const die_name = die.name orelse continue;
        if (std.mem.eql(u8, die_name, name)) return die;
    }
    return null;
}

fn expectLocation(
    dies: []const Die,
    tag: u64,
    name: []const u8,
    expected: object_types.DebugLocation,
    expected_expr: ?[]const u8,
) !void {
    const die = findDie(dies, tag, name) orelse return error.TestUnexpectedResult;
    const expr = die.location orelse return error.TestUnexpectedResult;
    if (expected_expr) |raw| {
        try std.testing.expectEqualSlices(u8, raw, expr);
    }
    const decoded = try decodeLocation(expr);
    switch (expected) {
        .reg => |wanted| switch (decoded) {
            .reg => |got| try std.testing.expectEqual(wanted, got),
            else => return error.TestUnexpectedResult,
        },
        .frame_offset => |wanted| switch (decoded) {
            .frame_offset => |got| try std.testing.expectEqual(wanted, got),
            else => return error.TestUnexpectedResult,
        },
        .none => return error.TestUnexpectedResult,
    }
}

fn expectFrameBase(dies: []const Die, name: []const u8, expected: bool) !void {
    const die = findDie(dies, dw_tag_subprogram, name) orelse return error.TestUnexpectedResult;
    if (!expected) {
        try std.testing.expect(die.frame_base == null);
        return;
    }
    const expr = die.frame_base orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(u8, &[_]u8{dw_op_call_frame_cfa}, expr);
}

fn checkExternalTools(alloc: std.mem.Allocator, io: std.Io, obj: []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "debug.o", .data = obj });
    const object_path = try tmp.dir.realPathFileAlloc(io, "debug.o", alloc);
    defer alloc.free(object_path);

    if (try toolAvailable(io, &.{ "readelf", "--version" })) {
        const info = try runTool(alloc, io, &.{ "readelf", "--debug-dump=info", object_path });
        defer alloc.free(info);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_AT_location") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_AT_frame_base") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_OP_fbreg") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_OP_call_frame_cfa") != null);
    }

    if (try toolAvailable(io, &.{ "llvm-dwarfdump", "--version" })) {
        const info = try runTool(alloc, io, &.{ "llvm-dwarfdump", "--debug-info", object_path });
        defer alloc.free(info);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_AT_location") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_AT_frame_base") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_OP_fbreg") != null);
        try std.testing.expect(std.mem.indexOf(u8, info, "DW_OP_call_frame_cfa") != null);

        const verify = try runTool(alloc, io, &.{ "llvm-dwarfdump", "--verify", object_path });
        defer alloc.free(verify);
        try std.testing.expect(std.mem.indexOf(u8, verify, "No errors.") != null);
    }
}

test "debug variable locations encode registers and CFA offsets on all targets" {
    const alloc = std.testing.allocator;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, vars_source);

    const cases = [_]struct {
        arch: object_types.Arch,
        simple_sa: u16,
        simple_sb: u16,
        simple_st: u16,
        pressure_pa: object_types.DebugLocation,
        pressure_pa_expr: []const u8,
        pressure_pb: object_types.DebugLocation,
        pressure_pv0: object_types.DebugLocation,
        pressure_pv1: u16,
        pressure_pcall: u16,
        float_fpa: u16,
        float_fpa_expr: []const u8,
        float_fpb: u16,
        float_fpr: u16,
    }{
        .{
            .arch = .x86_64,
            .simple_sa = 11,
            .simple_sb = 10,
            .simple_st = 11,
            .pressure_pa = .{ .frame_offset = -128 },
            .pressure_pa_expr = &.{ 0x91, 0x80, 0x7f },
            .pressure_pb = .{ .frame_offset = -120 },
            .pressure_pv0 = .{ .frame_offset = -112 },
            .pressure_pv1 = 13,
            .pressure_pcall = 10,
            .float_fpa = 26,
            .float_fpa_expr = &.{0x6a},
            .float_fpb = 25,
            .float_fpr = 26,
        },
        .{
            .arch = .aarch64,
            .simple_sa = 9,
            .simple_sb = 10,
            .simple_st = 9,
            .pressure_pa = .{ .frame_offset = -128 },
            .pressure_pa_expr = &.{ 0x91, 0x80, 0x7f },
            .pressure_pb = .{ .frame_offset = -120 },
            .pressure_pv0 = .{ .frame_offset = -112 },
            .pressure_pv1 = 22,
            .pressure_pcall = 10,
            .float_fpa = 81,
            .float_fpa_expr = &.{ 0x90, 0x51 },
            .float_fpb = 80,
            .float_fpr = 81,
        },
        .{
            .arch = .riscv64,
            .simple_sa = 29,
            .simple_sb = 28,
            .simple_st = 29,
            .pressure_pa = .{ .reg = 9 },
            .pressure_pa_expr = &.{0x59},
            .pressure_pb = .{ .frame_offset = -128 },
            .pressure_pv0 = .{ .frame_offset = -120 },
            .pressure_pv1 = 20,
            .pressure_pcall = 28,
            .float_fpa = 35,
            .float_fpa_expr = &.{ 0x90, 0x23 },
            .float_fpb = 34,
            .float_fpr = 35,
        },
    };

    for (cases) |case| {
        const plain = try object.emitObjectBytesForArchFormat(alloc, module, .{}, case.arch, .elf);
        defer alloc.free(plain);
        const debug = try object.emitObjectBytesForArchFormat(
            alloc,
            module,
            .{ .debug_info = true },
            case.arch,
            .elf,
        );
        defer alloc.free(debug);

        try std.testing.expectEqualSlices(u8, sectionBytes(plain, ".text").?, sectionBytes(debug, ".text").?);
        try std.testing.expect(findSection(plain, ".debug_info") == null);
        try std.testing.expect(findSection(plain, ".debug_abbrev") == null);
        try std.testing.expect(findSection(plain, ".debug_str") == null);
        try std.testing.expect(findSection(debug, ".debug_info") != null);
        try std.testing.expect(findSection(debug, ".debug_abbrev") != null);
        try std.testing.expect(findSection(debug, ".debug_str") != null);

        const dies = try parseDies(alloc, debug);
        defer alloc.free(dies);

        try expectFrameBase(dies, "simple", false);
        try expectFrameBase(dies, "pressure", true);
        try expectFrameBase(dies, "floats", false);

        try expectLocation(dies, dw_tag_formal_parameter, "sa", .{ .reg = case.simple_sa }, null);
        try expectLocation(dies, dw_tag_formal_parameter, "sb", .{ .reg = case.simple_sb }, null);
        try expectLocation(dies, dw_tag_variable, "st", .{ .reg = case.simple_st }, null);

        try expectLocation(
            dies,
            dw_tag_formal_parameter,
            "pa",
            case.pressure_pa,
            case.pressure_pa_expr,
        );
        try expectLocation(dies, dw_tag_formal_parameter, "pb", case.pressure_pb, null);
        try expectLocation(dies, dw_tag_variable, "pv0", case.pressure_pv0, null);
        try expectLocation(dies, dw_tag_variable, "pv1", .{ .reg = case.pressure_pv1 }, null);
        try expectLocation(dies, dw_tag_variable, "pcall", .{ .reg = case.pressure_pcall }, null);

        try expectLocation(
            dies,
            dw_tag_formal_parameter,
            "fpa",
            .{ .reg = case.float_fpa },
            case.float_fpa_expr,
        );
        try expectLocation(dies, dw_tag_formal_parameter, "fpb", .{ .reg = case.float_fpb }, null);
        try expectLocation(dies, dw_tag_variable, "fpr", .{ .reg = case.float_fpr }, null);

        try checkExternalTools(alloc, std.testing.io, debug);
    }
}

test "fallback functions emit CFA-relative frame slot locations" {
    const alloc = std.testing.allocator;
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, fallback_source);

    const cases = [_]struct {
        arch: object_types.Arch,
    }{
        .{ .arch = .x86_64 },
        .{ .arch = .aarch64 },
    };

    for (cases) |case| {
        const plain = try object.emitObjectBytesForArchFormat(alloc, module, .{}, case.arch, .elf);
        defer alloc.free(plain);
        const debug = try object.emitObjectBytesForArchFormat(
            alloc,
            module,
            .{ .debug_info = true },
            case.arch,
            .elf,
        );
        defer alloc.free(debug);

        try std.testing.expectEqualSlices(u8, sectionBytes(plain, ".text").?, sectionBytes(debug, ".text").?);
        try std.testing.expect(findSection(plain, ".debug_info") == null);

        const dies = try parseDies(alloc, debug);
        defer alloc.free(dies);

        try expectFrameBase(dies, "fallback", true);
        try expectLocation(
            dies,
            dw_tag_formal_parameter,
            "fp",
            .{ .frame_offset = -24 },
            &.{ 0x91, 0x68 },
        );
        try expectLocation(
            dies,
            dw_tag_formal_parameter,
            "fx",
            .{ .frame_offset = -32 },
            &.{ 0x91, 0x60 },
        );
        try expectLocation(
            dies,
            dw_tag_variable,
            "fr",
            .{ .frame_offset = -40 },
            &.{ 0x91, 0x58 },
        );

        try checkExternalTools(alloc, std.testing.io, debug);
    }
}
