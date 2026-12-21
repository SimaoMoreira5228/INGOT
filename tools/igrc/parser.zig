const std = @import("std");
const ast = @import("ast.zig");

const Token = union(enum) {
    lparen,
    rparen,
    arrow,
    colon,
    atom: []const u8,
};

pub const ParseError = error{
    InvalidRule,
    OutOfMemory,
};

const Lexer = struct {
    source: []const u8,
    pos: usize = 0,

    fn next(self: *Lexer) ParseError!?Token {
        while (self.pos < self.source.len) {
            const c = self.source[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.pos += 1;
                continue;
            }
            if (c == ';' or c == '#') {
                while (self.pos < self.source.len and self.source[self.pos] != '\n') {
                    self.pos += 1;
                }
                continue;
            }
            break;
        }
        if (self.pos >= self.source.len) return null;

        const c = self.source[self.pos];
        if (c == '(') {
            self.pos += 1;
            return .lparen;
        }
        if (c == ')') {
            self.pos += 1;
            return .rparen;
        }
        if (c == ':') {
            self.pos += 1;
            return .colon;
        }
        if (c == '=') {
            if (self.pos + 1 >= self.source.len or self.source[self.pos + 1] != '>') return error.InvalidRule;
            self.pos += 2;
            return .arrow;
        }

        const start = self.pos;
        while (self.pos < self.source.len) {
            const ch = self.source[self.pos];
            if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n' or ch == '(' or ch == ')' or ch == ':' or ch == ';' or ch == '#') break;
            if (ch == '=') {
                if (self.pos + 1 < self.source.len and self.source[self.pos + 1] == '>') break;
                return error.InvalidRule;
            }
            self.pos += 1;
        }
        if (self.pos == start) return error.InvalidRule;
        return .{ .atom = self.source[start..self.pos] };
    }
};

const ParseMode = enum {
    lhs,
    rhs,
};

const Parser = struct {
    alloc: std.mem.Allocator,
    tokens: []Token,
    pos: usize = 0,

    fn peek(self: *Parser) ?Token {
        if (self.pos >= self.tokens.len) return null;
        return self.tokens[self.pos];
    }

    fn next(self: *Parser) ParseError!Token {
        const token = self.peek() orelse return error.InvalidRule;
        self.pos += 1;
        return token;
    }

    fn expectToken(self: *Parser, expected: Token) ParseError!void {
        const token = try self.next();
        if (std.meta.activeTag(token) != std.meta.activeTag(expected)) return error.InvalidRule;
    }

    fn expectAtom(self: *Parser, text: []const u8) ParseError!void {
        const token = try self.next();
        switch (token) {
            .atom => |a| if (std.mem.eql(u8, a, text)) return,
            else => {},
        }
        return error.InvalidRule;
    }

    fn nextAtom(self: *Parser) ParseError![]const u8 {
        const token = try self.next();
        return switch (token) {
            .atom => |a| a,
            else => error.InvalidRule,
        };
    }

    fn parseIdentifier(self: *Parser) ParseError![]const u8 {
        const name = try self.nextAtom();
        if (!ast.isIdentifier(name)) return error.InvalidRule;
        return name;
    }

    fn parseRules(self: *Parser) ParseError![]ast.Rule {
        var rules: std.ArrayList(ast.Rule) = .empty;
        while (self.peek() != null) {
            try rules.append(self.alloc, try self.parseRule());
        }
        return rules.toOwnedSlice(self.alloc);
    }

    fn parseRule(self: *Parser) ParseError!ast.Rule {
        try self.expectAtom("rule");
        const name = try self.parseIdentifier();
        if (self.peek()) |token| {
            if (token == .colon) _ = try self.next();
        }
        const lhs = try self.parseNode(.lhs);
        var guards: std.ArrayList(ast.Guard) = .empty;
        if (self.peek()) |token| {
            switch (token) {
                .atom => |a| {
                    if (std.mem.eql(u8, a, "if")) {
                        _ = try self.next();
                        while (true) {
                            const tok = self.peek() orelse return error.InvalidRule;
                            if (tok == .arrow) break;
                            try guards.append(self.alloc, try self.parseGuard());
                        }
                    }
                },
                else => {},
            }
        }
        try self.expectToken(.arrow);
        const rhs = try self.parseNode(.rhs);
        return .{
            .name = name,
            .lhs = lhs,
            .guards = try guards.toOwnedSlice(self.alloc),
            .rhs = rhs,
        };
    }

    fn parseNode(self: *Parser, mode: ParseMode) ParseError!ast.Node {
        const token = self.peek() orelse return error.InvalidRule;
        switch (token) {
            .lparen => {
                _ = try self.next();
                const op_name = try self.nextAtom();
                if (std.mem.eql(u8, op_name, "const")) {
                    const arg = try self.nextAtom();
                    try self.expectToken(.rparen);
                    if (std.fmt.parseInt(i128, arg, 10)) |value| {
                        return .{ .const_lit = value };
                    } else |_| {
                        if (!ast.isIdentifier(arg)) return error.InvalidRule;
                        return .{ .const_var = arg };
                    }
                }
                const op = opFromName(op_name) orelse return error.InvalidRule;
                const arity = op.arity();
                var operands: std.ArrayList(ast.Node) = .empty;
                var flag_names: std.ArrayList([]const u8) = .empty;
                while (true) {
                    const tok = self.peek() orelse return error.InvalidRule;
                    if (tok == .rparen) {
                        _ = try self.next();
                        break;
                    }
                    if (operands.items.len >= arity) {
                        const atom = try self.nextAtom();
                        if (!std.mem.eql(u8, atom, "*") and !isFlagName(atom)) return error.InvalidRule;
                        try flag_names.append(self.alloc, atom);
                        continue;
                    }
                    try operands.append(self.alloc, try self.parseNode(mode));
                }
                if (operands.items.len != arity) return error.InvalidRule;
                const flags = try self.parseFlags(flag_names.items, mode);
                return .{ .operation = .{
                    .op = op,
                    .operands = try operands.toOwnedSlice(self.alloc),
                    .flags = flags,
                } };
            },
            .atom => |a| {
                _ = try self.next();
                if (!ast.isIdentifier(a)) return error.InvalidRule;
                return .{ .var_ = a };
            },
            else => return error.InvalidRule,
        }
    }

    fn parseFlags(self: *Parser, names: []const []const u8, mode: ParseMode) ParseError!ast.Flags {
        _ = self;
        var flags: ast.Flags = .{};
        if (names.len == 0) {
            if (mode == .lhs) flags.any = true;
            return flags;
        }
        var wildcard = false;
        for (names) |name| {
            if (std.mem.eql(u8, name, "*")) {
                wildcard = true;
                continue;
            }
            if (!ast.setFlag(&flags, name)) return error.InvalidRule;
        }
        if (wildcard) {
            if (mode == .rhs or names.len != 1) return error.InvalidRule;
            flags = .{ .any = true };
        }
        return flags;
    }

    fn parseGuard(self: *Parser) ParseError!ast.Guard {
        try self.expectToken(.lparen);
        const head = try self.nextAtom();
        if (std.mem.eql(u8, head, "is_int")) {
            const name = try self.parseIdentifier();
            try self.expectToken(.rparen);
            return .{ .is_int = name };
        }
        if (std.mem.eql(u8, head, "is_float")) {
            const name = try self.parseIdentifier();
            try self.expectToken(.rparen);
            return .{ .is_float = name };
        }
        if (std.mem.eql(u8, head, "same_type")) {
            const a = try self.parseIdentifier();
            const b = try self.parseIdentifier();
            try self.expectToken(.rparen);
            return .{ .same_type = .{ .a = a, .b = b } };
        }
        if (std.mem.eql(u8, head, "width")) {
            const name = try self.parseIdentifier();
            const bits_text = try self.nextAtom();
            const bits = std.fmt.parseInt(u16, bits_text, 10) catch return error.InvalidRule;
            if (bits == 0) return error.InvalidRule;
            try self.expectToken(.rparen);
            return .{ .width = .{ .name = name, .bits = bits } };
        }
        if (std.mem.eql(u8, head, "pow2") or std.mem.eql(u8, head, "is_power_of_two")) {
            const name = try self.parseIdentifier();
            try self.expectToken(.rparen);
            return .{ .pow2 = name };
        }
        if (std.mem.eql(u8, head, "nonzero") or std.mem.eql(u8, head, "is_nonzero")) {
            const name = try self.parseIdentifier();
            try self.expectToken(.rparen);
            return .{ .nonzero = name };
        }
        if (std.mem.eql(u8, head, "one")) {
            const name = try self.parseIdentifier();
            try self.expectToken(.rparen);
            return .{ .one = name };
        }
        return error.InvalidRule;
    }
};

