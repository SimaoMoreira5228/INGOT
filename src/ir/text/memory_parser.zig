const std = @import("std");
const ir = @import("../mod.zig");
const syntax = @import("syntax.zig");
const parser_mod = @import("parser.zig");
const Parser = parser_mod.Parser;
const Error = parser_mod.Error;
const eq = syntax.eq;
const parseUnsigned = syntax.parseUnsigned;

pub fn parseAlloca(p: *Parser, func: *ir.Function, block: *ir.Block, lhs: ?[]const u8, rest: []const u8) Error!*ir.Value {
    if (rest.len == 0) return error.InvalidType;
    const elem_ty = try p.resolveType(rest);

    var count: ?*ir.Value = null;
    if (p.check(.value) or p.check(.int)) {
        const i64_ty = try p.ctx.typeInt(64);
        count = try p.parseTypedOperand(func, block, i64_ty);
    }

    var alignment: u32 = 1;
    while (p.check(.comma)) {
        if (p.commaStartsKeyword("frame_state")) break;
        if (p.commaStartsKeyword("loc")) break;
        p.pos += 1;
        const attr = try p.expect(.ident);
        if (!eq(attr.text, "align")) return error.InvalidAttribute;
        const num = try p.expect(.int);
        alignment = parseUnsigned(u32, num.text) catch return error.InvalidNumber;
    }

    const ptr_ty = try p.ctx.typePtr(0);
    const extra: ir.Extra = .{ .alloca = .{ .elem_ty = elem_ty, .alignment = alignment } };
    if (count) |c| {
        const ops = [_]*ir.Value{c};
        return p.finishValue(func, block, lhs, .alloca, ptr_ty, &ops, .{}, extra);
    }
    return p.finishValue(func, block, lhs, .alloca, ptr_ty, &.{}, .{}, extra);
}

pub fn parseMemoryAttribute(p: *Parser, info: *ir.MemoryInfo) Error!void {
    const attr = try p.expect(.ident);
    if (eq(attr.text, "align")) {
        const num = try p.expect(.int);
        info.alignment = parseUnsigned(u32, num.text) catch return error.InvalidNumber;
    } else if (eq(attr.text, "volatile")) {
        info.volatile_ = true;
    } else if (eq(attr.text, "class")) {
        const name = try p.expect(.global);
        info.alias_class = try p.module.aliasClass(name.text);
    } else if (eq(attr.text, "scope")) {
        const num = try p.expect(.int);
        info.scope = parseUnsigned(u32, num.text) catch return error.InvalidNumber;
        info.scope_kind = if (info.scope == 0) .none else .alias;
    } else if (eq(attr.text, "noalias")) {
        const num = try p.expect(.int);
        info.scope = parseUnsigned(u32, num.text) catch return error.InvalidNumber;
        info.scope_kind = if (info.scope == 0) .none else .no_alias;
    } else {
        return error.InvalidAttribute;
    }
}

pub fn parseMemoryInfo(p: *Parser) Error!ir.MemoryInfo {
    var info: ir.MemoryInfo = .{};
    while (true) {
        if (p.check(.comma)) {
            if (p.commaStartsKeyword("frame_state")) break;
            if (p.commaStartsKeyword("loc")) break;
            p.pos += 1;
            try parseMemoryAttribute(p, &info);
        } else if (p.peek().kind == .ident and eq(p.peek().text, "volatile")) {
            p.pos += 1;
            info.volatile_ = true;
        } else {
            break;
        }
    }
    return info;
}

pub fn parseAtomicInfo(p: *Parser, require_failure: bool) Error!ir.AtomicInfo {
    var info: ir.AtomicInfo = .{};
    var got_ordering = false;
    var got_failure = false;
    while (true) {
        if (p.check(.comma)) {
            if (p.commaStartsKeyword("frame_state")) break;
            if (p.commaStartsKeyword("loc")) break;
            p.pos += 1;
            if (p.peek().kind == .ident and eq(p.peek().text, "ordering")) {
                p.pos += 1;
                const tok = try p.expect(.ident);
                info.ordering = syntax.parseOrdering(tok.text) orelse return error.InvalidOrdering;
                got_ordering = true;
            } else if (p.peek().kind == .ident and eq(p.peek().text, "failure")) {
                p.pos += 1;
                const tok = try p.expect(.ident);
                info.failure_ordering = syntax.parseOrdering(tok.text) orelse return error.InvalidOrdering;
                got_failure = true;
            } else {
                try parseMemoryAttribute(p, &info.memory);
            }
        } else if (p.peek().kind == .ident and eq(p.peek().text, "volatile")) {
            p.pos += 1;
            info.memory.volatile_ = true;
        } else {
            break;
        }
    }
    if (!got_ordering) return error.InvalidAttribute;
    if (require_failure and !got_failure) return error.InvalidAttribute;
    if (!require_failure and got_failure) return error.InvalidAttribute;
    return info;
}

