const std = @import("std");
const ir = @import("../mod.zig");
const types = @import("../types.zig");
const syntax = @import("syntax.zig");
const parser_mod = @import("parser.zig");
const vector_parser = @import("vector_parser.zig");

const Parser = parser_mod.Parser;
const Error = parser_mod.Error;
const Type = types.Type;

const eq = syntax.eq;
const parseUnsigned = syntax.parseUnsigned;
const parseIntBytes = syntax.parseIntBytes;
const parseFloatBits = syntax.parseFloatBits;
const parsePredicate = syntax.parsePredicate;
const parseCallingConvention = syntax.parseCallingConvention;
const binaryIntOp = syntax.binaryIntOp;
const binaryFloatOp = syntax.binaryFloatOp;
const unaryIntOp = syntax.unaryIntOp;
const unaryFloatOp = syntax.unaryFloatOp;
const conversionOp = syntax.conversionOp;

pub fn parseInstruction(p: *Parser, func: *ir.Function, block: *ir.Block) Error!*ir.Value {
    var secret = false;
    if (p.peek().kind == .ident and eq(p.peek().text, "secret")) {
        p.pos += 1;
        secret = true;
    }

    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(p.gpa);
    if (p.check(.value)) {
        while (true) {
            const name_tok = p.next();
            if (p.value_map.contains(name_tok.text)) return error.DuplicateValue;
            try names.append(p.gpa, name_tok.text);
            if (!p.match(.comma)) break;
            if (!p.check(.value)) return error.UnexpectedToken;
        }
        _ = try p.expect(.equal);
    }

    if (p.peek().kind == .ident and eq(p.peek().text, "secret")) {
        p.pos += 1;
        secret = true;
    }

    const multi = names.items.len > 1;
    const lhs: ?[]const u8 = if (names.items.len == 1) names.items[0] else null;
    if (multi) p.allow_unassigned = true;
    const value = parseInstructionBody(p, func, block, lhs) catch |err| {
        if (multi) p.allow_unassigned = false;
        return err;
    };
    if (multi) p.allow_unassigned = false;

    while (true) {
        if (try p.parseLocClause()) |loc| {
            value.source_loc = loc;
            continue;
        }
        const frame_state = try parseFrameStateClause(p);
        if (frame_state.len > 0) {
            value.frame_state = frame_state;
            continue;
        }
        break;
    }
    if (secret) value.secret = true;

    if (value.source_loc) |loc| p.current_loc = loc;

    if (multi) {
        if (!value.ty.isTuple()) return error.TypeMismatch;
        if (names.items.len != value.ty.elems.len) return error.TypeMismatch;
        for (names.items, 0..) |name, i| {
            const ops = [_]*ir.Value{value};
            _ = try p.finishValue(
                func,
                block,
                name,
                .extract,
                value.ty.elems[i],
                &ops,
                .{},
                .{ .extract_index = @intCast(i) },
            );
        }
    }

    return value;
}

fn parseFrameStateClause(p: *Parser) Error![]const *ir.Value {
    var has_comma = false;
    if (p.check(.comma)) {
        if (!p.commaStartsKeyword("frame_state")) return &.{};
        has_comma = true;
    } else if (!(p.peek().kind == .ident and eq(p.peek().text, "frame_state"))) {
        return &.{};
    }

    if (has_comma) p.pos += 1;
    p.pos += 1;
    _ = try p.expect(.lparen);

    var values: std.ArrayList(*ir.Value) = .empty;
    defer values.deinit(p.gpa);
    if (!p.check(.rparen)) {
        while (true) {
            const operand = try p.parseOperand();
            try values.append(p.gpa, operand);
            if (!p.match(.comma)) break;
        }
    }
    _ = try p.expect(.rparen);
    if (values.items.len == 0) return &.{};
    return try p.ctx.alloc.dupe(*ir.Value, values.items);
}

fn parseTrapClause(p: *Parser) Error!u16 {
    if (!p.commaStartsKeyword("trap")) return 0;
    p.pos += 1;
    p.pos += 1;
    const tok = try p.expect(.int);
    return parseUnsigned(u16, tok.text) catch return error.InvalidNumber;
}

