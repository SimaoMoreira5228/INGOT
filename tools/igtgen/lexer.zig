const std = @import("std");

pub const ParseError = error{
    InvalidSyntax,
    InvalidTarget,
    InvalidNumber,
    InvalidRange,
    UnexpectedToken,
    OutOfMemory,
};

pub const TokenKind = enum {
    ident,
    number,
    string,
    lbrace,
    rbrace,
    lparen,
    rparen,
    lbracket,
    rbracket,
    comma,
    colon,
    equals,
    question,
    dot,
    slash,
    plus,
    pipe,
    at,
    minus,
    newline,
    eof,
};

pub const Token = struct {
    kind: TokenKind,
    text: []const u8,
    line: usize,
};

pub fn isAlpha(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}

pub fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

pub fn isAlnum(c: u8) bool {
    return isAlpha(c) or isDigit(c);
}

pub fn lex(alloc: std.mem.Allocator, source: []const u8) ParseError![]Token {
    var tokens: std.ArrayList(Token) = .empty;
    var pos: usize = 0;
    var line: usize = 1;
    while (pos < source.len) {
        const c = source[pos];
        if (c == ' ' or c == '\t' or c == '\r') {
            pos += 1;
            continue;
        }
        if (c == '\n') {
            try tokens.append(alloc, .{ .kind = .newline, .text = source[pos .. pos + 1], .line = line });
            line += 1;
            pos += 1;
            continue;
        }
        if (c == ';' or c == '#') {
            while (pos < source.len and source[pos] != '\n') pos += 1;
            continue;
        }
        if (c == '"') {
            const start = pos + 1;
            pos += 1;
            while (pos < source.len and source[pos] != '"') {
                if (source[pos] == '\n' or source[pos] == '\r') return error.InvalidSyntax;
                pos += 1;
            }
            if (pos >= source.len) return error.InvalidSyntax;
            try tokens.append(alloc, .{ .kind = .string, .text = source[start..pos], .line = line });
            pos += 1;
            continue;
        }
        if (isAlpha(c)) {
            const start = pos;
            while (pos < source.len and isAlnum(source[pos])) pos += 1;
            try tokens.append(alloc, .{ .kind = .ident, .text = source[start..pos], .line = line });
            continue;
        }
        if (isDigit(c)) {
            const start = pos;
            while (pos < source.len and isAlnum(source[pos])) pos += 1;
            try tokens.append(alloc, .{ .kind = .number, .text = source[start..pos], .line = line });
            continue;
        }
        const punct: ?TokenKind = switch (c) {
            '{' => .lbrace,
            '}' => .rbrace,
            '(' => .lparen,
            ')' => .rparen,
            '[' => .lbracket,
            ']' => .rbracket,
            ',' => .comma,
            ':' => .colon,
            '=' => .equals,
            '?' => .question,
            '.' => .dot,
            '/' => .slash,
            '+' => .plus,
            '|' => .pipe,
            '@' => .at,
            '-' => .minus,
            else => null,
        };
        if (punct) |kind| {
            try tokens.append(alloc, .{ .kind = kind, .text = source[pos .. pos + 1], .line = line });
            pos += 1;
            continue;
        }
        return error.InvalidSyntax;
    }
    try tokens.append(alloc, .{ .kind = .eof, .text = "", .line = line });
    return tokens.toOwnedSlice(alloc);
}
