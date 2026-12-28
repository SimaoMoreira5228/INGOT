const std = @import("std");

pub const TargetKind = enum {
    x86_64,
    aarch64,
    riscv64,
};

pub const RegClass = struct {
    name: []const u8,
    members: []const []const u8,
    caller: []const []const u8 = &.{},
    callee: []const []const u8 = &.{},
};

pub const EnumDecl = struct {
    name: []const u8,
    members: []const []const u8,
};

pub const AliasDecl = struct {
    name: []const u8,
    target: []const u8,
};

pub const AddrField = struct {
    name: []const u8,
    type_name: []const u8 = "",
    is_list: bool = false,
    list_values: []const i64 = &.{},
    optional: bool = false,
};

pub const AddrModeDecl = struct {
    name: []const u8,
    fields: []const AddrField,
};

pub const VecElemKind = enum {
    int,
    float,
};

pub const VecLane = struct {
    kind: VecElemKind,
    bits: u16,
};

pub const VecOpDecl = struct {
    name: []const u8,
    lanes: []const VecLane,
    cost: u16 = 1,
};

pub const VecUnitDecl = struct {
    name: []const u8,
    lanes: []const VecLane,
    widths: []const u16,
    partial: bool,
    ops: []const VecOpDecl,
};

pub const OperandDecl = struct {
    name: []const u8,
    type_name: []const u8,
    tied_alias: ?[]const u8 = null,
    optional: bool = false,
};

pub const EncOp = union(enum) {
    prefix: u8,
    rex: struct { w: bool },
    // NOTE: `vex` names the operand in `VEX.vvvv`; `ymm` adds a 256-bit form, `l1` has only that.
    vex: ?[]const u8,
    ymm,
    l1,
    avx,
    opcode: u8,
    opcode_cond: struct { base: u8, operand: []const u8 },
    opcode_reg: struct { base: u8, operand: []const u8 },
    modrm_reg: struct { reg: []const u8, rm: []const u8 },
    modrm_ext: struct { ext: u8, rm: []const u8 },
    rip_rel: struct { reg: []const u8 },
    imm: struct { width: u8, operand: []const u8 },
    word_base: u32,
    bitfield: struct { operand: []const u8, lsb: u6, width: u6, scale: u8, src_lsb: u8 = 0, src_width: u8 = 0 },
};

pub const FlagList = struct {
    writes: []const []const u8 = &.{},
    reads: []const []const u8 = &.{},
    clobbers: []const []const u8 = &.{},
};

pub const Sched = struct {
    unit: []const u8,
    latency: u16 = 1,
};

pub const PatOp = struct {
    name: []const u8,
    args: []const PatNode,
};

pub const PatNode = union(enum) {
    op: PatOp,
    leaf: []const u8,
    int: i64,
};

pub const Inst = struct {
    name: []const u8,
    operands: []const OperandDecl,
    encode: []const EncOp,
    flags: ?FlagList = null,
    sched: ?Sched = null,
    pattern: ?PatNode = null,
    pattern_unverified: bool = false,
    semantics: ?PatNode = null,
    asm_text: ?[]const u8 = null,
    line: usize = 0,
};

pub const Spec = struct {
    target_name: []const u8,
    kind: TargetKind,
    regclasses: []const RegClass,
    enums: []const EnumDecl,
    aliases: []const AliasDecl,
    addrmodes: []const AddrModeDecl,
    insts: []const Inst,
    vecunits: []const VecUnitDecl = &.{},
};
