const std = @import("std");
const lexer = @import("lexer.zig");
const syntax = @import("syntax.zig");

const Token = lexer.Token;
const BaseType = syntax.BaseType;

pub const Error = error{
    UnexpectedToken,
    UnexpectedEof,
    UnknownOp,
    InvalidType,
    InvalidNumber,
    InvalidAlignment,
    MissingBlock,
    UnsupportedAggregateType,
    UnsupportedEnvParameter,
    UnsupportedDataRelocation,
    OutOfMemory,
};

pub const Operand = union(enum) {
    local: []const u8,
    global: []const u8,
    int: i128,
    float: []const u8,
};

pub const PhiIncoming = struct {
    label: []const u8,
    value: Operand,
};

pub const CallArg = struct {
    ty: ?BaseType,
    value: Operand,
};

pub const Inst = struct {
    result: ?[]const u8 = null,
    ty: ?BaseType = null,
    op: []const u8,
    operands: []const Operand = &.{},
    phi: []const PhiIncoming = &.{},
    call_args: []const CallArg = &.{},
    named_args: ?u32 = null,
    targets: []const []const u8 = &.{},
};

pub const Block = struct {
    name: []const u8,
    insts: []const Inst,
};

pub const Param = struct {
    name: []const u8,
    ty: BaseType,
};

pub const Function = struct {
    name: []const u8,
    exported: bool,
    ret: ?BaseType,
    params: []const Param,
    variadic: bool,
    blocks: []const Block,
};

pub const Scalar = struct {
    ty: BaseType,
    value: Operand,
};

pub const DataItem = union(enum) {
    scalar: Scalar,
    string: []const u8,
    zeros: u64,
    align_: u32,
    address: Address,

    pub const Address = struct {
        symbol: []const u8,
        offset: u64,
    };
};

pub const Data = struct {
    name: []const u8,
    exported: bool,
    alignment: ?u32,
    items: []const DataItem,
};

pub const Module = struct {
    thread_symbols: []const []const u8 = &.{},
    functions: []const Function,
    data: []const Data,
};

const Parser = struct {
    alloc: std.mem.Allocator,
    tokens: []const Token,
    pos: usize = 0,
    thread_symbols: std.ArrayList([]const u8) = .empty,

    fn atEnd(self: *const Parser) bool {
        return self.peek().kind == .eof;
    }

    fn peek(self: *const Parser) Token {
        if (self.pos >= self.tokens.len) return .{ .kind = .eof, .text = "", .line = 0 };
        return self.tokens[self.pos];
    }

    fn next(self: *Parser) Token {
        const tok = self.peek();
        if (self.pos < self.tokens.len) self.pos += 1;
        return tok;
    }

    fn expect(self: *Parser, kind: lexer.Kind) Error!Token {
        const tok = self.next();
        if (tok.kind != kind) {
            return if (tok.kind == .eof) error.UnexpectedEof else error.UnexpectedToken;
        }
        return tok;
    }

    fn expectKeyword(self: *Parser, text: []const u8) Error!void {
        const tok = try self.expect(.ident);
        if (!syntax.eq(tok.text, text)) return error.UnexpectedToken;
    }
};

// NOTE: `thread $name` marks a use of a per-thread symbol, which may be defined in another file.
fn parseThreadData(p: *Parser, alloc: std.mem.Allocator, exported: bool, data: *std.ArrayList(Data)) Error!void {
    try p.expectKeyword("data");
    try parseData(p, alloc, exported, data);
    try p.thread_symbols.append(alloc, data.items[data.items.len - 1].name);
}