fn parseInstructionBody(
    p: *Parser,
    func: *ir.Function,
    block: *ir.Block,
    lhs: ?[]const u8,
) Error!*ir.Value {
    const op_tok = try p.expect(.ident);
    const mnemonic = op_tok.text;
    const dot = std.mem.indexOfScalar(u8, mnemonic, '.');
    const root = if (dot) |d| mnemonic[0..d] else mnemonic;
    const rest = if (dot) |d| mnemonic[d + 1 ..] else "";

    if (eq(root, "const")) return parseConst(p, func, block, lhs, rest);

    if (eq(root, "add") or eq(root, "sub") or eq(root, "mul")) {
        if (std.mem.startsWith(u8, rest, "ovf.")) {
            return parseOvfArithmetic(p, func, block, lhs, root, rest[4..]);
        }
        if (std.mem.startsWith(u8, rest, "trap.")) {
            return parseTrapArithmetic(p, func, block, lhs, root, rest[5..]);
        }
    }
    if (eq(root, "udiv") or eq(root, "sdiv") or eq(root, "urem") or eq(root, "srem")) {
        if (std.mem.startsWith(u8, rest, "safe.")) {
            return parseSafeDiv(p, func, block, lhs, root, rest[5..]);
        }
    }
    if (binaryIntOp(root)) |op| {
        if (rest.len == 0) return error.InvalidType;
        const ty = try p.resolveType(rest);
        const a = try p.parseTypedOperand(func, block, ty);
        _ = try p.expect(.comma);
        const b = try p.parseTypedOperand(func, block, ty);
        const flags = try p.parseFlags();
        const ops = [_]*ir.Value{ a, b };
        return p.finishValue(func, block, lhs, op, ty, &ops, flags, .none);
    }
    if (binaryFloatOp(root)) |op| {
        if (rest.len == 0) return error.InvalidType;
        const ty = try p.resolveType(rest);
        const a = try p.parseTypedOperand(func, block, ty);
        _ = try p.expect(.comma);
        const b = try p.parseTypedOperand(func, block, ty);
        const flags = try p.parseFlags();
        const ops = [_]*ir.Value{ a, b };
        return p.finishValue(func, block, lhs, op, ty, &ops, flags, .none);
    }
    if (unaryIntOp(root)) |op| {
        if (rest.len == 0) return error.InvalidType;
        const ty = try p.resolveType(rest);
        const x = try p.parseTypedOperand(func, block, ty);
        const flags = try p.parseFlags();
        const ops = [_]*ir.Value{x};
        return p.finishValue(func, block, lhs, op, ty, &ops, flags, .none);
    }
    if (unaryFloatOp(root)) |op| {
        if (rest.len == 0) return error.InvalidType;
        const ty = try p.resolveType(rest);
        const x = try p.parseTypedOperand(func, block, ty);
        const flags = try p.parseFlags();
        const ops = [_]*ir.Value{x};
        return p.finishValue(func, block, lhs, op, ty, &ops, flags, .none);
    }
    if (eq(root, "icmp") or eq(root, "fcmp")) {
        return parseCompare(p, func, block, lhs, root, rest);
    }
    if (conversionOp(root)) |op| {
        return parseConversion(p, func, block, lhs, op, rest);
    }

    if (eq(root, "select")) return parseSelect(p, func, block, lhs, rest);
    if (eq(root, "freeze")) return parseFreeze(p, func, block, lhs, rest);
    if (eq(root, "ptradd")) return parsePtrAdd(p, func, block, lhs, rest);
    if (eq(root, "ref")) return parseRefOp(p, func, block, lhs, rest);
    if (eq(root, "gc")) return parseGcOp(p, func, block, lhs, rest);
    if (eq(root, "alloca")) return parseAlloca(p, func, block, lhs, rest);
    if (eq(root, "load")) return parseLoad(p, func, block, lhs, rest);
    if (eq(root, "store")) return parseStore(p, func, block, lhs, rest);
    if (eq(root, "atomic")) return parseAtomic(p, func, block, lhs, rest);
    if (eq(root, "fence")) return parseFence(p, func, block, lhs, rest);
    if (eq(root, "call")) return parseCall(p, func, block, lhs, rest);
    if (eq(root, "check")) return parseCheck(p, func, block, lhs, rest);
    if (eq(root, "trap")) return parseTrap(p, func, block, lhs, rest);
    if (eq(root, "safepoint")) {
        if (!eq(rest, "poll")) return error.UnknownOp;
        const void_ty = try p.ctx.typeVoid();
        return p.finishValue(func, block, lhs, .safepoint_poll, void_ty, &.{}, .{}, .none);
    }
    if (eq(root, "extract")) return vector_parser.parseExtract(p, func, block, lhs, rest);
    if (eq(root, "splat")) return vector_parser.parseSplat(p, func, block, lhs, rest);
    if (eq(root, "insert")) return vector_parser.parseInsert(p, func, block, lhs, rest);
    if (eq(root, "shuffle")) return vector_parser.parseShuffle(p, func, block, lhs, rest);
    if (eq(root, "global")) {
        if (!eq(rest, "addr")) return error.UnknownOp;
        const name_tok = try p.expect(.global);
        const ptr_ty = try p.ctx.typePtr(0);
        if (p.module.global_map.get(name_tok.text)) |global| {
            return p.finishValue(func, block, lhs, .global_addr, ptr_ty, &.{}, .{}, .{ .global = global });
        }
        const value = try p.finishValue(func, block, lhs, .global_addr, ptr_ty, &.{}, .{}, .none);
        const name = try p.ctx.alloc.dupe(u8, name_tok.text);
        try p.pending_globals.append(p.gpa, .{ .value = value, .name = name });
        return value;
    }
    if (eq(root, "br")) {
        if (rest.len != 0) return error.UnexpectedToken;
        const edge = try parseEdge(p);
        try func.addPred(edge.block, block, .br);
        const void_ty = try p.ctx.typeVoid();
        return p.finishValue(func, block, lhs, .br, void_ty, &.{}, .{}, .{ .br = edge });
    }
    if (eq(root, "brif")) {
        if (rest.len != 0) return error.UnexpectedToken;
        const cond = try p.parseOperand();
        _ = try p.expect(.comma);
        const then_edge = try parseEdge(p);
        _ = try p.expect(.comma);
        const else_edge = try parseEdge(p);
        try func.addPred(then_edge.block, block, .then_);
        try func.addPred(else_edge.block, block, .else_);
        const void_ty = try p.ctx.typeVoid();
        const ops = [_]*ir.Value{cond};
        const extra: ir.Extra = .{ .brif = .{ .then_edge = then_edge, .else_edge = else_edge } };
        return p.finishValue(func, block, lhs, .brif, void_ty, &ops, .{}, extra);
    }
    if (eq(root, "ret")) {
        if (rest.len != 0) return error.UnexpectedToken;
        var operands: std.ArrayList(*ir.Value) = .empty;
        defer operands.deinit(p.gpa);
        if (p.check(.value)) {
            while (true) {
                const x = try p.parseOperand();
                try operands.append(p.gpa, x);
                if (!p.check(.comma)) break;
                if (p.commaStartsKeyword("frame_state")) break;
                if (p.commaStartsKeyword("loc")) break;
                p.pos += 1;
            }
        }
        const void_ty = try p.ctx.typeVoid();
        return p.finishValue(func, block, lhs, .ret, void_ty, operands.items, .{}, .none);
    }
    if (eq(root, "unreachable")) {
        if (rest.len != 0) return error.UnexpectedToken;
        const void_ty = try p.ctx.typeVoid();
        return p.finishValue(func, block, lhs, .unreachable_, void_ty, &.{}, .{}, .none);
    }
    return error.UnknownOp;
}

