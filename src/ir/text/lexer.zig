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
    lbracket,
    rbracket,
    equal,
    arrow,
    ellipsis,
    string,
    eof,
};

pub const Token = struct {
    kind: Kind,
    text: []const u8,
    line: u32 = 1,
    column: u32 = 1,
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

fn appendToken(
    tokens: *std.ArrayList(Token),
    gpa: std.mem.Allocator,
    kind: Kind,
    text: []const u8,
    line: u32,
    column: u32,
) Error!void {
    try tokens.append(gpa, .{
        .kind = kind,
        .text = text,
        .line = line,
        .column = column,
    });
}

pub fn tokenize(gpa: std.mem.Allocator, source: []const u8) Error![]Token {
    var tokens: std.ArrayList(Token) = .empty;
    errdefer tokens.deinit(gpa);

    var i: usize = 0;
    var line: u32 = 1;
    var line_start: usize = 0;
    while (i < source.len) {
        const c = source[i];
        if (std.ascii.isWhitespace(c)) {
            if (c == '\n') {
                line += 1;
                line_start = i + 1;
            }
            i += 1;
            continue;
        }
        if (c == ';') {
            while (i < source.len and source[i] != '\n') i += 1;
            continue;
        }

        const start = i;
        const token_line = line;
        const token_column: u32 = @intCast(start - line_start + 1);
        switch (c) {
            ':' => {
                try appendToken(&tokens, gpa, .colon, source[i..i], token_line, token_column);
                i += 1;
            },
            ',' => {
                try appendToken(&tokens, gpa, .comma, source[i..i], token_line, token_column);
                i += 1;
            },
            '.' => {
                if (i + 2 >= source.len or source[i + 1] != '.' or source[i + 2] != '.') return error.InvalidToken;
                try appendToken(&tokens, gpa, .ellipsis, source[i .. i + 3], token_line, token_column);
                i += 3;
            },
            '(' => {
                try appendToken(&tokens, gpa, .lparen, source[i..i], token_line, token_column);
                i += 1;
            },
            ')' => {
                try appendToken(&tokens, gpa, .rparen, source[i..i], token_line, token_column);
                i += 1;
            },
            '{' => {
                try appendToken(&tokens, gpa, .lbrace, source[i..i], token_line, token_column);
                i += 1;
            },
            '}' => {
                try appendToken(&tokens, gpa, .rbrace, source[i..i], token_line, token_column);
                i += 1;
            },
            '[' => {
                try appendToken(&tokens, gpa, .lbracket, source[i..i], token_line, token_column);
                i += 1;
            },
            ']' => {
                try appendToken(&tokens, gpa, .rbracket, source[i..i], token_line, token_column);
                i += 1;
            },
            '=' => {
                try appendToken(&tokens, gpa, .equal, source[i..i], token_line, token_column);
                i += 1;
            },
            '"' => {
                i += 1;
                const text_start = i;
                while (i < source.len and source[i] != '"') {
                    if (source[i] == '\n') return error.InvalidToken;
                    // NOTE: the character after a backslash never ends the string.
                    if (source[i] == '\\' and i + 1 < source.len and source[i + 1] != '\n') i += 1;
                    i += 1;
                }
                if (i >= source.len) return error.InvalidToken;
                try appendToken(&tokens, gpa, .string, source[text_start..i], token_line, token_column);
                i += 1;
            },
            '-' => {
                if (i + 1 < source.len and source[i + 1] == '>') {
                    try appendToken(&tokens, gpa, .arrow, source[i .. i + 2], token_line, token_column);
                    i += 2;
                } else if (i + 1 < source.len and
                    (std.ascii.isDigit(source[i + 1]) or source[i + 1] == '.' or std.ascii.isAlphabetic(source[i + 1])))
                {
                    i = scanNumberEnd(source, i);
                    try appendToken(&tokens, gpa, .int, source[start..i], token_line, token_column);
                } else {
                    return error.InvalidToken;
                }
            },
            '+' => {
                if (i + 1 < source.len and
                    (std.ascii.isDigit(source[i + 1]) or source[i + 1] == '.' or std.ascii.isAlphabetic(source[i + 1])))
                {
                    i = scanNumberEnd(source, i);
                    try appendToken(&tokens, gpa, .int, source[start..i], token_line, token_column);
                } else {
                    return error.InvalidToken;
                }
            },
            '%', '@' => {
                i += 1;
                const name_start = i;
                while (i < source.len and isNameChar(source[i])) i += 1;
                if (i == name_start) return error.InvalidToken;
                try appendToken(
                    &tokens,
                    gpa,
                    if (c == '%') .value else .global,
                    source[name_start..i],
                    token_line,
                    token_column,
                );
            },
            else => {
                if (std.ascii.isDigit(c)) {
                    i = scanNumberEnd(source, i);
                    try appendToken(&tokens, gpa, .int, source[start..i], token_line, token_column);
                } else if (std.ascii.isAlphabetic(c) or c == '_') {
                    i += 1;
                    while (i < source.len and isNameChar(source[i])) i += 1;
                    try appendToken(&tokens, gpa, .ident, source[start..i], token_line, token_column);
                } else {
                    return error.InvalidToken;
                }
            },
        }
    }

    return try tokens.toOwnedSlice(gpa);
}