pub fn parseModule(alloc: std.mem.Allocator, tokens: []const Token) Error!Module {
    var p = Parser{ .alloc = alloc, .tokens = tokens };
    var functions: std.ArrayList(Function) = .empty;
    var data: std.ArrayList(Data) = .empty;

    while (!p.atEnd()) {
        const tok = p.peek();
        if (tok.kind != .ident) return error.UnexpectedToken;
        _ = p.next();

        if (syntax.eq(tok.text, "export")) {
            const decl = p.peek();
            if (decl.kind != .ident) return error.UnexpectedToken;
            _ = p.next();

            if (syntax.eq(decl.text, "thread")) {
                try parseThreadData(&p, alloc, true, &data);
            } else if (syntax.eq(decl.text, "function")) {
                try parseFunction(&p, alloc, true, &functions);
            } else if (syntax.eq(decl.text, "data")) {
                try parseData(&p, alloc, true, &data);
            } else {
                return error.UnexpectedToken;
            }
            continue;
        }

        if (syntax.eq(tok.text, "thread")) {
            const exported = syntax.eq(p.peek().text, "export");
            if (exported) _ = p.next();
            try parseThreadData(&p, alloc, exported, &data);
            continue;
        }
        if (syntax.eq(tok.text, "function")) {
            try parseFunction(&p, alloc, false, &functions);
            continue;
        }
        if (syntax.eq(tok.text, "data")) {
            try parseData(&p, alloc, false, &data);
            continue;
        }
        if (syntax.eq(tok.text, "type")) {
            try skipTypeDef(&p);
            continue;
        }
        if (syntax.eq(tok.text, "section")) {
            skipSectionLine(&p, tok.line);
            continue;
        }

        return error.UnexpectedToken;
    }

    return .{
        .functions = try functions.toOwnedSlice(alloc),
        .thread_symbols = p.thread_symbols.items,
        .data = try data.toOwnedSlice(alloc),
    };
}

fn skipSectionLine(p: *Parser, line: u32) void {
    while (!p.atEnd() and p.peek().line == line) {
        _ = p.next();
    }
}

fn skipTypeDef(p: *Parser) Error!void {
    _ = try p.expect(.type_name);
    _ = try p.expect(.equals);

    if (p.peek().kind == .ident and syntax.eq(p.peek().text, "align")) {
        _ = p.next();
        _ = try p.expect(.number);
    }

    _ = try p.expect(.lbrace);
    var depth: usize = 1;
    while (depth > 0) {
        const tok = p.next();
        if (tok.kind == .eof) return error.UnexpectedEof;
        if (tok.kind == .lbrace) depth += 1;
        if (tok.kind == .rbrace) depth -= 1;
    }
}

fn parseFunction(
    p: *Parser,
    alloc: std.mem.Allocator,
    exported: bool,
    functions: *std.ArrayList(Function),
) Error!void {
    var ret: ?BaseType = null;
    const first = p.peek();
    if (first.kind == .ident) {
        if (syntax.eq(first.text, "void")) {
            ret = null;
        } else {
            ret = syntax.parseBaseType(first.text) orelse return error.InvalidType;
        }
        _ = p.next();
    } else if (first.kind == .type_name) {
        return error.UnsupportedAggregateType;
    }

    const name = try p.expect(.global);
    _ = try p.expect(.lparen);

    var params: std.ArrayList(Param) = .empty;
    var variadic = false;
    while (true) {
        const tok = p.peek();
        if (tok.kind == .eof) return error.UnexpectedEof;
        if (tok.kind == .rparen) {
            _ = p.next();
            break;
        }
        if (tok.kind == .ellipsis) {
            _ = p.next();
            variadic = true;
            if (p.peek().kind == .comma) _ = p.next();
            _ = try p.expect(.rparen);
            break;
        }
        if (tok.kind == .ident and syntax.eq(tok.text, "env")) {
            return error.UnsupportedEnvParameter;
        }
        if (tok.kind == .type_name) return error.UnsupportedAggregateType;
        if (tok.kind != .ident) return error.UnexpectedToken;

        _ = p.next();
        const ty = syntax.parseBaseType(tok.text) orelse return error.InvalidType;
        const pname = try p.expect(.local);
        try params.append(alloc, .{ .name = pname.text, .ty = ty });

        const sep = p.peek();
        if (sep.kind == .comma) {
            _ = p.next();
            continue;
        }
        if (sep.kind == .rparen) {
            _ = p.next();
            break;
        }
        return if (sep.kind == .eof) error.UnexpectedEof else error.UnexpectedToken;
    }

    _ = try p.expect(.lbrace);

    var blocks: std.ArrayList(Block) = .empty;
    var current_name: ?[]const u8 = null;
    var current_insts: std.ArrayList(Inst) = .empty;

    while (p.peek().kind != .rbrace) {
        const tok = p.peek();
        if (tok.kind == .eof) return error.UnexpectedEof;
        if (tok.kind == .label) {
            _ = p.next();
            if (current_name) |name_text| {
                try blocks.append(alloc, .{
                    .name = name_text,
                    .insts = try current_insts.toOwnedSlice(alloc),
                });
                current_insts = .empty;
            }
            current_name = tok.text;
            continue;
        }

        if (current_name == null) current_name = "start";
        const inst = try parseInst(p, alloc);
        try current_insts.append(alloc, inst);
    }
    _ = p.next();

    if (current_name) |name_text| {
        try blocks.append(alloc, .{
            .name = name_text,
            .insts = try current_insts.toOwnedSlice(alloc),
        });
    } else {
        return error.MissingBlock;
    }

    try functions.append(alloc, .{
        .name = name.text,
        .exported = exported,
        .ret = ret,
        .params = try params.toOwnedSlice(alloc),
        .variadic = variadic,
        .blocks = try blocks.toOwnedSlice(alloc),
    });
}

