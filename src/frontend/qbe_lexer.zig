const std = @import("std");

pub const Kind = enum {
    ident,
    local,
    global,
    label,
    type_name,
    number,
    float,
    string,
    equals,
    comma,
    plus,
    lparen,
    rparen,
    lbrace,
    rbrace,
    ellipsis,
    eof,
};

pub const Token = struct {
    kind: Kind,
    text: []const u8,
    line: u32,
};

pub const Error = error{
    InvalidToken,
    UnterminatedString,
    InvalidString,
    OutOfMemory,
};

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '.';
}

fn isNumberStop(c: u8) bool {
    return std.ascii.isWhitespace(c) or c == ',' or c == '(' or c == ')' or
        c == '{' or c == '}' or c == '#' or c == '=';
}

fn isFloatPrefix(source: []const u8, i: usize) bool {
    if (i + 2 >= source.len) return false;
    const sigil = source[i];
    if (sigil != 's' and sigil != 'd') return false;
    if (source[i + 1] != '_') return false;

    const next = source[i + 2];
    return std.ascii.isDigit(next) or next == '-' or next == '+' or next == '.' or
        std.ascii.isAlphabetic(next);
}

fn scanNumber(source: []const u8, start: usize) usize {
    var j = start;
    while (j < source.len and !isNumberStop(source[j])) {
        j += 1;
    }
    return j;
}

fn scanNumberKind(text: []const u8) Kind {
    if (text.len >= 2 and (text[0] == 's' or text[0] == 'd') and text[1] == '_') {
        return .float;
    }

    var s = text;
    if (s.len > 0 and (s[0] == '-' or s[0] == '+')) s = s[1..];
    if (s.len >= 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'X')) {
        return .number;
    }

    for (s) |c| {
        if (c == '.' or c == 'e' or c == 'E') return .float;
    }
    return .number;
}

pub fn tokenize(gpa: std.mem.Allocator, source: []const u8) Error![]Token {
    var tokens: std.ArrayList(Token) = .empty;
    errdefer tokens.deinit(gpa);

    var i: usize = 0;
    var line: u32 = 1;

    while (i < source.len) {
        const c = source[i];

        if (std.ascii.isWhitespace(c)) {
            if (c == '\n') line += 1;
            i += 1;
            continue;
        }
        if (c == '#') {
            while (i < source.len and source[i] != '\n') i += 1;
            continue;
        }

        if (c == '"') {
            const content_start = i + 1;
            var j = content_start;
            var closed = false;

            while (j < source.len) {
                const sc = source[j];
                if (sc == '\n') return error.UnterminatedString;
                if (sc == '\\') {
                    if (j + 1 >= source.len) return error.UnterminatedString;
                    j += 2;
                    continue;
                }
                if (sc == '"') {
                    closed = true;
                    break;
                }
                j += 1;
            }
            if (!closed) return error.UnterminatedString;

            try tokens.append(gpa, .{
                .kind = .string,
                .text = source[content_start..j],
                .line = line,
            });
            i = j + 1;
            continue;
        }

        if (c == '=') {
            try tokens.append(gpa, .{ .kind = .equals, .text = source[i .. i + 1], .line = line });
            i += 1;
            continue;
        }
        if (c == ',') {
            try tokens.append(gpa, .{ .kind = .comma, .text = source[i .. i + 1], .line = line });
            i += 1;
            continue;
        }
        if (c == '+') {
            try tokens.append(gpa, .{ .kind = .plus, .text = source[i .. i + 1], .line = line });
            i += 1;
            continue;
        }
        if (c == '(') {
            try tokens.append(gpa, .{ .kind = .lparen, .text = source[i .. i + 1], .line = line });
            i += 1;
            continue;
        }
        if (c == ')') {
            try tokens.append(gpa, .{ .kind = .rparen, .text = source[i .. i + 1], .line = line });
            i += 1;
            continue;
        }
        if (c == '{') {
            try tokens.append(gpa, .{ .kind = .lbrace, .text = source[i .. i + 1], .line = line });
            i += 1;
            continue;
        }
        if (c == '}') {
            try tokens.append(gpa, .{ .kind = .rbrace, .text = source[i .. i + 1], .line = line });
            i += 1;
            continue;
        }

        if (c == '.' and i + 2 < source.len and source[i + 1] == '.' and source[i + 2] == '.') {
            try tokens.append(gpa, .{ .kind = .ellipsis, .text = source[i .. i + 3], .line = line });
            i += 3;
            continue;
        }

        if (c == '%' or c == '$' or c == '@' or c == ':') {
            var j = i + 1;
            while (j < source.len and isNameChar(source[j])) j += 1;
            if (j == i + 1) return error.InvalidToken;

            const kind: Kind = switch (c) {
                '%' => .local,
                '$' => .global,
                '@' => .label,
                else => .type_name,
            };
            try tokens.append(gpa, .{ .kind = kind, .text = source[i + 1 .. j], .line = line });
            i = j;
            continue;
        }

        if (isFloatPrefix(source, i)) {
            const end = scanNumber(source, i);
            try tokens.append(gpa, .{ .kind = .float, .text = source[i..end], .line = line });
            i = end;
            continue;
        }

        if (std.ascii.isDigit(c) or
            ((c == '-' or c == '.') and i + 1 < source.len and std.ascii.isDigit(source[i + 1])))
        {
            const end = scanNumber(source, i);
            const text = source[i..end];
            try tokens.append(gpa, .{ .kind = scanNumberKind(text), .text = text, .line = line });
            i = end;
            continue;
        }
        if (c == '-' and i + 1 < source.len and source[i + 1] == '.') {
            const end = scanNumber(source, i);
            const text = source[i..end];
            try tokens.append(gpa, .{ .kind = .float, .text = text, .line = line });
            i = end;
            continue;
        }

        if (std.ascii.isAlphabetic(c) or c == '_' or c == '.') {
            var j = i + 1;
            while (j < source.len and isNameChar(source[j])) j += 1;
            try tokens.append(gpa, .{ .kind = .ident, .text = source[i..j], .line = line });
            i = j;
            continue;
        }

        return error.InvalidToken;
    }

    try tokens.append(gpa, .{ .kind = .eof, .text = "", .line = line });
    return try tokens.toOwnedSlice(gpa);
}
