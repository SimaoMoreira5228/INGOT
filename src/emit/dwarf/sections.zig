const std = @import("std");
const object_types = @import("../types.zig");

pub const DebugRelocTarget = enum {
    text,
    debug_abbrev,
    debug_str,
    debug_line,
};

pub const DebugReloc = struct {
    offset: u32,
    target: DebugRelocTarget,
    addend: i64,
    address: bool,
};

const dw_tag_formal_parameter: u32 = 0x05;
const dw_tag_pointer_type: u32 = 0x0f;
const dw_tag_compile_unit: u32 = 0x11;
const dw_tag_base_type: u32 = 0x24;
const dw_tag_subprogram: u32 = 0x2e;
const dw_tag_variable: u32 = 0x34;

const dw_at_location: u32 = 0x02;
const dw_at_name: u32 = 0x03;
const dw_at_byte_size: u32 = 0x0b;
const dw_at_stmt_list: u32 = 0x10;
const dw_at_low_pc: u32 = 0x11;
const dw_at_high_pc: u32 = 0x12;
const dw_at_language: u32 = 0x13;
const dw_at_comp_dir: u32 = 0x1b;
const dw_at_producer: u32 = 0x25;
const dw_at_decl_column: u32 = 0x39;
const dw_at_decl_file: u32 = 0x3a;
const dw_at_decl_line: u32 = 0x3b;
const dw_at_encoding: u32 = 0x3e;
const dw_at_external: u32 = 0x3f;
const dw_at_frame_base: u32 = 0x40;
const dw_at_type: u32 = 0x49;
const dw_at_linkage_name: u32 = 0x6e;

const dw_form_addr: u32 = 0x01;
const dw_form_data2: u32 = 0x05;
const dw_form_data8: u32 = 0x07;
const dw_form_data1: u32 = 0x0b;
const dw_form_strp: u32 = 0x0e;
const dw_form_udata: u32 = 0x0f;
const dw_form_ref4: u32 = 0x13;
const dw_form_sec_offset: u32 = 0x17;
const dw_form_exprloc: u32 = 0x18;
const dw_form_flag_present: u32 = 0x19;

const dw_op_reg0: u8 = 0x50;
const dw_op_regx: u8 = 0x90;
const dw_op_fbreg: u8 = 0x91;
const dw_op_call_frame_cfa: u8 = 0x9c;

const dw_ate_float: u8 = 0x04;
const dw_ate_signed: u8 = 0x05;
const dw_ut_compile: u8 = 0x01;
const dw_lang_c99: u16 = 0x0c;
const producer: []const u8 = "INGOT 0.1.0";

fn appendU8(out: *std.ArrayList(u8), alloc: std.mem.Allocator, value: u8) !void {
    try out.append(alloc, value);
}

fn appendU16(out: *std.ArrayList(u8), alloc: std.mem.Allocator, value: u16) !void {
    var bytes: [2]u8 = undefined;
    std.mem.writeInt(u16, &bytes, value, .little);
    try out.appendSlice(alloc, &bytes);
}

fn appendU32(out: *std.ArrayList(u8), alloc: std.mem.Allocator, value: u32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    try out.appendSlice(alloc, &bytes);
}

fn appendU64(out: *std.ArrayList(u8), alloc: std.mem.Allocator, value: u64) !void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .little);
    try out.appendSlice(alloc, &bytes);
}

fn appendUleb(out: *std.ArrayList(u8), alloc: std.mem.Allocator, value: u32) !void {
    var remaining = value;
    while (true) {
        var byte: u8 = @truncate(remaining & 0x7f);
        remaining >>= 7;
        if (remaining != 0) byte |= 0x80;
        try out.append(alloc, byte);
        if (remaining == 0) break;
    }
}

fn patchU32(out: *std.ArrayList(u8), offset: usize, value: u32) void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    @memcpy(out.items[offset..][0..4], &bytes);
}

fn encodeUlebBuf(buf: []u8, value: u32) usize {
    var remaining = value;
    var len: usize = 0;
    while (true) {
        var byte: u8 = @truncate(remaining & 0x7f);
        remaining >>= 7;
        if (remaining != 0) byte |= 0x80;
        buf[len] = byte;
        len += 1;
        if (remaining == 0) break;
    }
    return len;
}

