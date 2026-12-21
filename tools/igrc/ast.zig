const std = @import("std");

pub const Op = enum {
    add,
    sub,
    mul,
    and_,
    or_,
    xor,
    shl,
    lshr,
    ashr,
    fadd,
    fsub,
    fmul,
    fdiv,
    fneg,
    fabs,
    select,
    icmp_eq,
    icmp_ne,
    icmp_ult,
    icmp_ule,
    icmp_ugt,
    icmp_uge,
    icmp_slt,
    icmp_sle,
    icmp_sgt,
    icmp_sge,

    pub fn arity(self: Op) usize {
        return switch (self) {
            .fneg, .fabs => 1,
            else => if (self == .select) 3 else 2,
        };
    }

    pub fn isIntBinary(self: Op) bool {
        return switch (self) {
            .add, .sub, .mul, .and_, .or_, .xor, .shl, .lshr, .ashr => true,
            else => false,
        };
    }

    pub fn isFloatBinary(self: Op) bool {
        return switch (self) {
            .fadd, .fsub, .fmul, .fdiv => true,
            else => false,
        };
    }

    pub fn isFloatUnary(self: Op) bool {
        return switch (self) {
            .fneg, .fabs => true,
            else => false,
        };
    }

    pub fn isIcmp(self: Op) bool {
        return switch (self) {
            .icmp_eq, .icmp_ne, .icmp_ult, .icmp_ule, .icmp_ugt, .icmp_uge, .icmp_slt, .icmp_sle, .icmp_sgt, .icmp_sge => true,
            else => false,
        };
    }

    pub fn isSelect(self: Op) bool {
        return self == .select;
    }
};

pub const Flags = struct {
    any: bool = false,
    nsw: bool = false,
    nuw: bool = false,
    exact: bool = false,
    inbounds: bool = false,
    nnan: bool = false,
    ninf: bool = false,
    nsz: bool = false,
    reassoc: bool = false,
    contract: bool = false,
    arcp: bool = false,
    volatile_: bool = false,
};

pub const Operation = struct {
    op: Op,
    operands: []Node,
    flags: Flags,
};

pub const Node = union(enum) {
    var_: []const u8,
    const_lit: i128,
    const_var: []const u8,
    operation: Operation,
};

pub const Guard = union(enum) {
    is_int: []const u8,
    is_float: []const u8,
    same_type: struct {
        a: []const u8,
        b: []const u8,
    },
    width: struct {
        name: []const u8,
        bits: u16,
    },
    pow2: []const u8,
    nonzero: []const u8,
    one: []const u8,
};

pub const Rule = struct {
    name: []const u8,
    lhs: Node,
    guards: []Guard,
    rhs: Node,
};

pub const flag_names = [_][]const u8{
    "nsw",
    "nuw",
    "exact",
    "inbounds",
    "nnan",
    "ninf",
    "nsz",
    "reassoc",
    "contract",
    "arcp",
    "volatile",
};

pub fn setFlag(flags: *Flags, name: []const u8) bool {
    if (std.mem.eql(u8, name, "nsw")) {
        flags.nsw = true;
    } else if (std.mem.eql(u8, name, "nuw")) {
        flags.nuw = true;
    } else if (std.mem.eql(u8, name, "exact")) {
        flags.exact = true;
    } else if (std.mem.eql(u8, name, "inbounds")) {
        flags.inbounds = true;
    } else if (std.mem.eql(u8, name, "nnan")) {
        flags.nnan = true;
    } else if (std.mem.eql(u8, name, "ninf")) {
        flags.ninf = true;
    } else if (std.mem.eql(u8, name, "nsz")) {
        flags.nsz = true;
    } else if (std.mem.eql(u8, name, "reassoc")) {
        flags.reassoc = true;
    } else if (std.mem.eql(u8, name, "contract")) {
        flags.contract = true;
    } else if (std.mem.eql(u8, name, "arcp")) {
        flags.arcp = true;
    } else if (std.mem.eql(u8, name, "volatile")) {
        flags.volatile_ = true;
    } else {
        return false;
    }
    return true;
}

pub fn isIdentifier(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s, 0..) |c, i| {
        const alpha = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
        const digit = c >= '0' and c <= '9';
        if (i == 0 and !alpha) return false;
        if (!alpha and !digit) return false;
    }
    return true;
}

pub const TypedKind = enum {
    int,
    float,
};

pub const TypedOp = enum {
    add,
    sub,
    mul,
    sdiv,
    udiv,
    srem,
    urem,
    and_,
    or_,
    xor,
    shl,
    lshr,
    ashr,
    fadd,
    fsub,
    fmul,
    fdiv,
    fneg,
    fabs,
    select,
    icmp_eq,
    icmp_ne,
    icmp_ult,
    icmp_ule,
    icmp_ugt,
    icmp_uge,
    icmp_slt,
    icmp_sle,
    icmp_sgt,
    icmp_sge,
    sext,
    zext,
    trunc,
    bitcast,
    sitofp,
    uitofp,
    fptosi,
    fptoui,
    fpext,
    fptrunc,
};

pub const TypedVar = struct {
    name: []const u8,
    width: u32,
    kind: TypedKind,
};

pub const TypedOpNode = struct {
    op: TypedOp,
    operands: []const TypedNode,
    width: u32,
    flags: Flags = .{},
};

pub const TypedNode = union(enum) {
    var_: []const u8,
    int_lit: struct {
        value: i128,
        width: u32,
    },
    op: TypedOpNode,
};
