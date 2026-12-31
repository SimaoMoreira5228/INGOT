const std = @import("std");
const ir = @import("../ir/mod.zig");

pub const VReg = u32;
pub const no_vreg: VReg = std.math.maxInt(u32);
pub const CmpPred = ir.CmpPred;

pub const TypeKind = enum {
    void,
    int,
    float,
    ptr,
    ref,
    vector,
    x87,
};

pub const MirType = struct {
    kind: TypeKind = .void,
    bits: u16 = 0,
    lanes: u16 = 1,
    elem_kind: TypeKind = .void,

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

    pub fn isVector(self: MirType) bool {
        return self.kind == .vector;
    }

    pub fn isX87(self: MirType) bool {
        return self.kind == .x87;
    }

    pub fn isYmm(self: MirType) bool {
        return self.kind == .vector and self.totalBits() == 256;
    }

    pub fn slotBytes(self: MirType) u32 {
        if (self.isYmm()) return 32;
        return if (self.isWide()) 16 else 8;
    }

    pub fn isWide(self: MirType) bool {
        return self.kind == .vector or self.kind == .x87;
    }

    pub fn totalBits(self: MirType) u32 {
        if (self.kind == .vector) {
            return @as(u32, self.bits) * @as(u32, self.lanes);
        }
        if (self.isPointer()) return 64;
        return self.bits;
    }

    pub fn eql(a: MirType, b: MirType) bool {
        return a.kind == b.kind and a.bits == b.bits and a.lanes == b.lanes and a.elem_kind == b.elem_kind;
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
    umulh,
    // NOTE: the result is the wrapped value; an `overflow` reading the flags must follow at once.
    add_ovf,
    sub_ovf,
    smul_ovf,
    umul_ovf,
    overflow,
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
    popcount,
    ctz,
    clz,
    byteswap,
    rotl,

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

    splat,
    extract,
    insert,
    shuffle,

    alloca,
    load,
    store,
    global_addr,
    call,
    ref_derive,
    gc_load_ref,
    gc_store_ref,
    call_result,
    check_bounds,
    atomic_load,
    atomic_store,
    atomic_rmw,
    atomic_cmpxchg,
    va_area,
    fence,
    // NOTE: a dynamically sized `alloca`; `extra.alloca.bytes` is the element size.
    alloca_dynamic,
    stack_save,
    stack_restore,
    frame_address,
    prefetch,
    // NOTE: the result is the first output; an `asm_result` follows for each further one.
    asm_,
    asm_result,
    vector_op,

    br,
    brif,
    ret,
    unreachable_,

    pub fn movesStack(self: Op) bool {
        return switch (self) {
            .alloca_dynamic, .stack_restore => true,
            else => false,
        };
    }

    pub fn isCallLike(self: Op) bool {
        return switch (self) {
            .call, .gc_load_ref, .gc_store_ref => true,
            else => false,
        };
    }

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

pub const AtomicExtra = struct {
    ordering: ir.MemoryOrdering = .seq_cst,
    failure_ordering: ir.MemoryOrdering = .relaxed,
    rmw_op: ir.AtomicRmwOp = .xchg,
};

pub const Extra = union(enum) {
    none,
    cmp: CmpPred,
    atomic: AtomicExtra,
    alloca: AllocaInfo,
    symbol: []const u8,
    tls_symbol: []const u8,
    got_symbol: []const u8,
    tls_descriptor: []const u8,
    call: CallTarget,
    edge: Edge,
    brif: BrIfInfo,
    shuffle: []const u32,
    result_register: u8,
    prefetch: ir.PrefetchInfo,
    asm_: *const ir.AsmInfo,
    vector: ir.VectorExtra,
    overflow: OverflowFlag,
};

pub const OverflowFlag = enum {
    overflow,
    carry,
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
    trap_code: u16 = 0,
    tail: bool = false,
    nogc: bool = false,
    // NOTE: a truncation that drops only bits known to be zero.
    drops_zeros: bool = false,
    // NOTE: a call marked as variadic, or to a function declared so.
    variadic_call: bool = false,
    call_cc: ir.CallingConvention = .c,
    source_loc: ?ir.SourceLoc = null,
    arg_places: []const ir.ArgPlace = &.{},

    // NOTE: a value that one instruction rebuilds without touching the flags or calling anything.
    pub fn isCheapToRebuild(self: *const Inst) bool {
        return switch (self.op) {
            .const_int, .const_null => true,
            .global_addr => self.extra == .symbol or self.extra == .got_symbol,
            else => false,
        };
    }

    // NOTE: the pointer a load or store adds its offsets to, unless it addresses a slot or a symbol.
    pub fn baseOperand(self: *const Inst) ?VReg {
        if (self.addr_alloca != null or self.extra == .symbol) return null;
        return self.operands[0];
    }

    pub fn storedValue(self: *const Inst) VReg {
        return self.operands[self.operands.len - 1];
    }

    pub fn isSafepoint(self: *const Inst) bool {
        return self.op.isCallLike() and !self.nogc;
    }
};

pub const Block = struct {
    params: []VReg,
    insts: []Inst,
};

pub const Function = struct {
    name: []const u8,
    gc_strategy: ?*const ir.gc.Strategy = null,
    ret_ty: MirType,
    ret_arity: u8 = 1,
    variadic: bool = false,
    param_places: []const ir.ArgPlace = &.{},
    params: []VReg,
    entry: u32,
    blocks: []Block,
    vregs: []VRegInfo,
    value_vregs: []const VReg = &.{},

    pub fn hasInlineAsm(self: *const Function) bool {
        for (self.blocks) |block| {
            for (block.insts) |inst| {
                if (inst.op == .asm_) return true;
            }
        }
        return false;
    }

    pub fn hasDynamicFrame(self: *const Function) bool {
        for (self.blocks) |block| {
            for (block.insts) |inst| {
                if (inst.op.movesStack()) return true;
            }
        }
        return false;
    }
};
