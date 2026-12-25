const std = @import("std");
const ir = @import("../mod.zig");
const callconv_mod = @import("../callconv.zig");
const types = @import("../types.zig");
const inst = @import("inst_parser.zig");
const lexer = @import("lexer.zig");
const syntax = @import("syntax.zig");
const gc_text = @import("gc.zig");

const Token = lexer.Token;
const Kind = lexer.Kind;
const Type = types.Type;

const eq = syntax.eq;
const parseUnsigned = syntax.parseUnsigned;
const parseIntBytes = syntax.parseIntBytes;
const parseFloatBits = syntax.parseFloatBits;
const parseCallingConvention = syntax.parseCallingConvention;
const setFlag = syntax.setFlag;

pub const Error = error{
    UnexpectedToken,
    UnexpectedEof,
    InvalidToken,
    UnknownOp,
    InvalidType,
    InvalidNumber,
    InvalidFlag,
    InvalidPredicate,
    InvalidOrdering,
    InvalidConst,
    InvalidAttribute,
    InvalidAssignment,
    MissingAssignment,
    DuplicateValue,
    DuplicateBlock,
    DuplicateFunction,
    DuplicateGlobal,
    DuplicateCallConv,
    InvalidCallConv,
    DuplicateGcStrategy,
    InvalidGcStrategy,
    UndefinedValue,
    UndefinedBlock,
    UndefinedGlobal,
    TypeMismatch,
    TrailingTokens,
    InvalidGlobal,
    InvalidSourceFile,
    InvalidAliasClass,
    InstructionOutsideBlock,
    OutOfMemory,
};

const PendingGlobal = struct {
    value: *ir.Value,
    name: []const u8,
};

