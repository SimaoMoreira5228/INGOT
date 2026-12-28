const std = @import("std");
const ir = @import("../mod.zig");
const debug = @import("../debug.zig");
const syntax = @import("syntax.zig");
const Parser = @import("parser.zig").Parser;
const Error = @import("parser.zig").Error;
const Printer = @import("printer.zig").Printer;

const eq = syntax.eq;
const parseUnsigned = syntax.parseUnsigned;

pub const PendingStorage = struct {
    variable: usize,
    value: []const u8,
};

pub fn writeLoc(printer: *Printer, loc: ir.SourceLoc) !void {
    try printer.print("loc {d}:{d}:{d}", .{ loc.file, loc.line, loc.column });
    if (loc.scope != 0) try printer.print(" scope {d}", .{loc.scope});
    if (loc.prologue) try printer.write(" prologue");
}

pub fn writeModule(printer: *Printer, indent: usize) !void {
    const info = &printer.module.debug;
    for (info.types.items, 1..) |ty, ref| {
        try printer.writeSpaces(indent);
        try printer.print("debug_type {d} ", .{ref});
        try writeType(printer, ty);
        try printer.write("\n");
    }
    for (info.globals.items) |global| {
        try printer.writeSpaces(indent);
        try printer.print("debug_global \"{s}\" {d} @{s} ", .{ global.name, global.type, global.symbol });
        try writeLoc(printer, global.loc);
        try printer.write("\n");
    }
}

fn writeType(printer: *Printer, ty: debug.Type) !void {
    switch (ty) {
        .base => |base| {
            try printer.print("base \"{s}\" {d} {s}", .{ base.name, base.size, @tagName(base.encoding) });
        },
        .pointer => |pointee| try printer.print("pointer {d}", .{pointee}),
        .qualified => |qualified| {
            try printer.print("qualified {s} {d}", .{ @tagName(qualified.qualifier), qualified.type });
        },
        .typedef => |typedef| try printer.print("typedef \"{s}\" {d}", .{ typedef.name, typedef.type }),
        .array => |array| {
            try printer.print("{s} {d}", .{ if (array.vector) "vector" else "array", array.element });
            if (array.count) |count| try printer.print(" count {d}", .{count});
        },
        .function => |signature| {
            try printer.print("function {d} (", .{signature.result});
            for (signature.params, 0..) |param, i| {
                if (i > 0) try printer.write(", ");
                try printer.print("{d}", .{param});
            }
            try printer.write(")");
            if (signature.variadic) try printer.write(" variadic");
            if (signature.prototyped) try printer.write(" prototyped");
        },
        .record => |record| {
            try printer.print("{s} \"{s}\"", .{ if (record.is_union) "union" else "struct", record.name });
            if (!record.complete) return;
            try printer.print(" size {d} {{", .{record.size});
            for (record.members, 0..) |member, i| {
                if (i > 0) try printer.write(",");
                try printer.print(" \"{s}\" {d} at {d}", .{ member.name, member.type, member.bit_offset });
                if (member.bit_size != 0) try printer.print(" bits {d}", .{member.bit_size});
            }
            try printer.write(" }");
        },
        .enumeration => |enumeration| {
            try printer.print("enum \"{s}\" {d} {{", .{ enumeration.name, enumeration.underlying });
            for (enumeration.enumerators, 0..) |enumerator, i| {
                if (i > 0) try printer.write(",");
                try printer.print(" \"{s}\" = {d}", .{ enumerator.name, enumerator.value });
            }
            try printer.write(" }");
        },
    }
}