fn parseInst(p: *Parser, alloc: std.mem.Allocator) Error!Inst {
    const first = p.peek();
    if (first.kind == .local) {
        return parseAssignment(p, alloc);
    }
    if (first.kind != .ident) return error.UnexpectedToken;

    _ = p.next();
    const op = first.text;

    if (syntax.isStoreOp(op)) {
        const operands = try parseTwoOperands(p, alloc);
        return .{ .op = op, .operands = operands };
    }

    if (syntax.eq(op, "vastart")) {
        const list = try parseOperand(p);
        return .{ .op = op, .operands = try oneOperand(alloc, list) };
    }

    if (syntax.eq(op, "call")) {
        const call = try parseCall(p, alloc);
        return .{
            .op = op,
            .operands = try oneOperand(alloc, call.callee),
            .call_args = call.args,
            .named_args = call.named_args,
        };
    }

    if (syntax.eq(op, "jmp")) {
        const target = try p.expect(.label);
        return .{
            .op = op,
            .targets = try alloc.dupe([]const u8, &.{target.text}),
        };
    }

    if (syntax.eq(op, "jnz")) {
        const cond = try parseOperand(p);
        _ = try p.expect(.comma);
        const then_label = try p.expect(.label);
        _ = try p.expect(.comma);
        const else_label = try p.expect(.label);
        return .{
            .op = op,
            .operands = try oneOperand(alloc, cond),
            .targets = try alloc.dupe([]const u8, &.{ then_label.text, else_label.text }),
        };
    }

    if (syntax.eq(op, "ret")) {
        const next_kind = p.peek().kind;
        if (next_kind == .rbrace or next_kind == .label or next_kind == .eof) {
            return .{ .op = op };
        }
        const value = try parseOperand(p);
        return .{
            .op = op,
            .operands = try oneOperand(alloc, value),
        };
    }

    if (syntax.eq(op, "hlt")) {
        return .{ .op = op };
    }

    return error.UnknownOp;
}

fn parseAssignment(p: *Parser, alloc: std.mem.Allocator) Error!Inst {
    const result = p.next();
    _ = try p.expect(.equals);

    const ty_tok = p.next();
    if (ty_tok.kind == .type_name) return error.UnsupportedAggregateType;
    if (ty_tok.kind == .eof) return error.UnexpectedEof;
    if (ty_tok.kind != .ident) return error.UnexpectedToken;
    const ty = syntax.parseBaseType(ty_tok.text) orelse return error.InvalidType;

    const op_tok = try p.expect(.ident);
    const op = op_tok.text;

    if (syntax.eq(op, "phi")) {
        var incoming: std.ArrayList(PhiIncoming) = .empty;
        while (true) {
            const label = try p.expect(.label);
            const value = try parseOperand(p);
            try incoming.append(alloc, .{ .label = label.text, .value = value });

            if (p.peek().kind == .comma) {
                _ = p.next();
                if (p.peek().kind != .label) return error.UnexpectedToken;
                continue;
            }
            break;
        }
        return .{
            .result = result.text,
            .ty = ty,
            .op = op,
            .phi = try incoming.toOwnedSlice(alloc),
        };
    }

    if (syntax.eq(op, "call")) {
        const call = try parseCall(p, alloc);
        return .{
            .result = result.text,
            .ty = ty,
            .op = op,
            .operands = try oneOperand(alloc, call.callee),
            .call_args = call.args,
            .named_args = call.named_args,
        };
    }

    if (syntax.isStoreOp(op)) return error.UnexpectedToken;

    if (syntax.isArithBinary(op) or syntax.parseComparison(op) != null) {
        return .{
            .result = result.text,
            .ty = ty,
            .op = op,
            .operands = try parseTwoOperands(p, alloc),
        };
    }

    if (syntax.isUnaryAssignment(op)) {
        const value = try parseOperand(p);
        return .{
            .result = result.text,
            .ty = ty,
            .op = op,
            .operands = try oneOperand(alloc, value),
        };
    }

    return error.UnknownOp;
}

