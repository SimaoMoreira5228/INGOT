const std = @import("std");
const ir = @import("../mod.zig");
const types = @import("../types.zig");
const bigint = @import("../bigint.zig");

const Type = types.Type;

pub fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn parseUnsigned(comptime T: type, text: []const u8) error{InvalidNumber}!T {
    if (text.len == 0) return error.InvalidNumber;

    var s = text;
    var base: u8 = 10;
    if (s.len >= 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'X')) {
        s = s[2..];
        base = 16;
    }
    if (s.len == 0) return error.InvalidNumber;
    return std.fmt.parseInt(T, s, base) catch return error.InvalidNumber;
}

pub fn parseIntBytes(alloc: std.mem.Allocator, ty: *const Type, text: []const u8) ![]u8 {
    return bigint.parseIntBytes(alloc, ty, text);
}

pub fn parseFloatBits(ty: *const Type, text: []const u8) error{InvalidNumber}!u64 {
    if (text.len >= 2 and text[0] == '0' and (text[1] == 'x' or text[1] == 'X')) {
        if (ty.isBf16()) {
            return std.fmt.parseInt(u16, text[2..], 16) catch return error.InvalidNumber;
        }
        return std.fmt.parseInt(u64, text[2..], 16) catch return error.InvalidNumber;
    }

    if (ty.isBf16()) {
        const value = std.fmt.parseFloat(f32, text) catch return error.InvalidNumber;
        return types.f32ToBf16Bits(@bitCast(value));
    }

    switch (ty.bits) {
        16 => {
            const value = std.fmt.parseFloat(f16, text) catch return error.InvalidNumber;
            return @as(u64, @as(u16, @bitCast(value)));
        },
        32 => {
            const value = std.fmt.parseFloat(f32, text) catch return error.InvalidNumber;
            return @as(u64, @as(u32, @bitCast(value)));
        },
        64 => {
            const value = std.fmt.parseFloat(f64, text) catch return error.InvalidNumber;
            const bits: u64 = @bitCast(value);
            return bits;
        },
        else => return error.InvalidNumber,
    }
}

pub fn parsePredicate(text: []const u8) ?ir.CmpPred {
    if (eq(text, "eq")) return .eq;
    if (eq(text, "ne")) return .ne;
    if (eq(text, "ult")) return .ult;
    if (eq(text, "ule")) return .ule;
    if (eq(text, "ugt")) return .ugt;
    if (eq(text, "uge")) return .uge;
    if (eq(text, "slt")) return .slt;
    if (eq(text, "sle")) return .sle;
    if (eq(text, "sgt")) return .sgt;
    if (eq(text, "sge")) return .sge;
    if (eq(text, "oeq")) return .oeq;
    if (eq(text, "one")) return .one;
    if (eq(text, "olt")) return .olt;
    if (eq(text, "ole")) return .ole;
    if (eq(text, "ogt")) return .ogt;
    if (eq(text, "oge")) return .oge;
    if (eq(text, "ord")) return .ord;
    if (eq(text, "uno")) return .uno;
    return null;
}

pub fn parseOrdering(text: []const u8) ?ir.MemoryOrdering {
    if (eq(text, "relaxed")) return .relaxed;
    if (eq(text, "acquire")) return .acquire;
    if (eq(text, "release")) return .release;
    if (eq(text, "acq_rel")) return .acq_rel;
    if (eq(text, "seq_cst")) return .seq_cst;
    return null;
}

pub fn parseAtomicRmwOp(text: []const u8) ?ir.AtomicRmwOp {
    if (eq(text, "xchg")) return .xchg;
    if (eq(text, "add")) return .add;
    if (eq(text, "sub")) return .sub;
    if (eq(text, "and")) return .and_;
    if (eq(text, "or")) return .or_;
    if (eq(text, "xor")) return .xor;
    return null;
}

pub fn parseCallingConvention(text: []const u8) ?ir.CallingConvention {
    if (eq(text, "c")) return .c;
    if (eq(text, "fast")) return .fast;
    if (eq(text, "cold")) return .cold;
    if (eq(text, "preserve_most")) return .preserve_most;
    if (eq(text, "preserve_none")) return .preserve_none;
    if (eq(text, "win64")) return .win64;
    return null;
}

pub fn binaryIntOp(text: []const u8) ?ir.Op {
    if (eq(text, "add")) return .add;
    if (eq(text, "sub")) return .sub;
    if (eq(text, "mul")) return .mul;
    if (eq(text, "umulh")) return .umulh;
    if (eq(text, "udiv")) return .udiv;
    if (eq(text, "sdiv")) return .sdiv;
    if (eq(text, "urem")) return .urem;
    if (eq(text, "srem")) return .srem;
    if (eq(text, "and")) return .and_;
    if (eq(text, "or")) return .or_;
    if (eq(text, "xor")) return .xor;
    if (eq(text, "shl")) return .shl;
    if (eq(text, "lshr")) return .lshr;
    if (eq(text, "ashr")) return .ashr;
    return null;
}