fn encodeSlebBuf(buf: []u8, value: i64) usize {
    var remaining = value;
    var len: usize = 0;
    while (true) {
        var byte: u8 = @truncate(@as(u64, @bitCast(remaining)) & 0x7f);
        remaining >>= 7;
        const sign = (byte & 0x40) != 0;
        if ((remaining == 0 and !sign) or (remaining == -1 and sign)) {
            buf[len] = byte;
            len += 1;
            break;
        }
        byte |= 0x80;
        buf[len] = byte;
        len += 1;
    }
    return len;
}

fn locationPresent(location: object_types.DebugLocation) bool {
    return switch (location) {
        .none => false,
        else => true,
    };
}

fn stackLocationPresent(location: object_types.DebugLocation) bool {
    return switch (location) {
        .frame_offset => true,
        else => false,
    };
}

fn functionUsesStack(func: *const object_types.DebugFunction) bool {
    for (func.params) |param| {
        if (stackLocationPresent(param.location)) return true;
    }
    for (func.locals) |local| {
        if (stackLocationPresent(local.location)) return true;
    }
    return false;
}

const AbbrevAttr = struct {
    attr: u32,
    form: u32,
};

const max_abbrev_attrs: usize = 10;

const AbbrevEntry = struct {
    tag: u32,
    children: bool,
    attr_count: u8,
    attrs: [max_abbrev_attrs]AbbrevAttr,
};

const AbbrevTable = struct {
    out: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    entries: std.ArrayList(AbbrevEntry) = .empty,

    fn code(self: *AbbrevTable, tag: u32, children: bool, attrs: []const AbbrevAttr) !u32 {
        if (attrs.len > max_abbrev_attrs) return error.OutputTooLarge;

        for (self.entries.items, 0..) |entry, entry_index| {
            if (entry.tag != tag or entry.children != children or entry.attr_count != attrs.len) continue;
            var matches = true;
            for (entry.attrs[0..entry.attr_count], attrs) |existing, wanted| {
                if (existing.attr != wanted.attr or existing.form != wanted.form) {
                    matches = false;
                    break;
                }
            }
            if (matches) return @intCast(entry_index + 1);
        }

        var entry = AbbrevEntry{
            .tag = tag,
            .children = children,
            .attr_count = @intCast(attrs.len),
            .attrs = undefined,
        };
        for (attrs, 0..) |attr, attr_index| {
            entry.attrs[attr_index] = attr;
        }
        try self.entries.append(self.alloc, entry);

        const code_number: u32 = @intCast(self.entries.items.len);
        try appendUleb(self.out, self.alloc, code_number);
        try appendUleb(self.out, self.alloc, tag);
        try appendU8(self.out, self.alloc, if (children) 1 else 0);
        for (attrs) |attr| {
            try appendUleb(self.out, self.alloc, attr.attr);
            try appendUleb(self.out, self.alloc, attr.form);
        }
        try appendUleb(self.out, self.alloc, 0);
        try appendUleb(self.out, self.alloc, 0);
        return code_number;
    }

    fn finish(self: *AbbrevTable) !void {
        try appendUleb(self.out, self.alloc, 0);
    }
};

const StringTable = struct {
    out: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    offsets: std.StringHashMap(u32),

    fn init(out: *std.ArrayList(u8), alloc: std.mem.Allocator) !StringTable {
        try appendU8(out, alloc, 0);
        return .{
            .out = out,
            .alloc = alloc,
            .offsets = std.StringHashMap(u32).init(alloc),
        };
    }

    fn add(self: *StringTable, text: []const u8) !u32 {
        if (self.offsets.get(text)) |offset| return offset;
        if (self.out.items.len > std.math.maxInt(u32)) return error.OutputTooLarge;
        const offset: u32 = @intCast(self.out.items.len);
        try self.out.appendSlice(self.alloc, text);
        try self.out.append(self.alloc, 0);
        try self.offsets.put(text, offset);
        return offset;
    }
};

