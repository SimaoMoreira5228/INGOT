const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");

const Type = types.Type;

pub const BaseType = enum {
    w,
    l,
    s,
    d,
    b,
    h,
};

pub const Comparison = struct {
    pred: ir.CmpPred,
    operand_ty: BaseType,
    is_float: bool,
};

pub fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn parseBaseType(text: []const u8) ?BaseType {
    if (eq(text, "w")) return .w;
    if (eq(text, "l")) return .l;
    if (eq(text, "s")) return .s;
    if (eq(text, "d")) return .d;
    if (eq(text, "b")) return .b;
    if (eq(text, "h")) return .h;
    return null;
}

pub fn mapType(ctx: *ir.Context, base: BaseType) !*const Type {
    return switch (base) {
        .w => ctx.typeInt(32),
        .l => ctx.typeInt(64),
        .s => ctx.typeFloat(32),
        .d => ctx.typeFloat(64),
        .b => ctx.typeInt(8),
        .h => ctx.typeInt(16),
    };
}

pub fn parseInteger(text: []const u8) error{InvalidNumber}!i128 {
    if (text.len == 0) return error.InvalidNumber;

    var s = text;
    var negative = false;
    if (s[0] == '-') {
        negative = true;
        s = s[1..];
    } else if (s[0] == '+') {
        s = s[1..];
    }
    if (s.len == 0) return error.InvalidNumber;

    var base: u8 = 10;
    if (s.len >= 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'X')) {
        base = 16;
        s = s[2..];
    }
    if (s.len == 0) return error.InvalidNumber;

    const magnitude = std.fmt.parseInt(u128, s, base) catch return error.InvalidNumber;
    if (negative) {
        const limit = @as(u128, 1) << 127;
        if (magnitude > limit) return error.InvalidNumber;
        if (magnitude == limit) return std.math.minInt(i128);
        return -@as(i128, @intCast(magnitude));
    }
    if (magnitude > std.math.maxInt(i128)) return error.InvalidNumber;
    return @intCast(magnitude);
}

pub fn parseFloatBits(ty: *const Type, text: []const u8) error{ InvalidNumber, InvalidType }!u64 {
    if (!ty.isFloat()) return error.InvalidType;

    var s = text;
    var prefix: u8 = 0;
    if (s.len >= 2 and (s[0] == 's' or s[0] == 'd') and s[1] == '_') {
        prefix = s[0];
        s = s[2..];
    }
    if (s.len == 0) return error.InvalidNumber;

    return switch (ty.bits) {
        32 => blk: {
            if (prefix == 'd') {
                const value = try parseF64(s);
                const narrowed: f32 = @floatCast(value);
                break :blk @as(u32, @bitCast(narrowed));
            }
            const value = try parseF32(s);
            break :blk @as(u32, @bitCast(value));
        },
        64 => blk: {
            const value = try parseF64(s);
            break :blk @as(u64, @bitCast(value));
        },
        else => error.InvalidType,
    };
}

fn parseF32(text: []const u8) error{InvalidNumber}!f32 {
    return std.fmt.parseFloat(f32, text) catch {
        const value = parseInteger(text) catch return error.InvalidNumber;
        return @floatFromInt(value);
    };
}

fn parseF64(text: []const u8) error{InvalidNumber}!f64 {
    return std.fmt.parseFloat(f64, text) catch {
        const value = parseInteger(text) catch return error.InvalidNumber;
        return @floatFromInt(value);
    };
}

pub fn parseComparison(text: []const u8) ?Comparison {
    if (text.len < 3) return null;
    if (text[0] != 'c') return null;

    const suffix = text[text.len - 1];
    const middle = text[1 .. text.len - 1];

    switch (suffix) {
        'w', 'l' => {
            const operand_ty: BaseType = if (suffix == 'w') .w else .l;
            const pred = parseIntPredicate(middle) orelse return null;
            return .{ .pred = pred, .operand_ty = operand_ty, .is_float = false };
        },
        's', 'd' => {
            const operand_ty: BaseType = if (suffix == 's') .s else .d;
            const pred = parseFloatPredicate(middle) orelse return null;
            return .{ .pred = pred, .operand_ty = operand_ty, .is_float = true };
        },
        else => return null,
    }
}

fn parseIntPredicate(text: []const u8) ?ir.CmpPred {
    if (eq(text, "eq")) return .eq;
    if (eq(text, "ne")) return .ne;
    if (eq(text, "slt")) return .slt;
    if (eq(text, "sle")) return .sle;
    if (eq(text, "sgt")) return .sgt;
    if (eq(text, "sge")) return .sge;
    if (eq(text, "ult")) return .ult;
    if (eq(text, "ule")) return .ule;
    if (eq(text, "ugt")) return .ugt;
    if (eq(text, "uge")) return .uge;
    return null;
}

fn parseFloatPredicate(text: []const u8) ?ir.CmpPred {
    if (eq(text, "eq")) return .oeq;
    if (eq(text, "ne")) return .one;
    if (eq(text, "lt")) return .olt;
    if (eq(text, "le")) return .ole;
    if (eq(text, "gt")) return .ogt;
    if (eq(text, "ge")) return .oge;
    if (eq(text, "o")) return .ord;
    if (eq(text, "uo")) return .uno;
    return null;
}

pub fn isArithBinary(text: []const u8) bool {
    return eq(text, "add") or
        eq(text, "sub") or
        eq(text, "mul") or
        eq(text, "div") or
        eq(text, "udiv") or
        eq(text, "rem") or
        eq(text, "urem") or
        eq(text, "and") or
        eq(text, "or") or
        eq(text, "xor") or
        eq(text, "sar") or
        eq(text, "shr") or
        eq(text, "shl");
}

pub fn isStoreOp(text: []const u8) bool {
    return eq(text, "storew") or
        eq(text, "storel") or
        eq(text, "stores") or
        eq(text, "stored") or
        eq(text, "storeb") or
        eq(text, "storeh");
}

pub fn isUnaryAssignment(text: []const u8) bool {
    if (eq(text, "neg")) return true;
    if (eq(text, "copy")) return true;
    if (eq(text, "vaarg")) return true;
    if (eq(text, "cast")) return true;
    if (eq(text, "phi")) return true;
    if (eq(text, "call")) return true;
    if (eq(text, "extsw")) return true;
    if (eq(text, "extuw")) return true;
    if (eq(text, "extsh")) return true;
    if (eq(text, "extuh")) return true;
    if (eq(text, "extsb")) return true;
    if (eq(text, "extub")) return true;
    if (eq(text, "exts")) return true;
    if (eq(text, "extu")) return true;
    if (eq(text, "truncd")) return true;
    if (eq(text, "stosi")) return true;
    if (eq(text, "dtosi")) return true;
    if (eq(text, "stoui")) return true;
    if (eq(text, "dtoui")) return true;
    if (eq(text, "swtof")) return true;
    if (eq(text, "sltof")) return true;
    if (eq(text, "uwtof")) return true;
    if (eq(text, "ultof")) return true;
    if (eq(text, "alloc4")) return true;
    if (eq(text, "alloc8")) return true;
    if (eq(text, "alloc16")) return true;

    if (eq(text, "loadw")) return true;
    if (eq(text, "loadl")) return true;
    if (eq(text, "loads")) return true;
    if (eq(text, "loadd")) return true;
    if (eq(text, "loadsb")) return true;
    if (eq(text, "loadub")) return true;
    if (eq(text, "loadsh")) return true;
    if (eq(text, "loaduh")) return true;
    if (eq(text, "loadsw")) return true;
    if (eq(text, "loaduw")) return true;
    return false;
}
