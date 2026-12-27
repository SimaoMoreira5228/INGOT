const std = @import("std");
const ir = @import("../mod.zig");
const parser = @import("parser.zig");
const printer = @import("printer.zig");

const Parser = parser.Parser;
const Printer = printer.Printer;
const Error = parser.Error;

// NOTE: `asm "cpuid" out("=a" i32, "=c" i32) in("0" %leaf) clobber("rbx")`, leaving out the lists that are empty.
pub fn write(p: *Printer, value: *const ir.Value) !void {
    const info = value.extra.asm_;
    try p.write("asm ");
    try writeQuoted(p, info.template);

    if (info.outputs.len != 0) {
        try p.write(" out(");
        for (info.outputs, 0..) |constraint, index| {
            if (index != 0) try p.write(", ");
            try writeQuoted(p, constraint);
            try p.write(" ");
            try p.writeType(if (value.ty.isTuple()) value.ty.elems[index] else value.ty);
        }
        try p.write(")");
    }

    if (info.inputs.len != 0) {
        try p.write(" in(");
        for (info.inputs, value.operands, 0..) |constraint, operand, index| {
            if (index != 0) try p.write(", ");
            try writeQuoted(p, constraint);
            try p.write(" ");
            try p.writeOperand(operand);
        }
        try p.write(")");
    }

    if (info.clobbers.len != 0) {
        try p.write(" clobber(");
        for (info.clobbers, 0..) |clobber, index| {
            if (index != 0) try p.write(", ");
            try writeQuoted(p, clobber);
        }
        try p.write(")");
    }
}

fn writeQuoted(p: *Printer, text: []const u8) !void {
    try p.write("\"");
    for (text) |byte| {
        switch (byte) {
            '\n' => try p.write("\\n"),
            '\t' => try p.write("\\t"),
            '"' => try p.write("\\\""),
            '\\' => try p.write("\\\\"),
            else => try p.write(&.{byte}),
        }
    }
    try p.write("\"");
}

pub fn parse(p: *Parser, func: *ir.Function, block: *ir.Block, lhs: ?[]const u8) Error!*ir.Value {
    const arena = p.ctx.alloc;
    const template = try parseQuoted(p);

    var outputs: std.ArrayList([]const u8) = .empty;
    defer outputs.deinit(arena);
    var types: std.ArrayList(*const ir.Type) = .empty;
    defer types.deinit(arena);
    if (try openList(p, "out")) {
        while (true) {
            try outputs.append(arena, try parseQuoted(p));
            const name = try p.expect(.ident);
            try types.append(arena, try p.resolveType(name.text));
            if (!try nextInList(p)) break;
        }
    }

    var inputs: std.ArrayList([]const u8) = .empty;
    defer inputs.deinit(arena);
    var operands: std.ArrayList(*ir.Value) = .empty;
    defer operands.deinit(arena);
    if (try openList(p, "in")) {
        while (true) {
            try inputs.append(arena, try parseQuoted(p));
            try operands.append(arena, try p.parseOperand());
            if (!try nextInList(p)) break;
        }
    }

    var clobbers: std.ArrayList([]const u8) = .empty;
    defer clobbers.deinit(arena);
    if (try openList(p, "clobber")) {
        while (true) {
            try clobbers.append(arena, try parseQuoted(p));
            if (!try nextInList(p)) break;
        }
    }

    const ty = switch (types.items.len) {
        0 => try p.ctx.typeVoid(),
        1 => types.items[0],
        else => try p.ctx.typeTuple(types.items),
    };
    const info = ir.AsmInfo{
        .template = template,
        .outputs = outputs.items,
        .inputs = inputs.items,
        .clobbers = clobbers.items,
    };
    const extra = ir.Extra{ .asm_ = try info.dupe(arena) };
    return p.finishValue(func, block, lhs, .asm_, ty, operands.items, .{}, extra);
}

fn openList(p: *Parser, keyword: []const u8) Error!bool {
    if (p.pos >= p.tokens.len) return false;
    const token = p.tokens[p.pos];
    if (token.kind != .ident or !std.mem.eql(u8, token.text, keyword)) return false;
    p.pos += 1;
    _ = try p.expect(.lparen);
    return true;
}

// NOTE: takes the comma before another item, or else the closing parenthesis.
fn nextInList(p: *Parser) Error!bool {
    if (p.pos < p.tokens.len and p.tokens[p.pos].kind == .comma) {
        p.pos += 1;
        return true;
    }
    _ = try p.expect(.rparen);
    return false;
}

fn parseQuoted(p: *Parser) Error![]const u8 {
    const token = try p.expect(.string);
    const text = try p.ctx.alloc.alloc(u8, token.text.len);
    var length: usize = 0;
    var index: usize = 0;
    while (index < token.text.len) : (index += 1) {
        var byte = token.text[index];
        if (byte == '\\' and index + 1 < token.text.len) {
            index += 1;
            byte = switch (token.text[index]) {
                'n' => '\n',
                't' => '\t',
                else => token.text[index],
            };
        }
        text[length] = byte;
        length += 1;
    }
    return text[0..length];
}