const Builder = struct {
    alloc: std.mem.Allocator,
    debug: *const object_types.DebugInfo,
    source_files: []const []const u8,
    // NOTE: null when the code is not one range.
    text_len: ?u32,
    has_debug_line: bool,
    info: *std.ArrayList(u8),
    abbrev: AbbrevTable,
    strings: StringTable,
    relocs: std.ArrayList(DebugReloc) = .empty,
    type_offsets: []const u32 = &.{},
    unit_start: usize = 0,

    fn addReloc(self: *Builder, target: DebugRelocTarget, addend: i64, address: bool) !void {
        if (self.info.items.len > std.math.maxInt(u32)) return error.OutputTooLarge;
        try self.relocs.append(self.alloc, .{
            .offset = @intCast(self.info.items.len),
            .target = target,
            .addend = addend,
            .address = address,
        });
    }

    fn writeStrp(self: *Builder, text: []const u8) !void {
        const offset = try self.strings.add(text);
        try self.addReloc(.debug_str, @intCast(offset), false);
        try appendU32(self.info, self.alloc, offset);
    }

    fn writeAddr(self: *Builder, offset: u32) !void {
        try self.addReloc(.text, @intCast(offset), true);
        try appendU64(self.info, self.alloc, 0);
    }

    fn resolveType(self: *const Builder, index: ?u32) ?u32 {
        const type_index = index orelse return null;
        if (type_index >= self.type_offsets.len) return null;
        return self.type_offsets[type_index];
    }

    fn emitCompileUnit(self: *Builder) !void {
        var attrs: [7]AbbrevAttr = undefined;
        var count: usize = 0;
        attrs[count] = .{ .attr = dw_at_producer, .form = dw_form_strp };
        count += 1;
        attrs[count] = .{ .attr = dw_at_language, .form = dw_form_data2 };
        count += 1;
        attrs[count] = .{ .attr = dw_at_name, .form = dw_form_strp };
        count += 1;
        attrs[count] = .{ .attr = dw_at_comp_dir, .form = dw_form_strp };
        count += 1;
        if (self.text_len != null) {
            attrs[count] = .{ .attr = dw_at_low_pc, .form = dw_form_addr };
            count += 1;
            attrs[count] = .{ .attr = dw_at_high_pc, .form = dw_form_data8 };
            count += 1;
        }
        if (self.has_debug_line) {
            attrs[count] = .{ .attr = dw_at_stmt_list, .form = dw_form_sec_offset };
            count += 1;
        }

        const code = try self.abbrev.code(dw_tag_compile_unit, true, attrs[0..count]);
        try appendUleb(self.info, self.alloc, code);
        try self.writeStrp(producer);
        try appendU16(self.info, self.alloc, dw_lang_c99);
        const unit_name = if (self.source_files.len > 0) self.source_files[0] else ".";
        try self.writeStrp(unit_name);
        try self.writeStrp(".");
        if (self.text_len) |length| {
            try self.writeAddr(0);
            try appendU64(self.info, self.alloc, length);
        }
        if (self.has_debug_line) {
            try self.addReloc(.debug_line, 0, false);
            try appendU32(self.info, self.alloc, 0);
        }
    }

    fn emitTypes(self: *Builder) !void {
        const offsets = try self.alloc.alloc(u32, self.debug.types.len);
        for (self.debug.types, 0..) |ty, index| {
            const die_offset = self.info.items.len - self.unit_start;
            if (die_offset > std.math.maxInt(u32)) return error.OutputTooLarge;
            offsets[index] = @intCast(die_offset);

            switch (ty.kind) {
                .pointer => {
                    const attrs = [_]AbbrevAttr{
                        .{ .attr = dw_at_name, .form = dw_form_strp },
                        .{ .attr = dw_at_byte_size, .form = dw_form_udata },
                    };
                    const code = try self.abbrev.code(dw_tag_pointer_type, false, &attrs);
                    try appendUleb(self.info, self.alloc, code);
                    try self.writeStrp(ty.name);
                    try appendUleb(self.info, self.alloc, ty.byte_size);
                },
                .signed_int, .float => {
                    const attrs = [_]AbbrevAttr{
                        .{ .attr = dw_at_name, .form = dw_form_strp },
                        .{ .attr = dw_at_encoding, .form = dw_form_data1 },
                        .{ .attr = dw_at_byte_size, .form = dw_form_udata },
                    };
                    const code = try self.abbrev.code(dw_tag_base_type, false, &attrs);
                    try appendUleb(self.info, self.alloc, code);
                    try self.writeStrp(ty.name);
                    const encoding: u8 = if (ty.kind == .signed_int) dw_ate_signed else dw_ate_float;
                    try appendU8(self.info, self.alloc, encoding);
                    try appendUleb(self.info, self.alloc, ty.byte_size);
                },
            }
        }
        self.type_offsets = offsets;
    }

    fn writeExprLoc(self: *Builder, bytes: []const u8) !void {
        try appendUleb(self.info, self.alloc, @intCast(bytes.len));
        try self.info.appendSlice(self.alloc, bytes);
    }

    fn writeLocationExpr(self: *Builder, location: object_types.DebugLocation) !void {
        var bytes: [16]u8 = undefined;
        var len: usize = 0;
        switch (location) {
            .none => return,
            .reg => |reg| {
                if (reg <= 31) {
                    bytes[0] = dw_op_reg0 + @as(u8, @intCast(reg));
                    len = 1;
                } else {
                    bytes[0] = dw_op_regx;
                    len = 1 + encodeUlebBuf(bytes[1..], reg);
                }
            },
            .frame_offset => |offset| {
                bytes[0] = dw_op_fbreg;
                len = 1 + encodeSlebBuf(bytes[1..], offset);
            },
        }
        try self.writeExprLoc(bytes[0..len]);
    }

    fn emitParam(self: *Builder, param: *const object_types.DebugParam) !void {
        var attrs: [7]AbbrevAttr = undefined;
        var count: usize = 0;
        if (param.name != null) {
            attrs[count] = .{ .attr = dw_at_name, .form = dw_form_strp };
            count += 1;
        }
        const type_ref = self.resolveType(param.type_index);
        if (type_ref != null) {
            attrs[count] = .{ .attr = dw_at_type, .form = dw_form_ref4 };
            count += 1;
        }
        const has_location = locationPresent(param.location);
        if (has_location) {
            attrs[count] = .{ .attr = dw_at_location, .form = dw_form_exprloc };
            count += 1;
        }
        if (param.has_loc) {
            attrs[count] = .{ .attr = dw_at_decl_file, .form = dw_form_udata };
            count += 1;
            attrs[count] = .{ .attr = dw_at_decl_line, .form = dw_form_udata };
            count += 1;
            attrs[count] = .{ .attr = dw_at_decl_column, .form = dw_form_udata };
            count += 1;
        }

        const code = try self.abbrev.code(dw_tag_formal_parameter, false, attrs[0..count]);
        try appendUleb(self.info, self.alloc, code);
        if (param.name) |name| try self.writeStrp(name);
        if (type_ref) |ref| try appendU32(self.info, self.alloc, ref);
        if (has_location) try self.writeLocationExpr(param.location);
        if (param.has_loc) {
            try appendUleb(self.info, self.alloc, param.decl_file);
            try appendUleb(self.info, self.alloc, param.decl_line);
            try appendUleb(self.info, self.alloc, param.decl_column);
        }
    }

    fn emitLocal(self: *Builder, local: *const object_types.DebugLocal) !void {
        var attrs: [6]AbbrevAttr = undefined;
        var count: usize = 0;
        attrs[count] = .{ .attr = dw_at_name, .form = dw_form_strp };
        count += 1;
        const type_ref = self.resolveType(local.type_index);
        if (type_ref != null) {
            attrs[count] = .{ .attr = dw_at_type, .form = dw_form_ref4 };
            count += 1;
        }
        const has_location = locationPresent(local.location);
        if (has_location) {
            attrs[count] = .{ .attr = dw_at_location, .form = dw_form_exprloc };
            count += 1;
        }
        if (local.has_loc) {
            attrs[count] = .{ .attr = dw_at_decl_file, .form = dw_form_udata };
            count += 1;
            attrs[count] = .{ .attr = dw_at_decl_line, .form = dw_form_udata };
            count += 1;
            attrs[count] = .{ .attr = dw_at_decl_column, .form = dw_form_udata };
            count += 1;
        }

        const code = try self.abbrev.code(dw_tag_variable, false, attrs[0..count]);
        try appendUleb(self.info, self.alloc, code);
        try self.writeStrp(local.name);
        if (type_ref) |ref| try appendU32(self.info, self.alloc, ref);
        if (has_location) try self.writeLocationExpr(local.location);
        if (local.has_loc) {
            try appendUleb(self.info, self.alloc, local.decl_file);
            try appendUleb(self.info, self.alloc, local.decl_line);
            try appendUleb(self.info, self.alloc, local.decl_column);
        }
    }

    fn emitSubprogram(self: *Builder, func: *const object_types.DebugFunction) !void {
        const has_frame_base = functionUsesStack(func);
        var attrs: [10]AbbrevAttr = undefined;
        var count: usize = 0;
        attrs[count] = .{ .attr = dw_at_external, .form = dw_form_flag_present };
        count += 1;
        attrs[count] = .{ .attr = dw_at_name, .form = dw_form_strp };
        count += 1;
        attrs[count] = .{ .attr = dw_at_linkage_name, .form = dw_form_strp };
        count += 1;
        attrs[count] = .{ .attr = dw_at_low_pc, .form = dw_form_addr };
        count += 1;
        attrs[count] = .{ .attr = dw_at_high_pc, .form = dw_form_data8 };
        count += 1;
        if (has_frame_base) {
            attrs[count] = .{ .attr = dw_at_frame_base, .form = dw_form_exprloc };
            count += 1;
        }
        if (func.has_decl) {
            attrs[count] = .{ .attr = dw_at_decl_file, .form = dw_form_udata };
            count += 1;
            attrs[count] = .{ .attr = dw_at_decl_line, .form = dw_form_udata };
            count += 1;
            attrs[count] = .{ .attr = dw_at_decl_column, .form = dw_form_udata };
            count += 1;
        }
        const ret_type = self.resolveType(func.ret_type_index);
        if (ret_type != null) {
            attrs[count] = .{ .attr = dw_at_type, .form = dw_form_ref4 };
            count += 1;
        }

        const code = try self.abbrev.code(dw_tag_subprogram, true, attrs[0..count]);
        try appendUleb(self.info, self.alloc, code);
        try self.writeStrp(func.name);
        try self.writeStrp(func.name);
        try self.writeAddr(func.offset);
        try appendU64(self.info, self.alloc, func.size);
        if (has_frame_base) {
            const frame_base_expr = [_]u8{dw_op_call_frame_cfa};
            try self.writeExprLoc(&frame_base_expr);
        }
        if (func.has_decl) {
            try appendUleb(self.info, self.alloc, func.decl_file);
            try appendUleb(self.info, self.alloc, func.decl_line);
            try appendUleb(self.info, self.alloc, func.decl_column);
        }
        if (ret_type) |ref| try appendU32(self.info, self.alloc, ref);

        for (func.params) |*param| {
            try self.emitParam(param);
        }
        for (func.locals) |*local| {
            try self.emitLocal(local);
        }
        try appendUleb(self.info, self.alloc, 0);
    }

    fn emitUnit(self: *Builder) !void {
        self.unit_start = self.info.items.len;
        if (self.unit_start > std.math.maxInt(u32)) return error.OutputTooLarge;
        try appendU32(self.info, self.alloc, 0);
        try appendU16(self.info, self.alloc, 5);
        try appendU8(self.info, self.alloc, dw_ut_compile);
        try appendU8(self.info, self.alloc, 8);
        try self.addReloc(.debug_abbrev, 0, false);
        try appendU32(self.info, self.alloc, 0);

        try self.emitCompileUnit();
        try self.emitTypes();
        for (self.debug.functions) |*func| {
            try self.emitSubprogram(func);
        }
        try appendUleb(self.info, self.alloc, 0);

        const unit_length = self.info.items.len - self.unit_start - 4;
        if (unit_length > std.math.maxInt(u32)) return error.OutputTooLarge;
        patchU32(self.info, self.unit_start, @intCast(unit_length));
        try self.abbrev.finish();
    }
};

pub fn build(
    alloc: std.mem.Allocator,
    debug: *const object_types.DebugInfo,
    source_files: []const []const u8,
    text_len: ?u32,
    has_debug_line: bool,
    out_info: *std.ArrayList(u8),
    out_abbrev: *std.ArrayList(u8),
    out_str: *std.ArrayList(u8),
) !?[]const DebugReloc {
    if (debug.functions.len == 0 and debug.types.len == 0 and source_files.len == 0) return null;

    var builder = Builder{
        .alloc = alloc,
        .debug = debug,
        .source_files = source_files,
        .text_len = text_len,
        .has_debug_line = has_debug_line,
        .info = out_info,
        .abbrev = .{
            .out = out_abbrev,
            .alloc = alloc,
        },
        .strings = try StringTable.init(out_str, alloc),
    };
    try builder.emitUnit();
    return try builder.relocs.toOwnedSlice(alloc);
}
