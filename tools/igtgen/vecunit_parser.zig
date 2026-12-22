const std = @import("std");
const ast = @import("ast.zig");
const lexer = @import("lexer.zig");

const ParseError = lexer.ParseError;

fn parseLane(parser: anytype) ParseError!ast.VecLane {
    const token = try parser.expectKind(.ident);
    if (token.text.len < 2) return error.InvalidSyntax;
    const kind: ast.VecElemKind = switch (token.text[0]) {
        'i' => .int,
        'f' => .float,
        else => return error.InvalidSyntax,
    };
    const bits = std.fmt.parseInt(u16, token.text[1..], 10) catch return error.InvalidNumber;
    if (bits == 0) return error.InvalidNumber;
    return .{ .kind = kind, .bits = bits };
}

fn parseLaneList(parser: anytype) ParseError![]const ast.VecLane {
    try parser.expectPunct(.lbracket);
    var lanes: std.ArrayList(ast.VecLane) = .empty;
    while (parser.cur().kind != .rbracket) {
        if (parser.cur().kind == .comma) {
            _ = parser.advance();
            continue;
        }
        if (parser.cur().kind == .newline or parser.cur().kind == .eof) return error.InvalidSyntax;
        try lanes.append(parser.alloc, try parseLane(parser));
    }
    _ = try parser.expectKind(.rbracket);
    if (lanes.items.len == 0) return error.InvalidSyntax;
    return lanes.toOwnedSlice(parser.alloc);
}

fn laneDeclared(lanes: []const ast.VecLane, lane: ast.VecLane) bool {
    for (lanes) |declared| {
        if (declared.kind == lane.kind and declared.bits == lane.bits) return true;
    }
    return false;
}

pub fn parseVecUnit(parser: anytype) ParseError!ast.VecUnitDecl {
    const name = try parser.expectIdent();
    try parser.expectPunct(.lbrace);
    try parser.expectLineEnd();
    var lanes: std.ArrayList(ast.VecLane) = .empty;
    var widths: std.ArrayList(u16) = .empty;
    var ops: std.ArrayList(ast.VecOpDecl) = .empty;
    var partial = false;
    var saw_lanes = false;
    var saw_widths = false;
    while (true) {
        parser.skipNewlines();
        if (parser.cur().kind == .rbrace) {
            _ = parser.advance();
            try parser.expectLineEnd();
            break;
        }
        if (parser.cur().kind == .eof) return error.InvalidSyntax;
        const keyword = try parser.expectIdent();
        if (std.mem.eql(u8, keyword, "op")) {
            const op_name = try parser.expectIdent();
            try parser.expectPunct(.colon);
            const op_lanes = try parseLaneList(parser);
            var cost: u16 = 1;
            if (parser.cur().kind == .ident and std.mem.eql(u8, parser.cur().text, "cost")) {
                _ = parser.advance();
                cost = try parser.parseDecimal(u16);
            }
            try parser.expectLineEnd();
            for (ops.items) |existing| {
                if (std.mem.eql(u8, existing.name, op_name)) return error.InvalidSyntax;
            }
            for (op_lanes) |lane| {
                if (!laneDeclared(lanes.items, lane)) return error.InvalidSyntax;
            }
            try ops.append(parser.alloc, .{
                .name = op_name,
                .lanes = op_lanes,
                .cost = cost,
            });
            continue;
        }
        try parser.expectPunct(.colon);
        if (std.mem.eql(u8, keyword, "lanes")) {
            const parsed = try parseLaneList(parser);
            try parser.expectLineEnd();
            for (parsed, 0..) |lane, i| {
                for (parsed[0..i]) |previous| {
                    if (previous.kind == lane.kind and previous.bits == lane.bits) return error.InvalidSyntax;
                }
                try lanes.append(parser.alloc, lane);
            }
            saw_lanes = true;
        } else if (std.mem.eql(u8, keyword, "widths")) {
            try parser.expectPunct(.lbracket);
            while (parser.cur().kind != .rbracket) {
                if (parser.cur().kind == .comma) {
                    _ = parser.advance();
                    continue;
                }
                const width = try parser.parseDecimal(u16);
                if (width == 0) return error.InvalidNumber;
                try widths.append(parser.alloc, width);
            }
            _ = try parser.expectKind(.rbracket);
            try parser.expectLineEnd();
            saw_widths = true;
        } else if (std.mem.eql(u8, keyword, "partial")) {
            const value = try parser.expectIdent();
            if (std.mem.eql(u8, value, "true")) {
                partial = true;
            } else if (std.mem.eql(u8, value, "false")) {
                partial = false;
            } else {
                return error.InvalidSyntax;
            }
            try parser.expectLineEnd();
        } else {
            return error.InvalidSyntax;
        }
    }
    if (!saw_lanes or !saw_widths or widths.items.len == 0 or ops.items.len == 0) return error.InvalidSyntax;
    return .{
        .name = name,
        .lanes = try lanes.toOwnedSlice(parser.alloc),
        .widths = try widths.toOwnedSlice(parser.alloc),
        .partial = partial,
        .ops = try ops.toOwnedSlice(parser.alloc),
    };
}
