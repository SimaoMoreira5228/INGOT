const types = @import("types.zig");
const Type = types.Type;

pub const Flags = packed struct(u16) {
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
    _: u5 = 0,
};

pub const Op = enum {
    param,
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
    popcount,
    byteswap,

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
    call,
    global_addr,

    br,
    brif,
    switch_,
    ret,
    unreachable_,

    add_ovf_s,
    add_ovf_u,
    sub_ovf_s,
    sub_ovf_u,
    mul_ovf_s,
    mul_ovf_u,

    add_trap_s,
    add_trap_u,
    sub_trap_s,
    sub_trap_u,
    mul_trap_s,
    mul_trap_u,

    check_bounds,
    check_null,
    trap,

    udiv_safe,
    sdiv_safe,
    urem_safe,
    srem_safe,

    extract,
    splat,
    insert,
    shuffle,
    safepoint_poll,
    ref_derive,
    gc_load_ref,
    gc_store_ref,

    atomic_load,
    atomic_store,
    atomic_rmw,
    atomic_cmpxchg,
    va_start,
    va_arg,
    va_area,
    stack_save,
    stack_restore,
    fence,

    // NOTE: appended, since the binary format stores operations by number.
    umulh,
    // NOTE: a hint that the memory at the operand is about to be read or written. It never faults.
    prefetch,
    // NOTE: the zeros below the lowest set bit, or above the highest. Both give the width for zero.
    ctz,
    clz,
    // NOTE: GNU inline assembly. Nothing is known about it beyond its constraints and clobbers.
    asm_,

    pub fn isTerminator(self: Op) bool {
        return switch (self) {
            .br, .brif, .switch_, .ret, .unreachable_, .trap => true,
            else => false,
        };
    }

    pub fn isPure(self: Op) bool {
        return switch (self) {
            .param,
            .alloca,
            .load,
            .store,
            .call,
            .br,
            .brif,
            .ret,
            .unreachable_,
            .add_trap_s,
            .add_trap_u,
            .sub_trap_s,
            .sub_trap_u,
            .mul_trap_s,
            .mul_trap_u,
            .check_bounds,
            .check_null,
            .trap,
            .safepoint_poll,
            .gc_load_ref,
            .gc_store_ref,
            .atomic_load,
            .atomic_store,
            .atomic_rmw,
            .atomic_cmpxchg,
            .fence,
            .va_start,
            .va_arg,
            .stack_save,
            .stack_restore,
            .prefetch,
            .asm_,
            => false,
            else => true,
        };
    }

    pub fn isBinaryInt(self: Op) bool {
        return switch (self) {
            .add,
            .sub,
            .mul,
            .udiv,
            .sdiv,
            .urem,
            .srem,
            .and_,
            .or_,
            .xor,
            .shl,
            .lshr,
            .ashr,
            .udiv_safe,
            .sdiv_safe,
            .urem_safe,
            .srem_safe,
            .umulh,
            .add_ovf_s,
            .add_ovf_u,
            .sub_ovf_s,
            .sub_ovf_u,
            .mul_ovf_s,
            .mul_ovf_u,
            .add_trap_s,
            .add_trap_u,
            .sub_trap_s,
            .sub_trap_u,
            .mul_trap_s,
            .mul_trap_u,
            => true,
            else => false,
        };
    }

    pub fn isBinaryFloat(self: Op) bool {
        return switch (self) {
            .fadd, .fsub, .fmul, .fdiv => true,
            else => false,
        };
    }
};

pub const CmpPred = enum {
    eq,
    ne,
    ult,
    ule,
    ugt,
    uge,
    slt,
    sle,
    sgt,
    sge,
    oeq,
    one,
    olt,
    ole,
    ogt,
    oge,
    ord,
    uno,
};

pub const ScopeKind = enum(u8) {
    none,
    alias,
    no_alias,
};

pub const MemoryInfo = struct {
    alignment: u32 = 1,
    volatile_: bool = false,
    alias_class: u32 = 0,
    scope: u32 = 0,
    scope_kind: ScopeKind = .none,
};

pub const AllocaInfo = struct {
    elem_ty: *const Type,
    alignment: u32 = 1,
};

pub const MemoryOrdering = enum(u8) {
    relaxed,
    acquire,
    release,
    acq_rel,
    seq_cst,
};

pub const AtomicRmwOp = enum(u8) {
    xchg,
    add,
    sub,
    and_,
    or_,
    xor,
};

pub const AtomicInfo = struct {
    ordering: MemoryOrdering = .seq_cst,
    failure_ordering: MemoryOrdering = .relaxed,
    rmw_op: AtomicRmwOp = .xchg,
    memory: MemoryInfo = .{},
};

pub const SourceLoc = struct {
    file: u32 = 0,
    line: u32 = 0,
    column: u32 = 0,
};

pub fn flagsFromBits(bits: u32) Flags {
    return @bitCast(@as(u16, @truncate(bits)));
}

pub fn flagsToBits(flags: Flags) u32 {
    return @as(u16, @bitCast(flags));
}