fn parseOvfArithmetic(
    p: *Parser,
    func: *ir.Function,
    block: *ir.Block,
    lhs: ?[]const u8,
    root: []const u8,
    rest: []const u8,
) Error!*ir.Value {
    const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return error.InvalidType;
    const signed_text = rest[0..dot];
    const ty_text = rest[dot + 1 ..];
    if (ty_text.len == 0) return error.InvalidType;
    const op = ovfOp(root, signed_text) orelse return error.InvalidType;
    const ty = try p.resolveType(ty_text);
    const a = try p.parseTypedOperand(func, block, ty);
    _ = try p.expect(.comma);
    const b = try p.parseTypedOperand(func, block, ty);
    const flags = try p.parseFlags();
    const i1_ty = try p.ctx.typeInt(1);
    const elems = [_]*const Type{ ty, i1_ty };
    const result_ty = try p.ctx.typeTuple(&elems);
    const ops = [_]*ir.Value{ a, b };
    return p.finishValue(func, block, lhs, op, result_ty, &ops, flags, .none);
}

fn parseTrapArithmetic(
    p: *Parser,
    func: *ir.Function,
    block: *ir.Block,
    lhs: ?[]const u8,
    root: []const u8,
    rest: []const u8,
) Error!*ir.Value {
    const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return error.InvalidType;
    const signed_text = rest[0..dot];
    const ty_text = rest[dot + 1 ..];
    if (ty_text.len == 0) return error.InvalidType;
    const op = trapOp(root, signed_text) orelse return error.InvalidType;
    const ty = try p.resolveType(ty_text);
    const a = try p.parseTypedOperand(func, block, ty);
    _ = try p.expect(.comma);
    const b = try p.parseTypedOperand(func, block, ty);
    const flags = try p.parseFlags();
    const trap_code = try parseTrapClause(p);
    const ops = [_]*ir.Value{ a, b };
    const value = try p.finishValue(func, block, lhs, op, ty, &ops, flags, .none);
    value.trap_code = trap_code;
    return value;
}