pub fn writeFunction(printer: *Printer, func: *const ir.Function, indent: usize) !void {
    const described = func.debug orelse return;

    try printer.writeSpaces(indent);
    try printer.print("debug_function {d} ", .{described.result});
    try writeLoc(printer, described.loc);
    if (described.variadic) try printer.write(" variadic");
    if (described.prototyped) try printer.write(" prototyped");
    try printer.write("\n");

    for (described.scopes.items, 1..) |scope, id| {
        try printer.writeSpaces(indent);
        try printer.print("debug_scope {d} in {d} ", .{ id, scope.parent });
        try writeLoc(printer, scope.loc);
        try printer.write("\n");
    }

    for (described.variables.items) |variable| {
        try printer.writeSpaces(indent);
        try printer.print("debug_variable \"{s}\" {d} ", .{ variable.name, variable.type });
        try writeLoc(printer, variable.loc);
        if (variable.scope != 0) try printer.print(" in {d}", .{variable.scope});
        if (variable.parameter != 0) try printer.print(" parameter {d}", .{variable.parameter});
        if (variable.realign != 0) try printer.print(" realign {d}", .{variable.realign});
        switch (variable.storage) {
            .none => {},
            .address => |value| if (value.block != null) {
                try printer.write(" ");
                try printer.writeOperand(value);
            },
            .symbol => |symbol| try printer.print(" @{s}", .{symbol}),
        }
        try printer.write("\n");
    }
}

fn number(p: *Parser, comptime T: type) Error!T {
    const tok = try p.expect(.int);
    return parseUnsigned(T, tok.text) catch return error.InvalidNumber;
}

fn string(p: *Parser) Error![]const u8 {
    return (try p.expect(.string)).text;
}

fn tagged(p: *Parser, comptime T: type) Error!T {
    const tok = try p.expect(.ident);
    return std.meta.stringToEnum(T, tok.text) orelse error.UnexpectedToken;
}

pub fn parseLoc(p: *Parser) Error!ir.SourceLoc {
    var loc = ir.SourceLoc{ .file = try number(p, u32) };
    _ = try p.expect(.colon);
    loc.line = try number(p, u32);
    _ = try p.expect(.colon);
    loc.column = try number(p, u32);
    if (p.matchIdent("scope")) loc.scope = try number(p, u32);
    loc.prologue = p.matchIdent("prologue");
    if (loc.file >= p.module.source_files.items.len) return error.InvalidSourceFile;
    return loc;
}

fn expectLoc(p: *Parser) Error!ir.SourceLoc {
    try p.expectWord("loc");
    return parseLoc(p);
}

pub fn parseType(p: *Parser) Error!void {
    try p.expectWord("debug_type");
    if (try number(p, u32) != p.module.debug.types.items.len + 1) return error.InvalidDebugInfo;

    var arena: std.heap.ArenaAllocator = .init(p.gpa);
    defer arena.deinit();
    const ty = try parseTypeBody(p, arena.allocator());
    _ = p.module.debug.addType(p.ctx.alloc, ty) catch return error.OutOfMemory;
}

fn parseTypeBody(p: *Parser, arena: std.mem.Allocator) Error!debug.Type {
    const kind = (try p.expect(.ident)).text;
    if (eq(kind, "base")) {
        return .{ .base = .{
            .name = try string(p),
            .size = try number(p, u32),
            .encoding = try tagged(p, debug.Encoding),
        } };
    }
    if (eq(kind, "pointer")) return .{ .pointer = try number(p, u32) };
    if (eq(kind, "qualified")) {
        // NOTE: `volatile` is also an identifier to the lexer.
        return .{ .qualified = .{ .qualifier = try tagged(p, debug.Qualifier), .type = try number(p, u32) } };
    }
    if (eq(kind, "typedef")) return .{ .typedef = .{ .name = try string(p), .type = try number(p, u32) } };
    if (eq(kind, "array") or eq(kind, "vector")) {
        const element = try number(p, u32);
        const count: ?u64 = if (p.matchIdent("count")) try number(p, u64) else null;
        return .{ .array = .{ .element = element, .count = count, .vector = eq(kind, "vector") } };
    }
    if (eq(kind, "function")) {
        const result = try number(p, u32);
        _ = try p.expect(.lparen);
        var params: std.ArrayList(debug.TypeRef) = .empty;
        while (!p.match(.rparen)) {
            try params.append(arena, try number(p, u32));
            _ = p.match(.comma);
        }
        const variadic = p.matchIdent("variadic");
        return .{ .function = .{
            .result = result,
            .params = params.items,
            .variadic = variadic,
            .prototyped = p.matchIdent("prototyped"),
        } };
    }
    if (eq(kind, "struct") or eq(kind, "union")) return parseRecord(p, arena, eq(kind, "union"));
    if (eq(kind, "enum")) {
        const name = try string(p);
        const underlying = try number(p, u32);
        _ = try p.expect(.lbrace);
        var enumerators: std.ArrayList(debug.Enumerator) = .empty;
        while (!p.match(.rbrace)) {
            const label = try string(p);
            _ = try p.expect(.equal);
            const tok = try p.expect(.int);
            const value = std.fmt.parseInt(i64, tok.text, 10) catch return error.InvalidNumber;
            try enumerators.append(arena, .{ .name = label, .value = value });
            _ = p.match(.comma);
        }
        return .{ .enumeration = .{ .name = name, .underlying = underlying, .enumerators = enumerators.items } };
    }
    return error.UnexpectedToken;
}

