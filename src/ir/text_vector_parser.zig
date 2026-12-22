const std = @import("std");
const ir = @import("ir.zig");
const syntax = @import("text_syntax.zig");
const parser_mod = @import("text_parser.zig");

const Parser = parser_mod.Parser;
const Error = parser_mod.Error;

const parseUnsigned = syntax.parseUnsigned;

pub fn parseExtract(
    p: *Parser,
    func: *ir.Function,
    block: *ir.Block,
    lhs: ?[]const u8,
    rest: []const u8,
) Error!*ir.Value {
    if (rest.len == 0) return error.InvalidType;
    const index = parseUnsigned(u32, rest) catch return error.InvalidNumber;
    const source = try p.parseOperand();
    if (source.ty.isTuple()) {
        if (index >= source.ty.elems.len) return error.InvalidType;
        const ops = [_]*ir.Value{source};
        return p.finishValue(func, block, lhs, .extract, source.ty.elems[index], &ops, .{}, .{ .extract_index = index });
    }
    if (source.ty.isVector()) {
        const elem_ty = source.ty.elem orelse return error.InvalidType;
        const ops = [_]*ir.Value{source};
        return p.finishValue(func, block, lhs, .extract, elem_ty, &ops, .{}, .{ .extract_index = index });
    }
    return error.TypeMismatch;
}

pub fn parseSplat(
    p: *Parser,
    func: *ir.Function,
    block: *ir.Block,
    lhs: ?[]const u8,
    rest: []const u8,
) Error!*ir.Value {
    if (rest.len == 0) return error.InvalidType;
    const vec_ty = try p.resolveType(rest);
    if (!vec_ty.isVector()) return error.TypeMismatch;
    const elem_ty = vec_ty.elem orelse return error.InvalidType;
    const x = try p.parseTypedOperand(func, block, elem_ty);
    if (!x.ty.eql(elem_ty)) return error.TypeMismatch;
    const flags = try p.parseFlags();
    const ops = [_]*ir.Value{x};
    return p.finishValue(func, block, lhs, .splat, vec_ty, &ops, flags, .none);
}

pub fn parseInsert(
    p: *Parser,
    func: *ir.Function,
    block: *ir.Block,
    lhs: ?[]const u8,
    rest: []const u8,
) Error!*ir.Value {
    const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return error.InvalidType;
    const lane = parseUnsigned(u32, rest[0..dot]) catch return error.InvalidNumber;
    const ty_text = rest[dot + 1 ..];
    if (ty_text.len == 0) return error.InvalidType;
    const vec_ty = try p.resolveType(ty_text);
    if (!vec_ty.isVector()) return error.TypeMismatch;
    const elem_ty = vec_ty.elem orelse return error.InvalidType;
    const vec = try p.parseOperand();
    if (!vec.ty.eql(vec_ty)) return error.TypeMismatch;
    _ = try p.expect(.comma);
    const x = try p.parseTypedOperand(func, block, elem_ty);
    if (!x.ty.eql(elem_ty)) return error.TypeMismatch;
    const flags = try p.parseFlags();
    const ops = [_]*ir.Value{ vec, x };
    return p.finishValue(func, block, lhs, .insert, vec_ty, &ops, flags, .{ .insert_lane = lane });
}

pub fn parseShuffle(
    p: *Parser,
    func: *ir.Function,
    block: *ir.Block,
    lhs: ?[]const u8,
    rest: []const u8,
) Error!*ir.Value {
    if (rest.len == 0) return error.InvalidType;
    const vec_ty = try p.resolveType(rest);
    if (!vec_ty.isVector()) return error.TypeMismatch;
    const lhs_value = try p.parseOperand();
    _ = try p.expect(.comma);
    const rhs_value = try p.parseOperand();
    _ = try p.expect(.comma);
    _ = try p.expect(.lbracket);
    var mask: std.ArrayList(u32) = .empty;
    defer mask.deinit(p.gpa);
    if (!p.check(.rbracket)) {
        while (true) {
            const lane_tok = try p.expect(.int);
            const lane = parseUnsigned(u32, lane_tok.text) catch return error.InvalidNumber;
            try mask.append(p.gpa, lane);
            if (!p.match(.comma)) break;
        }
    }
    _ = try p.expect(.rbracket);
    const flags = try p.parseFlags();
    const stored = try p.ctx.alloc.dupe(u32, mask.items);
    const ops = [_]*ir.Value{ lhs_value, rhs_value };
    return p.finishValue(func, block, lhs, .shuffle, vec_ty, &ops, flags, .{ .shuffle = stored });
}