fn parseSafeDiv(
    p: *Parser,
    func: *ir.Function,
    block: *ir.Block,
    lhs: ?[]const u8,
    root: []const u8,
    ty_text: []const u8,
) Error!*ir.Value {
    if (ty_text.len == 0) return error.InvalidType;
    const op = safeDivOp(root) orelse return error.UnknownOp;
    const ty = try p.resolveType(ty_text);
    const a = try p.parseTypedOperand(func, block, ty);
    _ = try p.expect(.comma);
    const b = try p.parseTypedOperand(func, block, ty);
    const flags = try p.parseFlags();
    const ops = [_]*ir.Value{ a, b };
    return p.finishValue(func, block, lhs, op, ty, &ops, flags, .none);
}

fn ovfOp(root: []const u8, signed_text: []const u8) ?ir.Op {
    if (eq(root, "add")) {
        if (eq(signed_text, "s")) return .add_ovf_s;
        if (eq(signed_text, "u")) return .add_ovf_u;
    }
    if (eq(root, "sub")) {
        if (eq(signed_text, "s")) return .sub_ovf_s;
        if (eq(signed_text, "u")) return .sub_ovf_u;
    }
    if (eq(root, "mul")) {
        if (eq(signed_text, "s")) return .mul_ovf_s;
        if (eq(signed_text, "u")) return .mul_ovf_u;
    }
    return null;
}

fn trapOp(root: []const u8, signed_text: []const u8) ?ir.Op {
    if (eq(root, "add")) {
        if (eq(signed_text, "s")) return .add_trap_s;
        if (eq(signed_text, "u")) return .add_trap_u;
    }
    if (eq(root, "sub")) {
        if (eq(signed_text, "s")) return .sub_trap_s;
        if (eq(signed_text, "u")) return .sub_trap_u;
    }
    if (eq(root, "mul")) {
        if (eq(signed_text, "s")) return .mul_trap_s;
        if (eq(signed_text, "u")) return .mul_trap_u;
    }
    return null;
}

fn safeDivOp(root: []const u8) ?ir.Op {
    if (eq(root, "udiv")) return .udiv_safe;
    if (eq(root, "sdiv")) return .sdiv_safe;
    if (eq(root, "urem")) return .urem_safe;
    if (eq(root, "srem")) return .srem_safe;
    return null;
}

fn parseCheck(
    p: *Parser,
    func: *ir.Function,
    block: *ir.Block,
    lhs: ?[]const u8,
    rest: []const u8,
) Error!*ir.Value {
    if (eq(rest, "bounds")) {
        const index = try p.parseOperand();
        _ = try p.expect(.comma);
        const len = try p.parseOperand();
        const trap_code = try parseTrapClause(p);
        const void_ty = try p.ctx.typeVoid();
        const ops = [_]*ir.Value{ index, len };
        const value = try p.finishValue(func, block, lhs, .check_bounds, void_ty, &ops, .{}, .none);
        value.trap_code = trap_code;
        return value;
    }
    if (eq(rest, "null")) {
        const ptr = try p.parseOperand();
        const trap_code = try parseTrapClause(p);
        const void_ty = try p.ctx.typeVoid();
        const ops = [_]*ir.Value{ptr};
        const value = try p.finishValue(func, block, lhs, .check_null, void_ty, &ops, .{}, .none);
        value.trap_code = trap_code;
        return value;
    }
    return error.UnknownOp;
}