fn opFromName(name: []const u8) ?ast.Op {
    const map = [_]struct { []const u8, ast.Op }{
        .{ "add", .add },
        .{ "sub", .sub },
        .{ "mul", .mul },
        .{ "and", .and_ },
        .{ "or", .or_ },
        .{ "xor", .xor },
        .{ "shl", .shl },
        .{ "lshr", .lshr },
        .{ "ashr", .ashr },
        .{ "fadd", .fadd },
        .{ "fsub", .fsub },
        .{ "fmul", .fmul },
        .{ "fdiv", .fdiv },
        .{ "fneg", .fneg },
        .{ "fabs", .fabs },
        .{ "select", .select },
        .{ "icmp.eq", .icmp_eq },
        .{ "icmp.ne", .icmp_ne },
        .{ "icmp.ult", .icmp_ult },
        .{ "icmp.ule", .icmp_ule },
        .{ "icmp.ugt", .icmp_ugt },
        .{ "icmp.uge", .icmp_uge },
        .{ "icmp.slt", .icmp_slt },
        .{ "icmp.sle", .icmp_sle },
        .{ "icmp.sgt", .icmp_sgt },
        .{ "icmp.sge", .icmp_sge },
    };
    for (map) |entry| {
        if (std.mem.eql(u8, name, entry[0])) return entry[1];
    }
    return null;
}

fn isFlagName(name: []const u8) bool {
    for (ast.flag_names) |flag| {
        if (std.mem.eql(u8, name, flag)) return true;
    }
    return false;
}

pub fn parseRules(alloc: std.mem.Allocator, source: []const u8) ParseError![]ast.Rule {
    var lexer: Lexer = .{ .source = source };
    var tokens: std.ArrayList(Token) = .empty;
    while (try lexer.next()) |token| {
        try tokens.append(alloc, token);
    }
    var parser: Parser = .{
        .alloc = alloc,
        .tokens = try tokens.toOwnedSlice(alloc),
    };
    return parser.parseRules();
}