fn parseRecord(p: *Parser, arena: std.mem.Allocator, is_union: bool) Error!debug.Type {
    var record = debug.Record{ .name = try string(p), .is_union = is_union };
    if (!p.matchIdent("size")) return .{ .record = record };

    record.size = try number(p, u64);
    record.complete = true;
    _ = try p.expect(.lbrace);
    var members: std.ArrayList(debug.Member) = .empty;
    while (!p.match(.rbrace)) {
        const name = try string(p);
        const ty = try number(p, u32);
        try p.expectWord("at");
        const bit_offset = try number(p, u64);
        const bit_size: u32 = if (p.matchIdent("bits")) try number(p, u32) else 0;
        try members.append(arena, .{ .name = name, .type = ty, .bit_offset = bit_offset, .bit_size = bit_size });
        _ = p.match(.comma);
    }
    record.members = members.items;
    return .{ .record = record };
}

pub fn parseGlobal(p: *Parser) Error!void {
    try p.expectWord("debug_global");
    const name = try string(p);
    const ty = try number(p, u32);
    const symbol = (try p.expect(.global)).text;
    const loc = try expectLoc(p);
    p.module.debug.addGlobal(p.ctx.alloc, .{
        .name = name,
        .type = ty,
        .loc = loc,
        .symbol = symbol,
    }) catch return error.OutOfMemory;
}

fn description(func: *ir.Function) Error!*debug.Function {
    return func.debug orelse error.InvalidDebugInfo;
}

// NOTE: false when the line is an instruction and not part of the description.
pub fn parseFunctionLine(p: *Parser, func: *ir.Function) Error!bool {
    if (p.matchIdent("debug_function")) {
        const result = try number(p, u32);
        const loc = try expectLoc(p);
        const described = func.describe(loc, result) catch return error.OutOfMemory;
        described.variadic = p.matchIdent("variadic");
        described.prototyped = p.matchIdent("prototyped");
        return true;
    }
    if (p.matchIdent("debug_scope")) {
        const described = try description(func);
        if (try number(p, u32) != described.scopes.items.len + 1) return error.InvalidDebugInfo;
        try p.expectWord("in");
        const parent = try number(p, u32);
        const loc = try expectLoc(p);
        _ = described.addScope(p.ctx.alloc, .{ .parent = parent, .loc = loc }) catch return error.InvalidDebugInfo;
        return true;
    }
    if (p.matchIdent("debug_variable")) {
        try parseVariable(p, try description(func));
        return true;
    }
    return false;
}

fn parseVariable(p: *Parser, described: *debug.Function) Error!void {
    var variable = debug.Variable{
        .name = try string(p),
        .type = try number(p, u32),
        .loc = try expectLoc(p),
    };
    if (p.matchIdent("in")) variable.scope = try number(p, u32);
    if (p.matchIdent("parameter")) variable.parameter = try number(p, u32);
    if (p.matchIdent("realign")) variable.realign = try number(p, u32);

    if (p.check(.global)) {
        variable.storage = .{ .symbol = p.next().text };
    } else if (p.check(.value)) {
        // NOTE: the value is defined further down the body.
        try p.pending_storage.append(p.gpa, .{
            .variable = described.variables.items.len,
            .value = p.next().text,
        });
    }
    described.addVariable(p.ctx.alloc, variable) catch return error.OutOfMemory;
}

pub fn resolveStorage(p: *Parser, func: *ir.Function) Error!void {
    defer p.pending_storage.clearRetainingCapacity();
    for (p.pending_storage.items) |pending| {
        const value = p.value_map.get(pending.value) orelse return error.UndefinedValue;
        func.debug.?.variables.items[pending.variable].storage = .{ .address = value };
    }
}
