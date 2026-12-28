const std = @import("std");
const ir = @import("../mod.zig");
const syntax = @import("syntax.zig");
const parser_mod = @import("parser.zig");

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

pub fn parseOperation(
    p: *Parser,
    func: *ir.Function,
    block: *ir.Block,
    lhs: ?[]const u8,
    rest: []const u8,
) Error!*ir.Value {
    const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return error.InvalidType;
    const op = std.meta.stringToEnum(ir.VectorOp, rest[0..dot]) orelse return error.UnknownOp;
    var ty_text = rest[dot + 1 ..];

    var imm: u8 = 0;
    if (op.immediateLimit() > 0) {
        const second = std.mem.indexOfScalar(u8, ty_text, '.') orelse return error.InvalidType;
        imm = parseUnsigned(u8, ty_text[0..second]) catch return error.InvalidNumber;
        ty_text = ty_text[second + 1 ..];
    }
    const ty = try p.resolveType(ty_text);

    var ops: [2]*ir.Value = undefined;
    ops[0] = try p.parseOperand();
    if (op.operandCount() == 2) {
        _ = try p.expect(.comma);
        ops[1] = try p.parseOperand();
    }
    const flags = try p.parseFlags();
    const extra: ir.Extra = .{ .vector = .{ .op = op, .imm = imm } };
    return p.finishValue(func, block, lhs, .vector_op, ty, ops[0..op.operandCount()], flags, extra);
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
