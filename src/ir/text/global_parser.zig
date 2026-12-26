const std = @import("std");
const ir = @import("../mod.zig");
const types = @import("../types.zig");
const lexer = @import("lexer.zig");
const syntax = @import("syntax.zig");
const Token = lexer.Token;
const Type = types.Type;
const eq = syntax.eq;
const parseUnsigned = syntax.parseUnsigned;
const parseIntBytes = syntax.parseIntBytes;
const parseFloatBits = syntax.parseFloatBits;
const parser_mod = @import("parser.zig");
const Error = parser_mod.Error;
const Parser = parser_mod.Parser;

pub fn parseGlobal(self: *Parser, is_extern: bool, is_const: bool) Error!void {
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
                try parseGlobalReloc(self, global);
                continue;
            }
            if (eq(attr.text, "section")) {
                if (global.section != null) return error.InvalidAttribute;
                const section = try self.expect(.string);
                global.section = try self.ctx.alloc.dupe(u8, section.text);
                continue;
            }
            if (!eq(attr.text, "align") or got_align) return error.InvalidAttribute;
            const num = try self.expect(.int);
            alignment = parseUnsigned(u32, num.text) catch return error.InvalidNumber;
            got_align = true;
        } else if (self.match(.equal)) {
            if (got_init) return error.InvalidGlobal;
            if (ty.isVector()) {
                init = try parseVectorInit(self);
            } else {
                const val = self.peek();
                if (val.kind != .int and val.kind != .ident) return error.InvalidGlobal;
                self.pos += 1;
                if (val.kind == .ident and eq(val.text, "zeroinitializer")) {
                    init = null;
                } else {
                    init = try encodeGlobalInit(self, ty, val);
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

pub fn parseSymbolAlias(self: *Parser) Error!void {
    const name = try self.expect(.global);
    _ = try self.expect(.equal);
    const target = try self.expect(.global);
    ir.symbol_alias.add(self.module, .{ .name = name.text, .target = target.text }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidGlobal,
    };
}

pub fn parseGlobalReloc(self: *Parser, global: *ir.Global) Error!void {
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

pub fn parseVectorInit(self: *Parser) Error![]const u8 {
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

pub fn encodeGlobalInit(self: *Parser, ty: *const Type, tok: Token) Error![]const u8 {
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
