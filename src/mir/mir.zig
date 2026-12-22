const std = @import("std");
const ir = @import("../ir/ir.zig");

pub const VReg = u32;
pub const no_vreg: VReg = std.math.maxInt(u32);
pub const CmpPred = ir.CmpPred;

pub const TypeKind = enum {
    void,
    int,
    float,
    ptr,
    ref,
};

pub const MirType = struct {
    kind: TypeKind = .void,
    bits: u16 = 0,

    pub fn isVoid(self: MirType) bool {
        return self.kind == .void;
    }

    pub fn isFloat(self: MirType) bool {
        return self.kind == .float;
    }

    pub fn isInt(self: MirType) bool {
        return self.kind == .int;
    }

    pub fn isPointer(self: MirType) bool {
        return self.kind == .ptr or self.kind == .ref;
    }
};

pub const Op = enum {
    mov,
    const_int,
    const_float,
    const_null,

    add,
    sub,
    mul,
    udiv,
    sdiv,
    urem,
    srem,
    and_,
    or_,
    xor,
    shl,
    lshr,
    ashr,

    udiv_safe,
    sdiv_safe,
    urem_safe,
    srem_safe,

    fadd,
    fsub,
    fmul,
    fdiv,
    fneg,
    fabs,

    icmp,
    fcmp,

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

    select,
    freeze,
    ptradd,

    alloca,
    load,
    store,
    global_addr,
    call,

    br,
    brif,
    ret,
    unreachable_,

    pub fn isTerminator(self: Op) bool {
        return switch (self) {
            .br, .brif, .ret, .unreachable_ => true,
            else => false,
        };
    }
};

pub const ParamKind = enum {
    none,
    function,
    block,
};

pub const VRegInfo = struct {
    ty: MirType,
    def_block: ?u32 = null,
    param: ParamKind = .none,
};

pub const AllocaInfo = struct {
    alignment: u32,
    bytes: u64,
};

pub const Edge = struct {
    target: u32,
    args: []const VReg,
};

pub const BrIfInfo = struct {
    then_edge: Edge,
    else_edge: Edge,
};

pub const CallTarget = union(enum) {
    symbol: []const u8,
    indirect: VReg,
};

pub const Extra = union(enum) {
    none,
    cmp: CmpPred,
    alloca: AllocaInfo,
    symbol: []const u8,
    call: CallTarget,
    edge: Edge,
    brif: BrIfInfo,
};

pub const ImmOperand = enum {
    none,
    rhs,
};

pub const Inst = struct {
    op: Op,
    dst: ?VReg = null,
    ty: MirType = .{},
    operands: []const VReg = &.{},
    imm: u64 = 0,
    imm_operand: ImmOperand = .none,
    addr_alloca: ?VReg = null,
    addr_index: ?VReg = null,
    addr_scale: u8 = 1,
    addr_disp: i32 = 0,
    extra: Extra = .none,
    source_loc: ?ir.SourceLoc = null,
};

pub const Block = struct {
    params: []VReg,
    insts: []Inst,
};

pub const Function = struct {
    name: []const u8,
    ret_ty: MirType,
    params: []VReg,
    entry: u32,
    blocks: []Block,
    vregs: []VRegInfo,
    value_vregs: []const VReg = &.{},
};