fn parseTrap(
    p: *Parser,
    func: *ir.Function,
    block: *ir.Block,
    lhs: ?[]const u8,
    rest: []const u8,
) Error!*ir.Value {
    if (rest.len != 0) return error.UnexpectedToken;
    var trap_code: u16 = 0;
    if (p.check(.int)) {
        const tok = p.next();
        trap_code = parseUnsigned(u16, tok.text) catch return error.InvalidNumber;
    }
    const void_ty = try p.ctx.typeVoid();
    const value = try p.finishValue(func, block, lhs, .trap, void_ty, &.{}, .{}, .none);
    value.trap_code = trap_code;
    return value;
}

fn parseConst(p: *Parser, func: *ir.Function, block: *ir.Block, lhs: ?[]const u8, rest: []const u8) Error!*ir.Value {
    if (rest.len == 0) return error.InvalidConst;

    if (eq(rest, "null")) {
        var ty = try p.ctx.typePtr(0);
        if (p.peek().kind == .ident and looksLikePtrType(p.peek().text)) {
            const ty_tok = p.next();
            ty = try p.resolveType(ty_tok.text);
        }
        if (!ty.isPointer()) return error.InvalidConst;
        return p.finishValue(func, block, lhs, .const_null, ty, &.{}, .{}, .none);
    }

    const ty = try p.resolveType(rest);
    if (ty.isInt()) {
        const tok = p.peek();
        if (tok.kind != .int) return error.InvalidNumber;
        p.pos += 1;
        const value = try parseIntBytes(p.ctx.alloc, ty, tok.text);
        return p.finishValue(func, block, lhs, .const_int, ty, &.{}, .{}, .{ .int_const = value });
    }
    if (ty.isFloat()) {
        const tok = p.peek();
        if (tok.kind != .int and tok.kind != .ident) return error.InvalidNumber;
        p.pos += 1;
        const bits = try parseFloatBits(ty, tok.text);
        return p.finishValue(func, block, lhs, .const_float, ty, &.{}, .{}, .{ .float_const = bits });
    }
    return error.InvalidConst;
}

fn looksLikePtrType(text: []const u8) bool {
    return eq(text, "ptr") or
        eq(text, "ref") or
        std.mem.startsWith(u8, text, "ptr.address_space") or
        std.mem.startsWith(u8, text, "ref.address_space");
}

fn parseConversion(
    p: *Parser,
    func: *ir.Function,
    block: *ir.Block,
    lhs: ?[]const u8,
    op: ir.Op,
    rest: []const u8,
) Error!*ir.Value {
    if (rest.len == 0) return error.InvalidType;

    var source_ty: ?*const Type = null;
    var target_ty: ?*const Type = null;
    if (p.resolveType(rest)) |ty| {
        target_ty = ty;
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return error.InvalidType;
            source_ty = try p.resolveType(rest[0..dot]);
            target_ty = try p.resolveType(rest[dot + 1 ..]);
        },
    }

    const x = try p.parseOperand();
    if (source_ty) |expected| {
        if (!x.ty.eql(expected)) return error.TypeMismatch;
    }
    const ops = [_]*ir.Value{x};
    const dest = target_ty orelse return error.InvalidType;
    return p.finishValue(func, block, lhs, op, dest, &ops, .{}, .none);
}

fn parseCompare(
    p: *Parser,
    func: *ir.Function,
    block: *ir.Block,
    lhs: ?[]const u8,
    root: []const u8,
    rest: []const u8,
) Error!*ir.Value {
    const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return error.InvalidType;
    const pred = parsePredicate(rest[0..dot]) orelse return error.InvalidPredicate;
    const ty_text = rest[dot + 1 ..];
    if (ty_text.len == 0) return error.InvalidType;
    const operand_ty = try p.resolveType(ty_text);

    const a = try p.parseTypedOperand(func, block, operand_ty);
    _ = try p.expect(.comma);
    const b = try p.parseTypedOperand(func, block, operand_ty);
    if (!a.ty.eql(operand_ty) or !b.ty.eql(operand_ty)) return error.TypeMismatch;

    const i1_ty = try p.ctx.typeInt(1);
    const result_ty = if (operand_ty.isVector())
        try p.ctx.typeVector(operand_ty.lanes, i1_ty, operand_ty.scalable)
    else
        i1_ty;
    const ops = [_]*ir.Value{ a, b };
    const op: ir.Op = if (eq(root, "icmp")) .icmp else .fcmp;
    return p.finishValue(func, block, lhs, op, result_ty, &ops, .{}, .{ .cmp = pred });
}

