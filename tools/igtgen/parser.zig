const std = @import("std");
const ast = @import("ast.zig");

pub const ParseError = error{
    InvalidSyntax,
    InvalidTarget,
    InvalidNumber,
    InvalidRange,
    UnexpectedToken,
    OutOfMemory,
};

const TokenKind = enum {
    ident,
    number,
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

const Token = struct {
    kind: TokenKind,
    text: []const u8,
    line: usize,
};

fn isAlpha(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isAlnum(c: u8) bool {
    return isAlpha(c) or isDigit(c);
}

fn lex(alloc: std.mem.Allocator, source: []const u8) ParseError![]Token {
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

const Parser = struct {
    alloc: std.mem.Allocator,
    tokens: []const Token,
    pos: usize = 0,
    kind: ast.TargetKind = .x86_64,

    fn cur(self: *const Parser) Token {
        return self.tokens[self.pos];
    }

    fn peekAt(self: *const Parser, offset: usize) Token {
        const index = self.pos + offset;
        if (index >= self.tokens.len) return self.tokens[self.tokens.len - 1];
        return self.tokens[index];
    }

    fn advance(self: *Parser) Token {
        const token = self.tokens[self.pos];
        if (token.kind != .eof) self.pos += 1;
        return token;
    }

    fn expectKind(self: *Parser, kind: TokenKind) ParseError!Token {
        const token = self.cur();
        if (token.kind != kind) return error.UnexpectedToken;
        return self.advance();
    }

    fn expectPunct(self: *Parser, kind: TokenKind) ParseError!void {
        _ = try self.expectKind(kind);
    }

    fn expectIdentText(self: *Parser, text: []const u8) ParseError!void {
        const token = self.cur();
        if (token.kind != .ident or !std.mem.eql(u8, token.text, text)) return error.UnexpectedToken;
        _ = self.advance();
    }

    fn expectIdent(self: *Parser) ParseError![]const u8 {
        const token = try self.expectKind(.ident);
        return token.text;
    }

    fn skipNewlines(self: *Parser) void {
        while (self.cur().kind == .newline) _ = self.advance();
    }

    fn expectLineEnd(self: *Parser) ParseError!void {
        const token = self.cur();
        if (token.kind == .newline) {
            _ = self.advance();
            return;
        }
        if (token.kind == .eof) return;
        return error.UnexpectedToken;
    }

    fn parseDecimal(self: *Parser, comptime T: type) ParseError!T {
        const token = try self.expectKind(.number);
        return std.fmt.parseInt(T, token.text, 10) catch return error.InvalidNumber;
    }

    fn parseDottedName(self: *Parser) ParseError![]const u8 {
        const first = try self.expectIdent();
        if (self.cur().kind != .dot) return first;
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(self.alloc, first);
        while (self.cur().kind == .dot) {
            if (self.peekAt(1).kind != .ident) break;
            _ = self.advance();
            const part = try self.expectIdent();
            try buf.append(self.alloc, '.');
            try buf.appendSlice(self.alloc, part);
        }
        return buf.toOwnedSlice(self.alloc);
    }

    fn parseHexByte(self: *Parser, token: Token) ParseError!u8 {
        _ = self;
        if (token.kind != .ident and token.kind != .number) return error.InvalidSyntax;
        if (token.text.len == 0 or token.text.len > 2) return error.InvalidSyntax;
        for (token.text) |c| {
            const ok = (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
            if (!ok) return error.InvalidSyntax;
        }
        return std.fmt.parseInt(u8, token.text, 16) catch return error.InvalidNumber;
    }

    fn parseWord(self: *Parser) ParseError!u32 {
        const token = self.cur();
        if (token.kind != .number and token.kind != .ident) return error.InvalidNumber;
        if (!std.mem.startsWith(u8, token.text, "0x") and !std.mem.startsWith(u8, token.text, "0X")) {
            return error.InvalidNumber;
        }
        _ = self.advance();
        return std.fmt.parseInt(u32, token.text[2..], 16) catch return error.InvalidNumber;
    }

    fn parseI64(self: *Parser) ParseError!i64 {
        var negative = false;
        if (self.cur().kind == .minus) {
            _ = self.advance();
            negative = true;
        }
        const token = try self.expectKind(.number);
        var value: i64 = undefined;
        if (std.mem.startsWith(u8, token.text, "0x") or std.mem.startsWith(u8, token.text, "0X")) {
            const magnitude = std.fmt.parseInt(u64, token.text[2..], 16) catch return error.InvalidNumber;
            value = @intCast(magnitude);
        } else {
            value = std.fmt.parseInt(i64, token.text, 10) catch return error.InvalidNumber;
        }
        if (negative) value = -value;
        return value;
    }

    fn parseRegRange(self: *Parser, start: []const u8, end: []const u8, out: *std.ArrayList([]const u8)) ParseError!void {
        const splitStart = try splitRegisterToken(start);
        const splitEnd = try splitRegisterToken(end);
        if (!std.mem.eql(u8, splitStart.prefix, splitEnd.prefix)) return error.InvalidRange;
        if (!std.mem.eql(u8, splitStart.suffix, splitEnd.suffix)) return error.InvalidRange;
        if (splitEnd.number < splitStart.number) return error.InvalidRange;
        const count = splitEnd.number - splitStart.number + 1;
        if (count > 512) return error.InvalidRange;
        var value = splitStart.number;
        while (value <= splitEnd.number) : (value += 1) {
            const name = try std.fmt.allocPrint(self.alloc, "{s}{d}{s}", .{ splitStart.prefix, value, splitStart.suffix });
            try out.append(self.alloc, name);
        }
    }

    fn parseRegList(self: *Parser) ParseError![]const []const u8 {
        try self.expectPunct(.lbracket);
        var names: std.ArrayList([]const u8) = .empty;
        while (self.cur().kind != .rbracket) {
            if (self.cur().kind == .comma) {
                _ = self.advance();
                continue;
            }
            const start = try self.expectIdent();
            if (self.cur().kind == .dot and self.peekAt(1).kind == .dot) {
                _ = self.advance();
                _ = self.advance();
                const end = try self.expectIdent();
                try self.parseRegRange(start, end, &names);
            } else {
                try names.append(self.alloc, start);
            }
        }
        _ = try self.expectKind(.rbracket);
        if (names.items.len == 0) return error.InvalidSyntax;
        return names.toOwnedSlice(self.alloc);
    }

    fn parseRegClass(self: *Parser) ParseError!ast.RegClass {
        const name = try self.expectIdent();
        try self.expectPunct(.equals);
        const members = try self.parseRegList();
        var caller: []const []const u8 = &.{};
        var callee: []const []const u8 = &.{};
        while (self.cur().kind != .newline and self.cur().kind != .eof) {
            const clause = try self.expectIdent();
            if (std.mem.eql(u8, clause, "caller")) {
                caller = try self.parseRegList();
            } else if (std.mem.eql(u8, clause, "callee")) {
                callee = try self.parseRegList();
            } else {
                return error.InvalidSyntax;
            }
        }
        try self.expectLineEnd();
        return .{
            .name = name,
            .members = members,
            .caller = caller,
            .callee = callee,
        };
    }

    fn parseEnumDecl(self: *Parser) ParseError!ast.EnumDecl {
        const name = try self.expectIdent();
        try self.expectPunct(.equals);
        try self.expectPunct(.lbracket);
        var members: std.ArrayList([]const u8) = .empty;
        while (self.cur().kind != .rbracket) {
            if (self.cur().kind == .comma) {
                _ = self.advance();
                continue;
            }
            try members.append(self.alloc, try self.expectIdent());
        }
        _ = try self.expectKind(.rbracket);
        if (members.items.len == 0) return error.InvalidSyntax;
        try self.expectLineEnd();
        return .{
            .name = name,
            .members = try members.toOwnedSlice(self.alloc),
        };
    }

    fn parseAlias(self: *Parser) ParseError!ast.AliasDecl {
        const name = try self.expectIdent();
        try self.expectPunct(.equals);
        const target = try self.expectIdent();
        try self.expectLineEnd();
        return .{
            .name = name,
            .target = target,
        };
    }

    fn parseAddrMode(self: *Parser) ParseError!ast.AddrModeDecl {
        const name = try self.expectIdent();
        try self.expectPunct(.lbrace);
        try self.expectLineEnd();
        var fields: std.ArrayList(ast.AddrField) = .empty;
        while (true) {
            self.skipNewlines();
            if (self.cur().kind == .rbrace) {
                _ = self.advance();
                try self.expectLineEnd();
                break;
            }
            if (self.cur().kind == .eof) return error.InvalidSyntax;
            const field_name = try self.expectIdent();
            try self.expectPunct(.colon);
            var field = ast.AddrField{ .name = field_name };
            if (self.cur().kind == .lbracket) {
                _ = self.advance();
                var values: std.ArrayList(i64) = .empty;
                while (self.cur().kind != .rbracket) {
                    if (self.cur().kind == .comma) {
                        _ = self.advance();
                        continue;
                    }
                    try values.append(self.alloc, try self.parseI64());
                }
                _ = try self.expectKind(.rbracket);
                if (values.items.len == 0) return error.InvalidSyntax;
                field.is_list = true;
                field.list_values = try values.toOwnedSlice(self.alloc);
            } else {
                field.type_name = try self.expectIdent();
                if (self.cur().kind == .question) {
                    _ = self.advance();
                    field.optional = true;
                }
            }
            try fields.append(self.alloc, field);
            try self.expectLineEnd();
        }
        if (fields.items.len == 0) return error.InvalidSyntax;
        return .{
            .name = name,
            .fields = try fields.toOwnedSlice(self.alloc),
        };
    }

    fn parseOperands(self: *Parser) ParseError![]const ast.OperandDecl {
        var operands: std.ArrayList(ast.OperandDecl) = .empty;
        if (self.cur().kind == .rparen) {
            _ = self.advance();
            return operands.toOwnedSlice(self.alloc);
        }
        while (true) {
            const name = try self.expectIdent();
            try self.expectPunct(.colon);
            const type_name = try self.expectIdent();
            var operand = ast.OperandDecl{
                .name = name,
                .type_name = type_name,
            };
            if (self.cur().kind == .question) {
                _ = self.advance();
                operand.optional = true;
            }
            if (self.cur().kind == .equals) {
                _ = self.advance();
                operand.tied_alias = try self.expectIdent();
            }
            try operands.append(self.alloc, operand);
            if (self.cur().kind == .comma) {
                _ = self.advance();
                continue;
            }
            try self.expectPunct(.rparen);
            break;
        }
        return operands.toOwnedSlice(self.alloc);
    }

    fn parseX86Encoding(self: *Parser) ParseError![]const ast.EncOp {
        var ops: std.ArrayList(ast.EncOp) = .empty;
        while (self.cur().kind != .newline and self.cur().kind != .eof) {
            const token = self.cur();
            if (token.kind == .ident and std.mem.eql(u8, token.text, "prefix")) {
                _ = self.advance();
                const value = try self.parseHexByte(self.cur());
                _ = self.advance();
                try ops.append(self.alloc, .{ .prefix = value });
                continue;
            }
            if (token.kind == .ident and std.mem.eql(u8, token.text, "REX")) {
                _ = self.advance();
                var w = false;
                if (self.cur().kind == .dot) {
                    _ = self.advance();
                    const suffix = try self.expectIdent();
                    if (!std.mem.eql(u8, suffix, "W")) return error.InvalidSyntax;
                    w = true;
                }
                try ops.append(self.alloc, .{ .rex = .{ .w = w } });
                continue;
            }
            if (token.kind == .slash) {
                _ = self.advance();
                const selector = self.cur();
                if (selector.kind == .ident and std.mem.eql(u8, selector.text, "r")) {
                    _ = self.advance();
                    try self.expectPunct(.lparen);
                    const reg = try self.expectIdent();
                    try self.expectPunct(.comma);
                    const rm = try self.expectIdent();
                    try self.expectPunct(.rparen);
                    try ops.append(self.alloc, .{ .modrm_reg = .{ .reg = reg, .rm = rm } });
                    continue;
                }
                const ext_value = try self.parseDecimal(u8);
                if (ext_value > 7) return error.InvalidSyntax;
                try self.expectPunct(.lparen);
                const rm = try self.expectIdent();
                try self.expectPunct(.rparen);
                try ops.append(self.alloc, .{ .modrm_ext = .{ .ext = ext_value, .rm = rm } });
                continue;
            }
            if (token.kind == .ident and std.mem.eql(u8, token.text, "RIP")) {
                _ = self.advance();
                try self.expectPunct(.lparen);
                const reg = try self.expectIdent();
                try self.expectPunct(.rparen);
                try ops.append(self.alloc, .{ .rip_rel = .{ .reg = reg } });
                continue;
            }
            if (token.kind == .ident and std.mem.startsWith(u8, token.text, "imm")) {
                const suffix = token.text[3..];
                const bits = std.fmt.parseInt(u8, suffix, 10) catch return error.InvalidNumber;
                if (bits != 8 and bits != 16 and bits != 32 and bits != 64) return error.InvalidSyntax;
                _ = self.advance();
                try self.expectPunct(.lparen);
                const operand = try self.expectIdent();
                try self.expectPunct(.rparen);
                try ops.append(self.alloc, .{ .imm = .{ .width = bits / 8, .operand = operand } });
                continue;
            }
            const base = try self.parseHexByte(token);
            _ = self.advance();
            if (self.cur().kind == .plus) {
                _ = self.advance();
                const selector = try self.expectIdent();
                if (std.mem.eql(u8, selector, "cond")) {
                    const operand = try self.expectIdent();
                    try ops.append(self.alloc, .{ .opcode_cond = .{ .base = base, .operand = operand } });
                } else if (std.mem.eql(u8, selector, "r")) {
                    try self.expectPunct(.lparen);
                    const operand = try self.expectIdent();
                    try self.expectPunct(.rparen);
                    try ops.append(self.alloc, .{ .opcode_reg = .{ .base = base, .operand = operand } });
                } else {
                    return error.InvalidSyntax;
                }
                continue;
            }
            try ops.append(self.alloc, .{ .opcode = base });
        }
        if (ops.items.len == 0) return error.InvalidSyntax;
        try self.expectLineEnd();
        return ops.toOwnedSlice(self.alloc);
    }

    fn parseAarch64Encoding(self: *Parser) ParseError![]const ast.EncOp {
        var ops: std.ArrayList(ast.EncOp) = .empty;
        const base = try self.parseWord();
        try ops.append(self.alloc, .{ .word_base = base });
        while (self.cur().kind != .newline and self.cur().kind != .eof) {
            try self.expectPunct(.pipe);
            const operand = try self.expectIdent();
            try self.expectPunct(.at);
            const lsb_value = try self.parseDecimal(u32);
            if (lsb_value > 31) return error.InvalidSyntax;
            try self.expectPunct(.colon);
            const width_value = try self.parseDecimal(u32);
            if (width_value == 0 or width_value > 32) return error.InvalidSyntax;
            var scale: u32 = 1;
            if (self.cur().kind == .colon) {
                _ = self.advance();
                scale = try self.parseDecimal(u32);
                if (scale == 0) return error.InvalidSyntax;
            }
            try ops.append(self.alloc, .{ .bitfield = .{
                .operand = operand,
                .lsb = @intCast(lsb_value),
                .width = @intCast(width_value),
                .scale = @intCast(scale),
            } });
        }
        try self.expectLineEnd();
        return ops.toOwnedSlice(self.alloc);
    }

    fn parseFlagsLine(self: *Parser) ParseError!ast.FlagList {
        var flags = ast.FlagList{};
        var writes: std.ArrayList([]const u8) = .empty;
        var reads: std.ArrayList([]const u8) = .empty;
        var clobbers: std.ArrayList([]const u8) = .empty;
        while (self.cur().kind != .newline and self.cur().kind != .eof) {
            if (self.cur().kind == .comma) {
                _ = self.advance();
                continue;
            }
            const clause = try self.expectIdent();
            try self.expectPunct(.lbracket);
            var names: std.ArrayList([]const u8) = .empty;
            while (self.cur().kind != .rbracket) {
                if (self.cur().kind == .comma) {
                    _ = self.advance();
                    continue;
                }
                try names.append(self.alloc, try self.expectIdent());
            }
            _ = try self.expectKind(.rbracket);
            const slice = try names.toOwnedSlice(self.alloc);
            if (std.mem.eql(u8, clause, "writes")) {
                try writes.appendSlice(self.alloc, slice);
            } else if (std.mem.eql(u8, clause, "reads")) {
                try reads.appendSlice(self.alloc, slice);
            } else if (std.mem.eql(u8, clause, "clobbers")) {
                try clobbers.appendSlice(self.alloc, slice);
            } else {
                return error.InvalidSyntax;
            }
        }
        try self.expectLineEnd();
        flags.writes = try writes.toOwnedSlice(self.alloc);
        flags.reads = try reads.toOwnedSlice(self.alloc);
        flags.clobbers = try clobbers.toOwnedSlice(self.alloc);
        return flags;
    }

    fn parseSchedLine(self: *Parser) ParseError!ast.Sched {
        const unit = try self.expectIdent();
        var sched = ast.Sched{ .unit = unit };
        while (self.cur().kind != .newline and self.cur().kind != .eof) {
            if (self.cur().kind == .comma) {
                _ = self.advance();
                continue;
            }
            const key = try self.expectIdent();
            if (!std.mem.eql(u8, key, "lat")) return error.InvalidSyntax;
            const latency = try self.parseDecimal(u16);
            sched.latency = latency;
        }
        try self.expectLineEnd();
        return sched;
    }

    fn parsePatternNode(self: *Parser) ParseError!ast.PatNode {
        if (self.cur().kind == .lparen) {
            _ = self.advance();
            const op_name = try self.parseDottedName();
            var args: std.ArrayList(ast.PatNode) = .empty;
            while (self.cur().kind != .rparen) {
                if (self.cur().kind == .newline or self.cur().kind == .eof) return error.InvalidSyntax;
                try args.append(self.alloc, try self.parsePatternNode());
            }
            _ = try self.expectKind(.rparen);
            return .{ .op = .{
                .name = op_name,
                .args = try args.toOwnedSlice(self.alloc),
            } };
        }
        if (self.cur().kind == .minus or self.cur().kind == .number) {
            return .{ .int = try self.parseI64() };
        }
        if (self.cur().kind == .ident) {
            return .{ .leaf = try self.parseDottedName() };
        }
        return error.InvalidSyntax;
    }

    fn parsePatternLine(self: *Parser) ParseError!ast.PatNode {
        const node = try self.parsePatternNode();
        try self.expectLineEnd();
        return node;
    }

    fn parseInst(self: *Parser) ParseError!ast.Inst {
        const line = self.cur().line;
        const name = try self.expectIdent();
        try self.expectPunct(.lparen);
        const operands = try self.parseOperands();
        try self.expectPunct(.lbrace);
        try self.expectLineEnd();
        var encode_ops: []const ast.EncOp = &.{};
        var flags: ?ast.FlagList = null;
        var sched: ?ast.Sched = null;
        var pattern: ?ast.PatNode = null;
        while (true) {
            self.skipNewlines();
            if (self.cur().kind == .rbrace) {
                _ = self.advance();
                try self.expectLineEnd();
                break;
            }
            if (self.cur().kind == .eof) return error.InvalidSyntax;
            const directive = try self.expectIdent();
            try self.expectPunct(.colon);
            if (std.mem.eql(u8, directive, "encode")) {
                encode_ops = switch (self.kind) {
                    .x86_64 => try self.parseX86Encoding(),
                    .aarch64 => try self.parseAarch64Encoding(),
                };
            } else if (std.mem.eql(u8, directive, "flags")) {
                flags = try self.parseFlagsLine();
            } else if (std.mem.eql(u8, directive, "sched")) {
                sched = try self.parseSchedLine();
            } else if (std.mem.eql(u8, directive, "pattern")) {
                pattern = try self.parsePatternLine();
            } else {
                return error.InvalidSyntax;
            }
        }
        if (encode_ops.len == 0) return error.InvalidSyntax;
        return .{
            .name = name,
            .operands = operands,
            .encode = encode_ops,
            .flags = flags,
            .sched = sched,
            .pattern = pattern,
            .line = line,
        };
    }

    fn parseSpec(self: *Parser) ParseError!ast.Spec {
        self.skipNewlines();
        try self.expectIdentText("target");
        const target_name = try self.expectIdent();
        if (std.mem.eql(u8, target_name, "x86_64")) {
            self.kind = .x86_64;
        } else if (std.mem.eql(u8, target_name, "aarch64")) {
            self.kind = .aarch64;
        } else {
            return error.InvalidTarget;
        }
        try self.expectPunct(.lbrace);
        try self.expectLineEnd();
        var regclasses: std.ArrayList(ast.RegClass) = .empty;
        var enums: std.ArrayList(ast.EnumDecl) = .empty;
        var aliases: std.ArrayList(ast.AliasDecl) = .empty;
        var addrmodes: std.ArrayList(ast.AddrModeDecl) = .empty;
        var insts: std.ArrayList(ast.Inst) = .empty;
        while (true) {
            self.skipNewlines();
            if (self.cur().kind == .rbrace) {
                _ = self.advance();
                try self.expectLineEnd();
                break;
            }
            if (self.cur().kind == .eof) return error.InvalidSyntax;
            const keyword = try self.expectIdent();
            if (std.mem.eql(u8, keyword, "regclass")) {
                try regclasses.append(self.alloc, try self.parseRegClass());
            } else if (std.mem.eql(u8, keyword, "enum")) {
                try enums.append(self.alloc, try self.parseEnumDecl());
            } else if (std.mem.eql(u8, keyword, "alias")) {
                try aliases.append(self.alloc, try self.parseAlias());
            } else if (std.mem.eql(u8, keyword, "addrmode")) {
                try addrmodes.append(self.alloc, try self.parseAddrMode());
            } else if (std.mem.eql(u8, keyword, "inst")) {
                try insts.append(self.alloc, try self.parseInst());
            } else {
                return error.InvalidSyntax;
            }
        }
        self.skipNewlines();
        if (self.cur().kind != .eof) return error.UnexpectedToken;
        return .{
            .target_name = target_name,
            .kind = self.kind,
            .regclasses = try regclasses.toOwnedSlice(self.alloc),
            .enums = try enums.toOwnedSlice(self.alloc),
            .aliases = try aliases.toOwnedSlice(self.alloc),
            .addrmodes = try addrmodes.toOwnedSlice(self.alloc),
            .insts = try insts.toOwnedSlice(self.alloc),
        };
    }
};

const RegisterSplit = struct {
    prefix: []const u8,
    number: u32,
    suffix: []const u8,
};

fn splitRegisterToken(text: []const u8) ParseError!RegisterSplit {
    var digit_start: usize = 0;
    while (digit_start < text.len and !isDigit(text[digit_start])) digit_start += 1;
    if (digit_start == text.len) return error.InvalidRange;
    var digit_end = digit_start;
    while (digit_end < text.len and isDigit(text[digit_end])) digit_end += 1;
    if (digit_end != text.len) {
        for (text[digit_end..]) |c| {
            if (!isAlpha(c)) return error.InvalidRange;
        }
    }
    const number = std.fmt.parseInt(u32, text[digit_start..digit_end], 10) catch return error.InvalidRange;
    return .{
        .prefix = text[0..digit_start],
        .number = number,
        .suffix = text[digit_end..],
    };
}

pub fn parseSpec(alloc: std.mem.Allocator, source: []const u8) ParseError!ast.Spec {
    const tokens = try lex(alloc, source);
    var parser = Parser{
        .alloc = alloc,
        .tokens = tokens,
    };
    return parser.parseSpec();
}
