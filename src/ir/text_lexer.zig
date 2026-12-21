const std = @import("std");

pub const Kind = enum {
    ident,
    value,
    global,
    int,
    colon,
    comma,
    lparen,
    rparen,
    lbrace,
    rbrace,
    equal,
    arrow,
    eof,
};

pub const Token = struct {
    kind: Kind,
    text: []const u8,
};

pub const Error = error{
    InvalidToken,
    OutOfMemory,
};

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '$';
}

fn scanNumberEnd(source: []const u8, start: usize) usize {
    var j = start;
    if (j < source.len and (source[j] == '-' or source[j] == '+')) j += 1;

    while (j < source.len) {
        const c = source[j];
        if (std.ascii.isAlphanumeric(c) or c == '.' or c == '_') {
            j += 1;
            continue;
        }
        if ((c == '+' or c == '-') and j > start) {
            const prev = source[j - 1];
            if (prev == 'e' or prev == 'E' or prev == 'p' or prev == 'P') {
                j += 1;
                continue;
            }
        }
        break;
    }

    return j;
}

pub fn tokenize(gpa: std.mem.Allocator, source: []const u8) Error![]Token {
    var tokens: std.ArrayList(Token) = .empty;
    errdefer tokens.deinit(gpa);

    var i: usize = 0;
    while (i < source.len) {
        const c = source[i];
        if (std.ascii.isWhitespace(c)) {
            i += 1;
            continue;
        }
        if (c == ';') {
            while (i < source.len and source[i] != '\n') i += 1;
            continue;
        }

        const start = i;
        switch (c) {
            ':' => {
                try tokens.append(gpa, .{ .kind = .colon, .text = source[i..i] });
                i += 1;
            },
            ',' => {
                try tokens.append(gpa, .{ .kind = .comma, .text = source[i..i] });
                i += 1;
            },
            '(' => {
                try tokens.append(gpa, .{ .kind = .lparen, .text = source[i..i] });
                i += 1;
            },
            ')' => {
                try tokens.append(gpa, .{ .kind = .rparen, .text = source[i..i] });
                i += 1;
            },
            '{' => {
                try tokens.append(gpa, .{ .kind = .lbrace, .text = source[i..i] });
                i += 1;
            },
            '}' => {
                try tokens.append(gpa, .{ .kind = .rbrace, .text = source[i..i] });
                i += 1;
            },
            '=' => {
                try tokens.append(gpa, .{ .kind = .equal, .text = source[i..i] });
                i += 1;
            },
            '-' => {
                if (i + 1 < source.len and source[i + 1] == '>') {
                    try tokens.append(gpa, .{ .kind = .arrow, .text = source[i .. i + 2] });
                    i += 2;
                } else if (i + 1 < source.len and
                    (std.ascii.isDigit(source[i + 1]) or source[i + 1] == '.' or std.ascii.isAlphabetic(source[i + 1])))
                {
                    i = scanNumberEnd(source, i);
                    try tokens.append(gpa, .{ .kind = .int, .text = source[start..i] });
                } else {
                    return error.InvalidToken;
                }
            },
            '+' => {
                if (i + 1 < source.len and
                    (std.ascii.isDigit(source[i + 1]) or source[i + 1] == '.' or std.ascii.isAlphabetic(source[i + 1])))
                {
                    i = scanNumberEnd(source, i);
                    try tokens.append(gpa, .{ .kind = .int, .text = source[start..i] });
                } else {
                    return error.InvalidToken;
                }
            },
            '%', '@' => {
                i += 1;
                const name_start = i;
                while (i < source.len and isNameChar(source[i])) i += 1;
                if (i == name_start) return error.InvalidToken;
                try tokens.append(gpa, .{
                    .kind = if (c == '%') .value else .global,
                    .text = source[name_start..i],
                });
            },
            else => {
                if (std.ascii.isDigit(c)) {
                    i = scanNumberEnd(source, i);
                    try tokens.append(gpa, .{ .kind = .int, .text = source[start..i] });
                } else if (std.ascii.isAlphabetic(c) or c == '_') {
                    i += 1;
                    while (i < source.len and isNameChar(source[i])) i += 1;
                    try tokens.append(gpa, .{ .kind = .ident, .text = source[start..i] });
                } else {
                    return error.InvalidToken;
                }
            },
        }
    }

    return try tokens.toOwnedSlice(gpa);
}