pub fn unaryIntOp(text: []const u8) ?ir.Op {
    if (eq(text, "popcount")) return .popcount;
    if (eq(text, "ctz")) return .ctz;
    if (eq(text, "clz")) return .clz;
    if (eq(text, "byteswap")) return .byteswap;
    return null;
}

pub fn binaryFloatOp(text: []const u8) ?ir.Op {
    if (eq(text, "fadd")) return .fadd;
    if (eq(text, "fsub")) return .fsub;
    if (eq(text, "fmul")) return .fmul;
    if (eq(text, "fdiv")) return .fdiv;
    return null;
}

pub fn unaryFloatOp(text: []const u8) ?ir.Op {
    if (eq(text, "fneg")) return .fneg;
    if (eq(text, "fabs")) return .fabs;
    return null;
}

pub fn conversionOp(text: []const u8) ?ir.Op {
    if (eq(text, "sext")) return .sext;
    if (eq(text, "zext")) return .zext;
    if (eq(text, "trunc")) return .trunc;
    if (eq(text, "bitcast")) return .bitcast;
    if (eq(text, "sitofp")) return .sitofp;
    if (eq(text, "uitofp")) return .uitofp;
    if (eq(text, "fptosi")) return .fptosi;
    if (eq(text, "fptoui")) return .fptoui;
    if (eq(text, "fpext")) return .fpext;
    if (eq(text, "fptrunc")) return .fptrunc;
    return null;
}

pub fn setFlag(flags: *ir.Flags, text: []const u8) error{InvalidFlag}!void {
    if (eq(text, "nsw")) {
        flags.nsw = true;
    } else if (eq(text, "nuw")) {
        flags.nuw = true;
    } else if (eq(text, "exact")) {
        flags.exact = true;
    } else if (eq(text, "inbounds")) {
        flags.inbounds = true;
    } else if (eq(text, "nnan")) {
        flags.nnan = true;
    } else if (eq(text, "ninf")) {
        flags.ninf = true;
    } else if (eq(text, "nsz")) {
        flags.nsz = true;
    } else if (eq(text, "reassoc")) {
        flags.reassoc = true;
    } else if (eq(text, "contract")) {
        flags.contract = true;
    } else if (eq(text, "arcp")) {
        flags.arcp = true;
    } else if (eq(text, "volatile")) {
        flags.volatile_ = true;
    } else {
        return error.InvalidFlag;
    }
}

pub fn resolveType(ctx: *ir.Context, text: []const u8) error{ InvalidType, OutOfMemory }!*const Type {
    if (eq(text, "void")) return ctx.typeVoid();
    if (eq(text, "ptr")) return ctx.typePtr(0);
    if (eq(text, "ref")) return ctx.typeRef();
    if (eq(text, "bf16")) return ctx.typeBf16();
    if (eq(text, "x87")) return ctx.typeX87();
    if (std.mem.startsWith(u8, text, "ptr.address_space")) {
        const digits = text["ptr.address_space".len..];
        const space = parseUnsigned(u32, digits) catch return error.InvalidType;
        return ctx.typePtr(space);
    }
    if (std.mem.startsWith(u8, text, "ref.address_space")) {
        const digits = text["ref.address_space".len..];
        const space = parseUnsigned(u32, digits) catch return error.InvalidType;
        return ctx.internType(.{ .kind = .ref, .address_space = space });
    }

    if (text.len >= 2 and text[0] == 'i') {
        const bits = parseUnsigned(u16, text[1..]) catch return error.InvalidType;
        if (bits == 0 or bits > types.max_int_bits) return error.InvalidType;
        return ctx.typeInt(@as(u32, bits));
    }
    if (text.len >= 2 and text[0] == 'f') {
        const bits = parseUnsigned(u16, text[1..]) catch return error.InvalidType;
        if (bits == 0) return error.InvalidType;
        return ctx.typeFloat(bits);
    }
    if (text.len >= 2 and text[0] == 'v') {
        var rest = text[1..];
        var scalable = false;
        if (rest.len > 0 and rest[0] == 's') {
            scalable = true;
            rest = rest[1..];
        }
        const x = std.mem.indexOfScalar(u8, rest, 'x') orelse return error.InvalidType;
        const lanes = parseUnsigned(u32, rest[0..x]) catch return error.InvalidType;
        if (lanes == 0) return error.InvalidType;
        const elem = try resolveType(ctx, rest[x + 1 ..]);
        if (elem.isVoid() or elem.isVector()) return error.InvalidType;
        return ctx.typeVector(lanes, elem, scalable);
    }
    return error.InvalidType;
}