const ParsedCall = struct {
    callee: Operand,
    args: []CallArg,
    named_args: ?u32,
};

fn parseCall(p: *Parser, alloc: std.mem.Allocator) Error!ParsedCall {
    const callee = try parseOperand(p);
    _ = try p.expect(.lparen);

    var args: std.ArrayList(CallArg) = .empty;
    var named_args: ?u32 = null;
    while (true) {
        const tok = p.peek();
        if (tok.kind == .eof) return error.UnexpectedEof;
        if (tok.kind == .rparen) {
            _ = p.next();
            break;
        }
        if (tok.kind == .ellipsis) {
            _ = p.next();
            named_args = @intCast(args.items.len);
            if (p.peek().kind == .comma) _ = p.next();
            continue;
        }
        if (tok.kind == .ident and syntax.eq(tok.text, "env")) {
            return error.UnsupportedEnvParameter;
        }
        if (tok.kind == .type_name) return error.UnsupportedAggregateType;

        if (tok.kind == .ident) {
            const ty = syntax.parseBaseType(tok.text) orelse return error.UnexpectedToken;
            _ = p.next();
            const value = try parseOperand(p);
            try args.append(alloc, .{ .ty = ty, .value = value });
        } else {
            const value = try parseOperand(p);
            try args.append(alloc, .{ .ty = null, .value = value });
        }

        const sep = p.peek();
        if (sep.kind == .comma) {
            _ = p.next();
            continue;
        }
        if (sep.kind == .rparen) {
            _ = p.next();
            break;
        }
        return if (sep.kind == .eof) error.UnexpectedEof else error.UnexpectedToken;
    }

    return .{
        .callee = callee,
        .args = try args.toOwnedSlice(alloc),
        .named_args = named_args,
    };
}

fn parseOperand(p: *Parser) Error!Operand {
    const tok = p.peek();
    switch (tok.kind) {
        .local => {
            _ = p.next();
            return .{ .local = tok.text };
        },
        .global => {
            _ = p.next();
            return .{ .global = tok.text };
        },
        .ident => {
            if (!syntax.eq(tok.text, "thread")) return error.UnexpectedToken;
            _ = p.next();
            const name = try p.expect(.global);
            try p.thread_symbols.append(p.alloc, name.text);
            return .{ .global = name.text };
        },
        .number => {
            _ = p.next();
            const value = syntax.parseInteger(tok.text) catch return error.InvalidNumber;
            return .{ .int = value };
        },
        .float => {
            _ = p.next();
            return .{ .float = tok.text };
        },
        .eof => return error.UnexpectedEof,
        else => return error.UnexpectedToken,
    }
}

fn parseTwoOperands(p: *Parser, alloc: std.mem.Allocator) Error![]Operand {
    const lhs = try parseOperand(p);
    _ = try p.expect(.comma);
    const rhs = try parseOperand(p);
    return try alloc.dupe(Operand, &.{ lhs, rhs });
}

fn oneOperand(alloc: std.mem.Allocator, value: Operand) Error![]Operand {
    return try alloc.dupe(Operand, &.{value});
}

