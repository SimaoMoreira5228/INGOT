const std = @import("std");

pub const Modifier = enum {
    default,
    raw,
    ripmem,
    lsl,
    invcond,
    branch,
    memoff,
    hex,
    adrppage,
    bitmask,
    zreg,
};

pub const Placeholder = struct {
    name: []const u8,
    modifier: Modifier = .default,
    arg: ?[]const u8 = null,
};

pub const Part = union(enum) {
    literal: []const u8,
    operand: Placeholder,
};

pub const ParseError = error{
    InvalidAsm,
    OutOfMemory,
};

fn parseModifier(text: []const u8, arg: ?[]const u8) ParseError!Modifier {
    if (std.mem.eql(u8, text, "raw")) {
        if (arg != null) return error.InvalidAsm;
        return .raw;
    }
    if (std.mem.eql(u8, text, "ripmem")) {
        if (arg != null) return error.InvalidAsm;
        return .ripmem;
    }
    if (std.mem.eql(u8, text, "lsl")) {
        if (arg != null) return error.InvalidAsm;
        return .lsl;
    }
    if (std.mem.eql(u8, text, "invcond")) {
        if (arg != null) return error.InvalidAsm;
        return .invcond;
    }
    if (std.mem.eql(u8, text, "branch")) {
        if (arg != null) return error.InvalidAsm;
        return .branch;
    }
    if (std.mem.eql(u8, text, "memoff")) {
        if (arg != null) return error.InvalidAsm;
        return .memoff;
    }
    if (std.mem.eql(u8, text, "hex")) {
        if (arg != null) return error.InvalidAsm;
        return .hex;
    }
    if (std.mem.eql(u8, text, "adrppage")) {
        if (arg == null) return error.InvalidAsm;
        return .adrppage;
    }
    if (std.mem.eql(u8, text, "bitmask")) {
        if (arg == null) return error.InvalidAsm;
        return .bitmask;
    }
    if (std.mem.eql(u8, text, "zreg")) {
        if (arg != null) return error.InvalidAsm;
        return .zreg;
    }
    return error.InvalidAsm;
}

fn parsePlaceholder(content: []const u8) ParseError!Placeholder {
    if (content.len == 0) return error.InvalidAsm;
    if (std.mem.indexOfScalar(u8, content, ':')) |colon| {
        const name = content[0..colon];
        if (name.len == 0) return error.InvalidAsm;
        const spec = content[colon + 1 ..];
        if (std.mem.indexOfScalar(u8, spec, '(')) |open| {
            if (spec.len == 0 or spec[spec.len - 1] != ')') return error.InvalidAsm;
            const mod_name = spec[0..open];
            const arg = spec[open + 1 .. spec.len - 1];
            if (mod_name.len == 0 or arg.len == 0) return error.InvalidAsm;
            return .{
                .name = name,
                .modifier = try parseModifier(mod_name, arg),
                .arg = arg,
            };
        }
        return .{
            .name = name,
            .modifier = try parseModifier(spec, null),
        };
    }
    return .{ .name = content };
}

pub fn parse(alloc: std.mem.Allocator, text: []const u8) ParseError![]Part {
    var parts: std.ArrayList(Part) = .empty;
    var pos: usize = 0;
    while (pos < text.len) {
        const open = std.mem.indexOfScalarPos(u8, text, pos, '{') orelse {
            try parts.append(alloc, .{ .literal = text[pos..] });
            break;
        };
        if (open > pos) {
            try parts.append(alloc, .{ .literal = text[pos..open] });
        }
        const close = std.mem.indexOfScalarPos(u8, text, open + 1, '}') orelse return error.InvalidAsm;
        if (std.mem.indexOfScalarPos(u8, text, open + 1, '{')) |nested| {
            if (nested < close) return error.InvalidAsm;
        }
        const placeholder = try parsePlaceholder(text[open + 1 .. close]);
        try parts.append(alloc, .{ .operand = placeholder });
        pos = close + 1;
    }
    if (parts.items.len == 0) return error.InvalidAsm;
    return parts.toOwnedSlice(alloc);
}