pub const Parser = struct {
    gpa: std.mem.Allocator,
    ctx: *ir.Context,
    tokens: []const Token,
    pos: usize = 0,
    module: *ir.Module = undefined,
    value_map: std.StringHashMap(*ir.Value) = undefined,
    block_map: std.StringHashMap(*ir.Block) = undefined,
    signatures: std.StringHashMap(*const Type) = undefined,
    pending_globals: std.ArrayList(PendingGlobal) = .empty,
    allow_unassigned: bool = false,
    assign_locations: bool = false,
    default_source_path: ?[]const u8 = null,
    current_loc: ?ir.SourceLoc = null,

    fn atEnd(self: *Parser) bool {
        return self.pos >= self.tokens.len;
    }

    pub fn peek(self: *Parser) Token {
        if (self.atEnd()) return .{ .kind = .eof, .text = "" };
        return self.tokens[self.pos];
    }

    pub fn next(self: *Parser) Token {
        const tok = self.peek();
        if (!self.atEnd()) self.pos += 1;
        return tok;
    }

    pub fn check(self: *Parser, kind: Kind) bool {
        return self.peek().kind == kind;
    }

    pub fn match(self: *Parser, kind: Kind) bool {
        if (!self.check(kind)) return false;
        self.pos += 1;
        return true;
    }

    pub fn expect(self: *Parser, kind: Kind) Error!Token {
        if (self.check(kind)) return self.next();
        if (self.atEnd()) return error.UnexpectedEof;
        return error.UnexpectedToken;
    }

    fn matchIdent(self: *Parser, text: []const u8) bool {
        const tok = self.peek();
        if (tok.kind != .ident) return false;
        if (!eq(tok.text, text)) return false;
        self.pos += 1;
        return true;
    }

    pub fn expectWord(self: *Parser, text: []const u8) Error!void {
        const tok = self.peek();
        if (tok.kind != .ident or !eq(tok.text, text)) return error.UnexpectedToken;
        self.pos += 1;
    }

    pub fn parse(self: *Parser) Error!*ir.Module {
        var wrapped = false;
        var closed = false;
        if (self.matchIdent("module")) {
            const name_tok = try self.expect(.global);
            _ = try self.expect(.lbrace);
            self.module = try self.ctx.createModule(name_tok.text);
            wrapped = true;
        } else {
            self.module = try self.ctx.createModule("");
        }

        try self.prescanSignatures();

        while (true) {
            if (self.atEnd()) break;
            if (wrapped and self.check(.rbrace)) {
                self.pos += 1;
                closed = true;
                break;
            }
            try self.parseTopLevel();
        }

        if (wrapped and !closed) return error.UnexpectedEof;
        if (!self.atEnd()) return error.TrailingTokens;

        try self.resolveGlobals();
        try self.resolveCalls();
        return self.module;
    }

    fn prescanSignatures(self: *Parser) Error!void {
        var i: usize = 0;
        while (i < self.tokens.len) : (i += 1) {
            const tok = self.tokens[i];
            if (tok.kind != .ident or !eq(tok.text, "func")) continue;

            var j = i + 1;
            if (j + 1 < self.tokens.len and self.tokens[j].kind == .ident and
                eq(self.tokens[j].text, "callconv") and self.tokens[j + 1].kind == .global)
            {
                j += 2;
            } else if (j < self.tokens.len and self.tokens[j].kind == .ident and
                parseCallingConvention(self.tokens[j].text) != null)
            {
                j += 1;
            }
            if (j >= self.tokens.len or self.tokens[j].kind != .global) continue;
            const name = self.tokens[j].text;
            j += 1;
            if (j >= self.tokens.len or self.tokens[j].kind != .lparen) continue;

            var depth: usize = 0;
            while (j < self.tokens.len) : (j += 1) {
                if (self.tokens[j].kind == .lparen) depth += 1;
                if (self.tokens[j].kind == .rparen) {
                    depth -= 1;
                    if (depth == 0) {
                        j += 1;
                        break;
                    }
                }
            }
            if (j >= self.tokens.len or self.tokens[j].kind != .arrow) continue;
            j += 1;

            const saved = self.pos;
            self.pos = j;
            const ret_ty = try self.parseType();
            self.pos = saved;
            if (!self.signatures.contains(name)) {
                try self.signatures.put(name, ret_ty);
            }

            while (j < self.tokens.len and self.tokens[j].kind != .lbrace) : (j += 1) {}
            if (j >= self.tokens.len) continue;
            var brace_depth: usize = 0;
            while (j < self.tokens.len) : (j += 1) {
                if (self.tokens[j].kind == .lbrace) brace_depth += 1;
                if (self.tokens[j].kind == .rbrace) {
                    brace_depth -= 1;
                    if (brace_depth == 0) break;
                }
            }
            i = j;
        }
    }

    fn parseTopLevel(self: *Parser) Error!void {
        const tok = self.peek();
        if (tok.kind != .ident) return error.UnexpectedToken;

        if (eq(tok.text, "local")) return self.parseLinked(.local);
        if (eq(tok.text, "weak")) return self.parseLinked(.weak);
        if (eq(tok.text, "func")) return self.parseFunction();
        if (eq(tok.text, "alias")) return self.parseAlias();
        if (eq(tok.text, "callconv")) return self.parseCallConv();
        if (eq(tok.text, "gcstrategy")) return gc_text.parseStrategy(self);
        if (eq(tok.text, "file")) return self.parseSourceFile();
        if (eq(tok.text, "global")) {
            self.pos += 1;
            return self.parseGlobal(false, false);
        }
        if (eq(tok.text, "extern")) {
            self.pos += 1;
            return self.parseGlobal(true, false);
        }
        if (eq(tok.text, "const")) {
            self.pos += 1;
            const keyword = try self.expect(.ident);
            if (eq(keyword.text, "global")) return self.parseGlobal(false, true);
            if (eq(keyword.text, "extern")) return self.parseGlobal(true, true);
            return error.UnexpectedToken;
        }
        return error.UnexpectedToken;
    }

    fn parseLinked(self: *Parser, linkage: ir.Linkage) Error!void {
        self.pos += 1;
        const function_count = self.module.functions.items.len;
        const global_count = self.module.globals.items.len;
        try self.parseTopLevel();

        if (self.module.functions.items.len > function_count) {
            self.module.functions.items[function_count].linkage = linkage;
        } else if (self.module.globals.items.len > global_count) {
            self.module.globals.items[global_count].linkage = linkage;
        } else {
            return error.UnexpectedToken;
        }
    }

    pub fn resolveType(self: *Parser, text: []const u8) Error!*const Type {
        return syntax.resolveType(self.ctx, text);
    }

    pub fn parseType(self: *Parser) Error!*const Type {
        if (self.match(.lparen)) {
            var elems: std.ArrayList(*const Type) = .empty;
            defer elems.deinit(self.gpa);
            if (self.check(.rparen)) return error.InvalidType;
            while (true) {
                const elem = try self.parseType();
                try elems.append(self.gpa, elem);
                if (!self.match(.comma)) break;
            }
            _ = try self.expect(.rparen);
            return self.ctx.typeTuple(elems.items);
        }
        const tok = try self.expect(.ident);
        return self.resolveType(tok.text);
    }

    fn isClauseHeader(self: *Parser) bool {
        if (self.pos + 1 >= self.tokens.len) return false;
        if (self.tokens[self.pos].kind != .ident) return false;
        if (self.tokens[self.pos + 1].kind != .colon) return false;
        const text = self.tokens[self.pos].text;
        return eq(text, "args") or eq(text, "fp_args") or eq(text, "returns") or
            eq(text, "preserved") or eq(text, "stack");
    }

    fn parseRegisterList(self: *Parser, out: *std.ArrayList([]const u8)) Error!void {
        while (!self.check(.rbrace) and !self.isClauseHeader()) {
            const tok = self.peek();
            if (tok.kind != .ident) return error.InvalidCallConv;
            self.pos += 1;
            try out.append(self.gpa, tok.text);
        }
    }

    fn parseAlias(self: *Parser) Error!void {
        try self.expectWord("alias");
        const name_tok = try self.expect(.global);
        var parent_name: ?[]const u8 = null;
        if (self.match(.colon)) {
            const parent_tok = try self.expect(.global);
            parent_name = parent_tok.text;
        }
        _ = self.module.defineAliasClass(name_tok.text, parent_name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidAliasClass => return error.InvalidAliasClass,
        };
    }

    fn parseCallConv(self: *Parser) Error!void {
        try self.expectWord("callconv");
        const name_tok = try self.expect(.global);
        try self.expectWord("on");
        const target_tok = try self.expect(.ident);
        const target = callconv_mod.TargetArch.parseName(target_tok.text) orelse return error.InvalidCallConv;
        _ = try self.expect(.lbrace);

        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(self.gpa);
        var fp_args: std.ArrayList([]const u8) = .empty;
        defer fp_args.deinit(self.gpa);
        var returns: std.ArrayList([]const u8) = .empty;
        defer returns.deinit(self.gpa);
        var preserved: std.ArrayList([]const u8) = .empty;
        defer preserved.deinit(self.gpa);
        var stack_align: u32 = 16;
        var red_zone = true;

        while (!self.check(.rbrace)) {
            const key_tok = try self.expect(.ident);
            _ = try self.expect(.colon);
            if (eq(key_tok.text, "args")) {
                try self.parseRegisterList(&args);
            } else if (eq(key_tok.text, "fp_args")) {
                try self.parseRegisterList(&fp_args);
            } else if (eq(key_tok.text, "returns")) {
                try self.parseRegisterList(&returns);
            } else if (eq(key_tok.text, "preserved")) {
                try self.parseRegisterList(&preserved);
                if (preserved.items.len == 1 and eq(preserved.items[0], "none")) {
                    preserved.clearRetainingCapacity();
                } else {
                    for (preserved.items) |reg| {
                        if (eq(reg, "none")) return error.InvalidCallConv;
                    }
                }
            } else if (eq(key_tok.text, "stack")) {
                const align_kw = try self.expect(.ident);
                if (!eq(align_kw.text, "align")) return error.InvalidCallConv;
                const align_tok = try self.expect(.int);
                stack_align = parseUnsigned(u32, align_tok.text) catch return error.InvalidNumber;
                if (self.match(.comma)) {
                    const zone_kw = try self.expect(.ident);
                    if (eq(zone_kw.text, "no")) {
                        try self.expectWord("red");
                        try self.expectWord("zone");
                        red_zone = false;
                    } else if (eq(zone_kw.text, "red")) {
                        try self.expectWord("zone");
                        red_zone = true;
                    } else {
                        return error.InvalidCallConv;
                    }
                }
            } else {
                return error.InvalidCallConv;
            }
        }
        _ = try self.expect(.rbrace);

        _ = self.module.addCallConv(.{
            .name = name_tok.text,
            .target = target,
            .args = args.items,
            .fp_args = fp_args.items,
            .returns = returns.items,
            .preserved = preserved.items,
            .stack_align = stack_align,
            .red_zone = red_zone,
        }) catch |err| switch (err) {
            error.DuplicateCallConv => return error.DuplicateCallConv,
            error.OutOfMemory => return error.OutOfMemory,
        };
    }

    fn parseSourceFile(self: *Parser) Error!void {
        try self.expectWord("file");
        const index_tok = try self.expect(.global);
        const index = parseUnsigned(u32, index_tok.text) catch return error.InvalidSourceFile;
        const path_tok = try self.expect(.string);
        const id = self.module.addSourceFile(path_tok.text) catch return error.OutOfMemory;
        if (id != index) return error.InvalidSourceFile;
    }

    fn parseFunction(self: *Parser) Error!void {
        try self.expectWord("func");

        var cc: ir.CallingConvention = .c;
        if (self.peek().kind == .ident) {
            if (eq(self.peek().text, "callconv")) {
                self.pos += 1;
                const cc_name = try self.expect(.global);
                cc = .{ .custom = try self.ctx.alloc.dupe(u8, cc_name.text) };
            } else if (parseCallingConvention(self.peek().text)) |parsed| {
                cc = parsed;
                self.pos += 1;
            }
        }

        const name_tok = try self.expect(.global);
        if (self.module.findFunction(name_tok.text) != null) return error.DuplicateFunction;
        _ = try self.expect(.lparen);

        var param_types: std.ArrayList(*const Type) = .empty;
        defer param_types.deinit(self.gpa);
        var param_names: std.ArrayList([]const u8) = .empty;
        defer param_names.deinit(self.gpa);

        if (!self.check(.rparen)) {
            while (true) {
                const pname = try self.expect(.value);
                _ = try self.expect(.colon);
                const pty = try self.parseType();
                try param_types.append(self.gpa, pty);
                try param_names.append(self.gpa, pname.text);
                if (!self.match(.comma)) break;
            }
        }
        _ = try self.expect(.rparen);
        _ = try self.expect(.arrow);
        const ret_ty = try self.parseType();
        var gc_strategy: ?[]const u8 = null;
        if (self.peek().kind == .ident and eq(self.peek().text, "gc")) {
            self.pos += 1;
            const strategy_tok = try self.expect(.string);
            if (strategy_tok.text.len == 0) return error.InvalidAttribute;
            gc_strategy = try self.ctx.alloc.dupe(u8, strategy_tok.text);
        }
        _ = try self.expect(.lbrace);

        const func = try self.module.createFunction(name_tok.text, cc, param_types.items, ret_ty);
        func.gc_strategy = gc_strategy;
        self.value_map = std.StringHashMap(*ir.Value).init(self.gpa);
        defer self.value_map.deinit();
        self.block_map = std.StringHashMap(*ir.Block).init(self.gpa);
        defer self.block_map.deinit();

        for (func.params.items, 0..) |param, i| {
            const pname = param_names.items[i];
            if (self.value_map.contains(pname)) return error.DuplicateValue;
            param.name = try self.ctx.alloc.dupe(u8, pname);
            try self.value_map.put(pname, param);
        }

        const body_start = self.pos;
        try self.prescanBlocks(func);
        self.pos = body_start;

        if (self.assign_locations and self.module.source_files.items.len == 0) {
            const path = self.default_source_path orelse "";
            _ = self.module.addSourceFile(path) catch return error.OutOfMemory;
        }

        var current_block: ?*ir.Block = null;
        while (!self.check(.rbrace)) {
            if (self.atEnd()) return error.UnexpectedEof;
            if (self.isBlockHeader(self.pos)) {
                const label = self.tokens[self.pos].text;
                current_block = self.block_map.get(label) orelse return error.UndefinedBlock;
                try self.skipBlockHeader();
                continue;
            }
            const block = current_block orelse return error.InstructionOutsideBlock;
            const tok = self.peek();
            self.current_loc = if (self.assign_locations)
                ir.SourceLoc{ .file = 0, .line = tok.line, .column = tok.column }
            else
                null;
            _ = try inst.parseInstruction(self, func, block);
        }
        self.current_loc = null;
        _ = try self.expect(.rbrace);
    }

    fn isBlockHeader(self: *Parser, index: usize) bool {
        if (index + 1 >= self.tokens.len) return false;
        const kind = self.tokens[index].kind;
        if (kind != .ident and kind != .int) return false;

        const next_kind = self.tokens[index + 1].kind;
        if (next_kind == .colon) return true;
        if (next_kind != .lparen) return false;

        var depth: usize = 0;
        var i = index + 1;
        while (i < self.tokens.len) : (i += 1) {
            switch (self.tokens[i].kind) {
                .lparen => depth += 1,
                .rparen => {
                    depth -= 1;
                    if (depth == 0) {
                        return i + 1 < self.tokens.len and self.tokens[i + 1].kind == .colon;
                    }
                },
                .lbrace, .rbrace => return false,
                else => {},
            }
        }
        return false;
    }

    fn prescanBlocks(self: *Parser, func: *ir.Function) Error!void {
        while (self.pos < self.tokens.len and !self.check(.rbrace)) {
            if (self.tokens[self.pos].kind == .ident and eq(self.tokens[self.pos].text, "loc")) {
                self.pos += 1;
                var skipped: usize = 0;
                while (skipped < 5 and self.pos < self.tokens.len) : (skipped += 1) {
                    self.pos += 1;
                }
                continue;
            }
            if (!self.isBlockHeader(self.pos)) {
                self.pos += 1;
                continue;
            }
            try self.defineBlockHeader(func);
        }
    }

    fn defineBlockHeader(self: *Parser, func: *ir.Function) Error!void {
        const label_tok = self.next();
        const label = label_tok.text;
        if (self.block_map.contains(label)) return error.DuplicateBlock;

        const block = try func.createBlock(label);
        try self.block_map.put(label, block);

        if (self.match(.lparen)) {
            if (!self.check(.rparen)) {
                while (true) {
                    const pname = try self.expect(.value);
                    _ = try self.expect(.colon);
                    const pty = try self.parseType();
                    if (self.value_map.contains(pname.text)) return error.DuplicateValue;
                    const param = try block.addParam(pty, pname.text);
                    try self.value_map.put(pname.text, param);
                    if (!self.match(.comma)) break;
                }
            }
            _ = try self.expect(.rparen);
        }
        _ = try self.expect(.colon);
    }

    fn skipBlockHeader(self: *Parser) Error!void {
        _ = self.next();
        if (self.match(.lparen)) {
            var depth: usize = 1;
            while (depth > 0) {
                if (self.atEnd()) return error.UnexpectedEof;
                const kind = self.next().kind;
                if (kind == .lparen) depth += 1;
                if (kind == .rparen) depth -= 1;
            }
        }
        _ = try self.expect(.colon);
    }

    pub fn parseOperand(self: *Parser) Error!*ir.Value {
        const tok = self.peek();
        if (tok.kind != .value) return error.UnexpectedToken;
        const value = self.value_map.get(tok.text) orelse return error.UndefinedValue;
        self.pos += 1;
        return value;
    }

    pub fn parseTypedOperand(
        self: *Parser,
        func: *ir.Function,
        block: *ir.Block,
        ty: *const Type,
    ) Error!*ir.Value {
        const tok = self.peek();
        if (tok.kind == .value) return self.parseOperand();

        if (ty.isInt()) {
            if (tok.kind != .int) return error.UnexpectedToken;
            self.pos += 1;
            const value = try parseIntBytes(self.ctx.alloc, ty, tok.text);
            const extra: ir.Extra = .{ .int_const = value };
            const constant = try func.newValue(.const_int, ty, &.{}, .{}, extra);
            constant.source_loc = self.current_loc;
            try func.appendInst(block, constant);
            return constant;
        }
        if (ty.isFloat()) {
            if (tok.kind != .int and tok.kind != .ident) return error.UnexpectedToken;
            self.pos += 1;
            const bits = try parseFloatBits(ty, tok.text);
            const extra: ir.Extra = .{ .float_const = bits };
            const constant = try func.newValue(.const_float, ty, &.{}, .{}, extra);
            constant.source_loc = self.current_loc;
            try func.appendInst(block, constant);
            return constant;
        }
        return error.UnexpectedToken;
    }

    pub fn finishValue(
        self: *Parser,
        func: *ir.Function,
        block: *ir.Block,
        lhs: ?[]const u8,
        op: ir.Op,
        ty: *const Type,
        operands: []const *ir.Value,
        flags: ir.Flags,
        extra: ir.Extra,
    ) Error!*ir.Value {
        if (ty.isVoid()) {
            if (lhs != null) return error.InvalidAssignment;
        } else if (lhs == null and !self.allow_unassigned) {
            return error.MissingAssignment;
        }

        const value = try func.newValue(op, ty, operands, flags, extra);
        value.source_loc = self.current_loc;
        if (lhs) |name| {
            value.name = try self.ctx.alloc.dupe(u8, name);
            try self.value_map.put(name, value);
        }
        try func.appendInst(block, value);
        return value;
    }

    pub fn commaStartsKeyword(self: *Parser, keyword: []const u8) bool {
        if (self.pos + 1 >= self.tokens.len) return false;
        if (self.tokens[self.pos].kind != .comma) return false;
        const tok = self.tokens[self.pos + 1];
        if (tok.kind != .ident) return false;
        return eq(tok.text, keyword);
    }

    pub fn parseFlags(self: *Parser) Error!ir.Flags {
        var flags: ir.Flags = .{};
        while (self.check(.comma)) {
            if (self.commaStartsKeyword("frame_state")) break;
            if (self.commaStartsKeyword("trap")) break;
            if (self.commaStartsKeyword("loc")) break;
            self.pos += 1;
            const tok = try self.expect(.ident);
            try setFlag(&flags, tok.text);
        }
        return flags;
    }

    fn parseGlobal(self: *Parser, is_extern: bool, is_const: bool) Error!void {
        const name_tok = try self.expect(.global);
        if (self.module.global_map.contains(name_tok.text)) return error.DuplicateGlobal;
        _ = try self.expect(.colon);
        const ty = try self.parseType();

        const global = try self.module.createGlobal(name_tok.text, ty, is_extern);
        global.is_const = is_const;

        var init: ?[]const u8 = null;
        var alignment: u32 = 1;
        var got_align = false;
        var got_init = false;
        while (true) {
            if (self.match(.comma)) {
                const attr = try self.expect(.ident);
                if (eq(attr.text, "reloc")) {
                    try self.parseGlobalReloc(global);
                    continue;
                }
                if (!eq(attr.text, "align") or got_align) return error.InvalidAttribute;
                const num = try self.expect(.int);
                alignment = parseUnsigned(u32, num.text) catch return error.InvalidNumber;
                got_align = true;
            } else if (self.match(.equal)) {
                if (got_init) return error.InvalidGlobal;
                if (ty.isVector()) {
                    init = try self.parseVectorInit();
                } else {
                    const val = self.peek();
                    if (val.kind != .int and val.kind != .ident) return error.InvalidGlobal;
                    self.pos += 1;
                    if (val.kind == .ident and eq(val.text, "zeroinitializer")) {
                        init = null;
                    } else {
                        init = try self.encodeGlobalInit(ty, val);
                    }
                }
                got_init = true;
            } else {
                break;
            }
        }

        global.alignment = alignment;
        global.init = init;
    }

    fn parseGlobalReloc(self: *Parser, global: *ir.Global) Error!void {
        _ = try self.expect(.lparen);
        const offset_tok = try self.expect(.int);
        const offset = parseUnsigned(u32, offset_tok.text) catch return error.InvalidNumber;
        _ = try self.expect(.comma);
        const symbol = try self.expect(.global);
        var addend: i64 = 0;
        if (self.match(.comma)) {
            const addend_tok = try self.expect(.int);
            addend = std.fmt.parseInt(i64, addend_tok.text, 10) catch return error.InvalidNumber;
        }
        _ = try self.expect(.rparen);
        try global.addReloc(.{ .offset = offset, .symbol = symbol.text, .addend = addend });
    }

    fn parseVectorInit(self: *Parser) Error![]const u8 {
        _ = try self.expect(.lbrace);
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(self.gpa);
        if (!self.check(.rbrace)) {
            while (true) {
                const tok = try self.expect(.int);
                const value = parseUnsigned(u8, tok.text) catch return error.InvalidNumber;
                try bytes.append(self.gpa, value);
                if (!self.match(.comma)) break;
            }
        }
        _ = try self.expect(.rbrace);
        return self.ctx.alloc.dupe(u8, bytes.items);
    }

    fn encodeGlobalInit(self: *Parser, ty: *const Type, tok: Token) Error![]const u8 {
        if (ty.isInt()) {
            if (tok.kind != .int) return error.InvalidGlobal;
            return parseIntBytes(self.ctx.alloc, ty, tok.text);
        }
        if (ty.isVoid() or ty.isVector()) return error.InvalidGlobal;
        const size = ty.sizeBytes();
        if (size == 0 or size > 16) return error.InvalidGlobal;

        var raw: u128 = 0;
        if (ty.isFloat()) {
            if (tok.kind != .int and tok.kind != .ident) return error.InvalidGlobal;
            raw = try parseFloatBits(ty, tok.text);
        } else if (ty.isPointer()) {
            if (tok.kind == .ident) {
                if (!eq(tok.text, "null")) return error.InvalidGlobal;
                raw = 0;
            } else if (tok.kind == .int) {
                raw = parseUnsigned(u64, tok.text) catch return error.InvalidNumber;
            } else {
                return error.InvalidGlobal;
            }
        } else {
            return error.InvalidGlobal;
        }

        const bytes = try self.ctx.alloc.alloc(u8, size);
        @memset(bytes, 0);
        for (bytes, 0..) |*byte, i| {
            byte.* = @truncate(raw >> @intCast(i * 8));
        }
        return bytes;
    }

    fn resolveGlobals(self: *Parser) Error!void {
        for (self.pending_globals.items) |pending| {
            const global = self.module.global_map.get(pending.name) orelse return error.UndefinedGlobal;
            pending.value.extra = .{ .global = global };
        }
    }

    fn resolveCalls(self: *Parser) Error!void {
        for (self.module.functions.items) |func| {
            for (func.values.items) |value| {
                if (value.op != .call) continue;
                var info = value.extra.call;
                switch (info.callee) {
                    .symbol => |name| {
                        if (self.module.findFunction(name)) |target| {
                            info.callee = .{ .function = target };
                            value.extra = .{ .call = info };
                        }
                    },
                    else => {},
                }
            }
        }
    }
    pub fn parseLocClause(self: *Parser) Error!?ir.SourceLoc {
        if (!self.commaStartsKeyword("loc")) return null;
        self.pos += 1;
        self.pos += 1;
        const file_tok = try self.expect(.int);
        const file = parseUnsigned(u32, file_tok.text) catch return error.InvalidSourceFile;
        _ = try self.expect(.colon);
        const line_tok = try self.expect(.int);
        const line = parseUnsigned(u32, line_tok.text) catch return error.InvalidNumber;
        _ = try self.expect(.colon);
        const column_tok = try self.expect(.int);
        const column = parseUnsigned(u32, column_tok.text) catch return error.InvalidNumber;
        if (file >= self.module.source_files.items.len) return error.InvalidSourceFile;
        return .{ .file = file, .line = line, .column = column };
    }
};