fn parseData(
    p: *Parser,
    alloc: std.mem.Allocator,
    exported: bool,
    data: *std.ArrayList(Data),
) Error!void {
    const name = try p.expect(.global);
    _ = try p.expect(.equals);

    var alignment_override: ?u32 = null;
    if (p.peek().kind == .ident and syntax.eq(p.peek().text, "align")) {
        _ = p.next();
        alignment_override = try parseAlignment(p);
    }

    _ = try p.expect(.lbrace);
    var items: std.ArrayList(DataItem) = .empty;

    while (true) {
        const tok = p.peek();
        if (tok.kind == .eof) return error.UnexpectedEof;
        if (tok.kind == .rbrace) {
            _ = p.next();
            break;
        }
        if (tok.kind == .comma) {
            _ = p.next();
            continue;
        }
        if (tok.kind != .ident) return error.UnexpectedToken;

        if (syntax.eq(tok.text, "z")) {
            _ = p.next();
            const count = try parseZeroCount(p);
            try items.append(alloc, .{ .zeros = count });
            continue;
        }
        if (syntax.eq(tok.text, "align")) {
            _ = p.next();
            const a = try parseAlignment(p);
            try items.append(alloc, .{ .align_ = a });
            continue;
        }

        const ty = syntax.parseBaseType(tok.text) orelse return error.UnexpectedToken;
        _ = p.next();

        var got_value = false;
        while (true) {
            const next_tok = p.peek();
            if (next_tok.kind == .eof) return error.UnexpectedEof;
            if (next_tok.kind == .rbrace) break;
            if (next_tok.kind == .comma) {
                _ = p.next();
                const after = p.peek();
                if (after.kind == .rbrace or after.kind == .eof) break;
                if (after.kind == .ident and isDataGroupStart(after.text)) break;
                continue;
            }
            if (next_tok.kind == .ident and isDataGroupStart(next_tok.text)) break;

            if (next_tok.kind == .global) {
                if (ty != .l) return error.UnsupportedDataRelocation;
                _ = p.next();
                var offset: u64 = 0;
                if (p.peek().kind == .plus) {
                    _ = p.next();
                    const number = try p.expect(.number);
                    offset = std.fmt.parseInt(u64, number.text, 10) catch return error.InvalidNumber;
                }
                try items.append(alloc, .{ .address = .{ .symbol = next_tok.text, .offset = offset } });
                got_value = true;
                continue;
            }

            if (ty == .b and next_tok.kind == .string) {
                _ = p.next();
                try items.append(alloc, .{ .string = next_tok.text });
                got_value = true;
                continue;
            }

            if (next_tok.kind == .number) {
                _ = p.next();
                const value = syntax.parseInteger(next_tok.text) catch return error.InvalidNumber;
                try items.append(alloc, .{ .scalar = .{ .ty = ty, .value = .{ .int = value } } });
                got_value = true;
                continue;
            }
            if (next_tok.kind == .float) {
                _ = p.next();
                try items.append(alloc, .{ .scalar = .{ .ty = ty, .value = .{ .float = next_tok.text } } });
                got_value = true;
                continue;
            }

            return error.UnexpectedToken;
        }
        if (!got_value) return error.UnexpectedToken;
    }

    try data.append(alloc, .{
        .name = name.text,
        .exported = exported,
        .alignment = alignment_override,
        .items = try items.toOwnedSlice(alloc),
    });
}

fn isDataGroupStart(text: []const u8) bool {
    return syntax.parseBaseType(text) != null or syntax.eq(text, "z") or syntax.eq(text, "align");
}

fn parseAlignment(p: *Parser) Error!u32 {
    const tok = try p.expect(.number);
    const value = syntax.parseInteger(tok.text) catch return error.InvalidNumber;
    if (value <= 0 or value > std.math.maxInt(u32)) return error.InvalidAlignment;
    const alignment: u32 = @intCast(value);
    if (!std.math.isPowerOfTwo(alignment)) return error.InvalidAlignment;
    return alignment;
}

fn parseZeroCount(p: *Parser) Error!u64 {
    const tok = try p.expect(.number);
    const value = syntax.parseInteger(tok.text) catch return error.InvalidNumber;
    if (value < 0) return error.InvalidNumber;
    return std.math.cast(u64, value) orelse error.InvalidNumber;
}