fn parseSelect(p: *Parser, func: *ir.Function, block: *ir.Block, lhs: ?[]const u8, rest: []const u8) Error!*ir.Value {
    if (rest.len != 0) return error.UnexpectedToken;
    const cond = try p.parseOperand();
    _ = try p.expect(.comma);
    const if_true = try p.parseOperand();
    _ = try p.expect(.comma);
    const if_false = try p.parseOperand();
    const ops = [_]*ir.Value{ cond, if_true, if_false };
    return p.finishValue(func, block, lhs, .select, if_true.ty, &ops, .{}, .none);
}

fn parseFreeze(p: *Parser, func: *ir.Function, block: *ir.Block, lhs: ?[]const u8, rest: []const u8) Error!*ir.Value {
    const x = try p.parseOperand();
    if (rest.len > 0) {
        const ty = try p.resolveType(rest);
        if (!x.ty.eql(ty)) return error.TypeMismatch;
    }
    const ops = [_]*ir.Value{x};
    return p.finishValue(func, block, lhs, .freeze, x.ty, &ops, .{}, .none);
}

fn parsePtrAdd(p: *Parser, func: *ir.Function, block: *ir.Block, lhs: ?[]const u8, rest: []const u8) Error!*ir.Value {
    if (rest.len != 0) return error.UnexpectedToken;
    const base = try p.parseOperand();
    _ = try p.expect(.comma);
    const i64_ty = try p.ctx.typeInt(64);
    const offset = try p.parseTypedOperand(func, block, i64_ty);
    const flags = try p.parseFlags();
    const ops = [_]*ir.Value{ base, offset };
    return p.finishValue(func, block, lhs, .ptradd, base.ty, &ops, flags, .none);
}

fn parseRefOp(p: *Parser, func: *ir.Function, block: *ir.Block, lhs: ?[]const u8, rest: []const u8) Error!*ir.Value {
    if (!eq(rest, "derive")) return error.UnknownOp;
    const base = try p.parseOperand();
    _ = try p.expect(.comma);
    const offset = try p.parseOperand();
    const ops = [_]*ir.Value{ base, offset };
    return p.finishValue(func, block, lhs, .ref_derive, base.ty, &ops, .{}, .none);
}

fn parseGcOp(p: *Parser, func: *ir.Function, block: *ir.Block, lhs: ?[]const u8, rest: []const u8) Error!*ir.Value {
    if (eq(rest, "load_ref")) {
        const ptr = try p.parseOperand();
        const ops = [_]*ir.Value{ptr};
        const ref_ty = try p.ctx.typeRef();
        return p.finishValue(func, block, lhs, .gc_load_ref, ref_ty, &ops, .{}, .none);
    }
    if (eq(rest, "store_ref")) {
        const ptr = try p.parseOperand();
        _ = try p.expect(.comma);
        const value = try p.parseOperand();
        const void_ty = try p.ctx.typeVoid();
        const ops = [_]*ir.Value{ ptr, value };
        return p.finishValue(func, block, lhs, .gc_store_ref, void_ty, &ops, .{}, .none);
    }
    return error.UnknownOp;
}

