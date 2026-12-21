const std = @import("std");
const ast = @import("ast.zig");

pub const OperandKind = enum {
    reg,
    cond,
    imm,
    mem,
};

pub const TypeRef = struct {
    kind: OperandKind,
    class_id: u8 = 255,
    enum_id: u8 = 255,
    addrmode_id: u8 = 255,
    bits: u16 = 0,
    signed: bool = false,
};

pub const Operand = struct {
    name: []const u8,
    type_name: []const u8,
    tied_alias: ?[]const u8,
    optional: bool,
    ty: TypeRef,
};

pub fn bitsForCount(count: usize) u16 {
    var bits: u16 = 1;
    var limit: usize = 2;
    while (limit < count) : (bits += 1) limit <<= 1;
    return bits;
}

pub fn parseIntType(name: []const u8) ?TypeRef {
    if (name.len < 2) return null;
    const signed = switch (name[0]) {
        'i' => true,
        'u' => false,
        else => return null,
    };
    const bits = std.fmt.parseInt(u16, name[1..], 10) catch return null;
    if (bits == 0 or bits > 64) return null;
    return .{
        .kind = .imm,
        .bits = bits,
        .signed = signed,
    };
}

pub fn findOperand(operands: []const Operand, name: []const u8) ?u8 {
    for (operands, 0..) |operand, i| {
        if (std.mem.eql(u8, operand.name, name)) return @intCast(i);
        if (operand.tied_alias) |alias| {
            if (std.mem.eql(u8, alias, name)) return @intCast(i);
        }
    }
    return null;
}

pub fn addrmodeFieldIndex(addrmode: *const ast.AddrModeDecl, name: []const u8) ?usize {
    for (addrmode.fields, 0..) |field, i| {
        if (std.mem.eql(u8, field.name, name)) return i;
    }
    return null;
}