pub fn parseAtomic(
    p: *Parser,
    func: *ir.Function,
    block: *ir.Block,
    lhs: ?[]const u8,
    rest: []const u8,
) Error!*ir.Value {
    if (std.mem.startsWith(u8, rest, "load.")) {
        const ty = try p.resolveType(rest[5..]);
        const ptr = try p.parseOperand();
        const info = try parseAtomicInfo(p, false);
        const ops = [_]*ir.Value{ptr};
        return p.finishValue(func, block, lhs, .atomic_load, ty, &ops, .{}, .{ .atomic = info });
    }
    if (std.mem.startsWith(u8, rest, "store.")) {
        const ty = try p.resolveType(rest[6..]);
        const ptr = try p.parseOperand();
        _ = try p.expect(.comma);
        const value = try p.parseTypedOperand(func, block, ty);
        if (!value.ty.eql(ty)) return error.TypeMismatch;
        const info = try parseAtomicInfo(p, false);
        const void_ty = try p.ctx.typeVoid();
        const ops = [_]*ir.Value{ ptr, value };
        return p.finishValue(func, block, lhs, .atomic_store, void_ty, &ops, .{}, .{ .atomic = info });
    }
    if (std.mem.startsWith(u8, rest, "rmw.")) {
        const body = rest[4..];
        const dot = std.mem.indexOfScalar(u8, body, '.') orelse return error.InvalidType;
        const rmw_op = syntax.parseAtomicRmwOp(body[0..dot]) orelse return error.InvalidType;
        const ty_text = body[dot + 1 ..];
        if (ty_text.len == 0) return error.InvalidType;
        const ty = try p.resolveType(ty_text);
        const ptr = try p.parseOperand();
        _ = try p.expect(.comma);
        const value = try p.parseTypedOperand(func, block, ty);
        if (!value.ty.eql(ty)) return error.TypeMismatch;
        var info = try parseAtomicInfo(p, false);
        info.rmw_op = rmw_op;
        const ops = [_]*ir.Value{ ptr, value };
        return p.finishValue(func, block, lhs, .atomic_rmw, ty, &ops, .{}, .{ .atomic = info });
    }
    if (std.mem.startsWith(u8, rest, "cmpxchg.")) {
        const ty = try p.resolveType(rest[8..]);
        const ptr = try p.parseOperand();
        _ = try p.expect(.comma);
        const expected = try p.parseTypedOperand(func, block, ty);
        if (!expected.ty.eql(ty)) return error.TypeMismatch;
        _ = try p.expect(.comma);
        const desired = try p.parseTypedOperand(func, block, ty);
        if (!desired.ty.eql(ty)) return error.TypeMismatch;
        const info = try parseAtomicInfo(p, true);
        const ops = [_]*ir.Value{ ptr, expected, desired };
        return p.finishValue(func, block, lhs, .atomic_cmpxchg, ty, &ops, .{}, .{ .atomic = info });
    }
    return error.UnknownOp;
}

pub fn parseFence(
    p: *Parser,
    func: *ir.Function,
    block: *ir.Block,
    lhs: ?[]const u8,
    rest: []const u8,
) Error!*ir.Value {
    const ordering = syntax.parseOrdering(rest) orelse return error.InvalidOrdering;
    const void_ty = try p.ctx.typeVoid();
    return p.finishValue(func, block, lhs, .fence, void_ty, &.{}, .{}, .{ .fence = ordering });
}

// NOTE: `prefetch.read.3 %p`, with `write` for a store to come and a locality from 0 to 3.
pub fn parsePrefetch(p: *Parser, func: *ir.Function, block: *ir.Block, lhs: ?[]const u8, rest: []const u8) Error!*ir.Value {
    var parts = std.mem.splitScalar(u8, rest, '.');
    const kind = parts.first();
    const level = parts.next() orelse return error.InvalidNumber;
    const write = std.mem.eql(u8, kind, "write");
    if (!write and !std.mem.eql(u8, kind, "read")) return error.UnknownOp;
    if (parts.next() != null or level.len != 1 or level[0] < '0' or level[0] > '3') return error.InvalidNumber;
    const ptr = try p.parseOperand();
    const void_ty = try p.ctx.typeVoid();
    const info = ir.PrefetchInfo{ .write = write, .locality = @intCast(level[0] - '0') };
    return p.finishValue(func, block, lhs, .prefetch, void_ty, &.{ptr}, .{}, .{ .prefetch = info });
}

pub fn parseLoad(p: *Parser, func: *ir.Function, block: *ir.Block, lhs: ?[]const u8, rest: []const u8) Error!*ir.Value {
    if (rest.len == 0) return error.InvalidType;
    const ty = try p.resolveType(rest);
    const ptr = try p.parseOperand();
    const mem = try parseMemoryInfo(p);
    const ops = [_]*ir.Value{ptr};
    return p.finishValue(func, block, lhs, .load, ty, &ops, .{}, .{ .memory = mem });
}

pub fn parseStore(p: *Parser, func: *ir.Function, block: *ir.Block, lhs: ?[]const u8, rest: []const u8) Error!*ir.Value {
    if (rest.len == 0) return error.InvalidType;
    const value_ty = try p.resolveType(rest);
    const ptr = try p.parseOperand();
    _ = try p.expect(.comma);
    const value = try p.parseTypedOperand(func, block, value_ty);
    if (!value.ty.eql(value_ty)) return error.TypeMismatch;
    const mem = try parseMemoryInfo(p);
    const void_ty = try p.ctx.typeVoid();
    const ops = [_]*ir.Value{ ptr, value };
    return p.finishValue(func, block, lhs, .store, void_ty, &ops, .{}, .{ .memory = mem });
}