fn parseAlloca(p: *Parser, func: *ir.Function, block: *ir.Block, lhs: ?[]const u8, rest: []const u8) Error!*ir.Value {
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

fn parseMemoryAttribute(p: *Parser, info: *ir.MemoryInfo) Error!void {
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

fn parseMemoryInfo(p: *Parser) Error!ir.MemoryInfo {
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

fn parseAtomicInfo(p: *Parser, require_failure: bool) Error!ir.AtomicInfo {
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

fn parseAtomic(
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

fn parseFence(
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

fn parseLoad(p: *Parser, func: *ir.Function, block: *ir.Block, lhs: ?[]const u8, rest: []const u8) Error!*ir.Value {
    if (rest.len == 0) return error.InvalidType;
    const ty = try p.resolveType(rest);
    const ptr = try p.parseOperand();
    const mem = try parseMemoryInfo(p);
    const ops = [_]*ir.Value{ptr};
    return p.finishValue(func, block, lhs, .load, ty, &ops, .{}, .{ .memory = mem });
}

fn parseStore(p: *Parser, func: *ir.Function, block: *ir.Block, lhs: ?[]const u8, rest: []const u8) Error!*ir.Value {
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

fn parseCall(p: *Parser, func: *ir.Function, block: *ir.Block, lhs: ?[]const u8, rest: []const u8) Error!*ir.Value {
    var explicit_ret: ?*const Type = null;
    if (rest.len > 0) {
        explicit_ret = try p.resolveType(rest);
    } else if (p.check(.lparen)) {
        explicit_ret = try p.parseType();
    }

    var cc: ir.CallingConvention = .c;
    if (p.peek().kind == .ident) {
        if (eq(p.peek().text, "callconv")) {
            p.pos += 1;
            const cc_name = try p.expect(.global);
            cc = .{ .custom = try p.ctx.alloc.dupe(u8, cc_name.text) };
        } else if (parseCallingConvention(p.peek().text)) |parsed| {
            cc = parsed;
            p.pos += 1;
        }
    }
    var tail = false;
    if (p.peek().kind == .ident and eq(p.peek().text, "tail")) {
        p.pos += 1;
        tail = true;
    }
    var nogc = false;
    if (p.peek().kind == .ident and eq(p.peek().text, "nogc")) {
        p.pos += 1;
        nogc = true;
    }

    var operands: std.ArrayList(*ir.Value) = .empty;
    defer operands.deinit(p.gpa);
    var callee: ir.Callee = undefined;
    if (p.check(.global)) {
        const name_tok = p.next();
        callee = .{ .symbol = try p.ctx.alloc.dupe(u8, name_tok.text) };
    } else if (p.check(.value)) {
        const fn_value = try p.parseOperand();
        try operands.append(p.gpa, fn_value);
        callee = .indirect;
    } else {
        return error.UnexpectedToken;
    }

    _ = try p.expect(.lparen);
    if (!p.check(.rparen)) {
        while (true) {
            const arg = try p.parseOperand();
            try operands.append(p.gpa, arg);
            if (!p.match(.comma)) break;
        }
    }
    _ = try p.expect(.rparen);

    var ret_ty = explicit_ret;
    if (ret_ty == null) {
        switch (callee) {
            .symbol => |name| {
                if (p.signatures.get(name)) |sig| {
                    ret_ty = sig;
                } else if (p.module.findFunction(name)) |target| {
                    ret_ty = target.ret_type;
                } else {
                    return error.InvalidType;
                }
            },
            .indirect => return error.InvalidType,
            .function => |target| ret_ty = target.ret_type,
        }
    }

    const extra: ir.Extra = .{ .call = .{ .cc = cc, .callee = callee, .tail = tail, .nogc = nogc } };
    return p.finishValue(func, block, lhs, .call, ret_ty.?, operands.items, .{}, extra);
}

fn parseEdge(p: *Parser) Error!ir.Edge {
    const label_tok = p.peek();
    if (label_tok.kind != .ident and label_tok.kind != .int) return error.UnexpectedToken;
    p.pos += 1;
    const target = p.block_map.get(label_tok.text) orelse return error.UndefinedBlock;

    if (!p.match(.lparen)) return .{ .block = target, .args = &.{} };

    var args: std.ArrayList(*ir.Value) = .empty;
    defer args.deinit(p.gpa);
    if (!p.check(.rparen)) {
        while (true) {
            const arg = try p.parseOperand();
            try args.append(p.gpa, arg);
            if (!p.match(.comma)) break;
        }
    }
    _ = try p.expect(.rparen);
    if (args.items.len == 0) return .{ .block = target, .args = &.{} };

    const stored = try p.ctx.alloc.alloc(?*ir.Value, args.items.len);
    for (args.items, 0..) |arg, i| stored[i] = arg;
    return .{ .block = target, .args = stored };
}
