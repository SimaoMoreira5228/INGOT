const mir_target = @import("../../../mir/target.zig");
const mir_lower = @import("../../../mir/lower/mod.zig");
const mir_opt = @import("../../../mir/opt/mod.zig");
const regalloc = @import("../../../regalloc/mod.zig");
const mir = @import("../../../mir/mod.zig");
const sched_mod = @import("../../../sched/model.zig");
const encode = @import("x86_64_gen");
const vector_meta = @import("vector_meta.zig");

pub const gpr_pool = [_]u8{
    @backingInt(encode.Reg.r10),
    @backingInt(encode.Reg.r11),
    @backingInt(encode.Reg.rbx),
    @backingInt(encode.Reg.rbp),
    @backingInt(encode.Reg.r12),
    @backingInt(encode.Reg.r13),
    @backingInt(encode.Reg.r14),
    @backingInt(encode.Reg.r15),
};

pub const leaf_gpr_pool = [_]u8{
    @backingInt(encode.Reg.r10),
    @backingInt(encode.Reg.r11),
    @backingInt(encode.Reg.rdi),
    @backingInt(encode.Reg.rsi),
    @backingInt(encode.Reg.r8),
    @backingInt(encode.Reg.r9),
    @backingInt(encode.Reg.rbx),
    @backingInt(encode.Reg.rbp),
    @backingInt(encode.Reg.r12),
    @backingInt(encode.Reg.r13),
    @backingInt(encode.Reg.r14),
    @backingInt(encode.Reg.r15),
};

pub const gpr_pool_without_rbp = withoutRbp(&gpr_pool);
pub const leaf_gpr_pool_without_rbp = withoutRbp(&leaf_gpr_pool);

fn withoutRbp(comptime pool: []const u8) [pool.len - 1]u8 {
    var result: [pool.len - 1]u8 = undefined;
    var count: usize = 0;
    for (pool) |id| {
        if (id == @backingInt(encode.Reg.rbp)) continue;
        result[count] = id;
        count += 1;
    }
    return result;
}

pub const fpr_pool = [_]u8{ 8, 9, 10, 11, 12, 13, 14, 15 };

// NOTE: `xmm0` and `xmm1` are the scratch registers of the emitters, and `park_fpr` holds a general
// register while one of them borrows it.
pub const first_leaf_fpr = 2;
pub const park_fpr = 7;
pub const leaf_fpr_pool = [_]u8{ 2, 3, 4, 5, 6 } ++ fpr_pool;

pub const callee_gprs = [_]u8{
    @backingInt(encode.Reg.rbx),
    @backingInt(encode.Reg.rbp),
    @backingInt(encode.Reg.r12),
    @backingInt(encode.Reg.r13),
    @backingInt(encode.Reg.r14),
    @backingInt(encode.Reg.r15),
};

const scratch_rcx: u32 = 1 << @backingInt(encode.Reg.rcx);
const scratch_rdx: u32 = 1 << @backingInt(encode.Reg.rdx);

pub const scratch_pool = [_]u8{ @backingInt(encode.Reg.rdx), @backingInt(encode.Reg.rcx) };

// NOTE: check an emitter before listing its operation here; unlisted ones destroy both scratch registers.
pub fn clobbers(func: *const mir.Function, inst: mir.Inst) u32 {
    const both = scratch_rcx | scratch_rdx;
    if (inst.ty.isWide()) return both;
    return switch (inst.op) {
        .asm_ => if (inst.extra.asm_.usesRegisters()) both else 0,
        .mov,
        .freeze,
        .const_int,
        .const_null,
        .const_float,
        .add,
        .sub,
        .mul,
        .and_,
        .or_,
        .xor,
        .rotl,
        .add_ovf,
        .sub_ovf,
        .smul_ovf,
        .overflow,
        .byteswap,
        .fadd,
        .fsub,
        .fmul,
        .fdiv,
        .sext,
        .zext,
        .trunc,
        .bitcast,
        .fpext,
        .fptrunc,
        .ptradd,
        .ref_derive,
        .load,
        .store,
        .call,
        .fneg,
        .fabs,
        .br,
        .brif,
        .ret,
        .unreachable_,
        => 0,
        .shl, .lshr, .ashr => if (inst.imm_operand == .rhs) 0 else scratch_rcx,
        .ctz, .clz => scratch_rcx,
        .icmp => blk: {
            const ty = func.vregs[inst.operands[0]].ty;
            if (ty.isVector()) break :blk both;
            break :blk if (inst.imm_operand != .rhs and ty.kind == .int and ty.bits < 32) both else 0;
        },
        .select => if (inst.ty.isX87()) both else 0,
        .global_addr => if (inst.extra == .tls_descriptor) both else 0,
        else => both,
    };
}

pub fn regFromId(id: u8) error{InvalidRegister}!encode.Reg {
    if (id > @backingInt(encode.Reg.r15)) return error.InvalidRegister;
    return @fromBackingInt(@intCast(id));
}

pub fn dwarfRegNumber(reg: encode.Reg) u16 {
    return switch (reg) {
        .rax => 0,
        .rdx => 1,
        .rcx => 2,
        .rbx => 3,
        .rsi => 4,
        .rdi => 5,
        .rbp => 6,
        .rsp => 7,
        .r8 => 8,
        .r9 => 9,
        .r10 => 10,
        .r11 => 11,
        .r12 => 12,
        .r13 => 13,
        .r14 => 14,
        .r15 => 15,
    };
}

pub fn dwarfReg(location: regalloc.Location) ?u16 {
    return switch (location) {
        .gpr => |id| dwarfRegNumber(regFromId(id) catch return null),
        .fpr => |xmm| if (xmm < 16) 17 + @as(u16, xmm) else null,
        else => null,
    };
}

fn scheduleFrom(id: encode.InstId, op: mir.Op) sched_mod.InstSchedule {
    const desc = encode.instDesc(id);
    var result = sched_mod.InstSchedule{
        .unit = sched_mod.unitFromName(desc.sched.unit),
        .latency = desc.sched.latency,
    };
    switch (op) {
        .mul => result.unit = .mul,
        .udiv, .sdiv, .urem, .srem, .udiv_safe, .sdiv_safe, .urem_safe, .srem_safe => result.unit = .div,
        .fadd,
        .fsub,
        .fmul,
        .fdiv,
        .fneg,
        .fabs,
        .fcmp,
        .sitofp,
        .uitofp,
        .fptosi,
        .fptoui,
        .fpext,
        .fptrunc,
        => result.unit = .fp,
        .call, .call_result => result.unit = .call,
        else => {},
    }
    return result;
}

fn intBinaryId(op: mir.Op, is32: bool, vector: bool, imm: bool) encode.InstId {
    if (vector) {
        return switch (op) {
            .add => .PADDD,
            .sub => .PSUBD,
            .mul => .PMULLD,
            .and_ => .PAND,
            .or_ => .POR,
            .xor => .PXOR,
            .shl => .PSLLDimm,
            .lshr => .PSRLDimm,
            .ashr => .PSRADimm,
            else => .PADDD,
        };
    }
    return switch (op) {
        .add => if (imm) (if (is32) .ADD32ri32 else .ADD64ri32) else (if (is32) .ADD32rr else .ADD64rr),
        .sub => if (imm) (if (is32) .SUB32ri32 else .SUB64ri32) else (if (is32) .SUB32rr else .SUB64rr),
        .mul => if (imm) (if (is32) .IMUL32rri else .IMUL64rri) else (if (is32) .IMUL32rr else .IMUL64rr),
        .and_ => if (imm) (if (is32) .AND32ri32 else .AND64ri32) else (if (is32) .AND32rr else .AND64rr),
        .or_ => if (imm) (if (is32) .OR32ri32 else .OR64ri32) else (if (is32) .OR32rr else .OR64rr),
        .xor => if (imm) (if (is32) .XOR32ri32 else .XOR64ri32) else (if (is32) .XOR32rr else .XOR64rr),
        .shl => if (imm) (if (is32) .SHL32ri8 else .SHL64ri8) else (if (is32) .SHL32rCL else .SHL64rCL),
        .lshr => if (imm) (if (is32) .SHR32ri8 else .SHR64ri8) else (if (is32) .SHR32rCL else .SHR64rCL),
        .ashr => if (imm) (if (is32) .SAR32ri8 else .SAR64ri8) else (if (is32) .SAR32rCL else .SAR64rCL),
        .rotl => if (is32) .ROL32ri8 else .ROL64ri8,
        else => .ADD64rr,
    };
}

fn schedLookup(inst: *const mir.Inst) sched_mod.InstSchedule {
    const ty = inst.ty;
    const bits = if (ty.isPointer()) @as(u16, 64) else ty.bits;
    const is32 = bits == 32;
    const vector = ty.isWide();
    const imm = inst.imm_operand != .none;
    const id: encode.InstId = switch (inst.op) {
        .va_area => .LEA64rm,
        .alloca_dynamic => .SUB64rr,
        .stack_save => .MOV64rr,
        .frame_address => .MOV64rr,
        .stack_restore => .MOV64rr,
        .mov, .freeze => if (vector)
            .MOVDQUrr
        else if (ty.isFloat())
            (if (is32) .MOVSSrr else .MOVSDrr)
        else
            (if (is32) .MOV32rr else .MOV64rr),
        .const_int, .const_null => if (is32) .MOV32ri else .MOV64ri,
        .const_float => .MOV64ri,
        .add, .sub, .mul, .and_, .or_, .xor, .shl, .lshr, .ashr => intBinaryId(inst.op, is32, vector, imm),
        .umulh => .MUL64r,
        .add_ovf => if (is32) .ADD32rr else .ADD64rr,
        .sub_ovf => if (is32) .SUB32rr else .SUB64rr,
        .smul_ovf => if (is32) .IMUL32rr else .IMUL64rr,
        .umul_ovf => if (is32) .MUL32r else .MUL64r,
        .overflow => .SETccReg,
        .rotl => if (is32) .ROL32ri8 else .ROL64ri8,
        .popcount => .IMUL64rr,
        .ctz => if (bits == 64) .BSF64rr else .BSF32rr,
        .clz => .BSR64rr,
        .byteswap => if (bits == 16) .BSWAP32r else if (is32) .BSWAP32r else .BSWAP64r,
        .udiv, .urem, .udiv_safe, .urem_safe => if (is32) .DIV32r else .DIV64r,
        .sdiv, .srem, .sdiv_safe, .srem_safe => if (is32) .IDIV32r else .IDIV64r,
        .fadd => if (vector) (if (is32) .ADDPSrr else .ADDPDrr) else (if (is32) .ADDSSrr else .ADDSDrr),
        .fsub => if (vector) (if (is32) .SUBPSrr else .SUBPDrr) else (if (is32) .SUBSSrr else .SUBSDrr),
        .fmul => if (vector) (if (is32) .MULPSrr else .MULPDrr) else (if (is32) .MULSSrr else .MULSDrr),
        .fdiv => if (vector) (if (is32) .DIVPSrr else .DIVPDrr) else (if (is32) .DIVSSrr else .DIVSDrr),
        .fneg => if (vector) .XORPSrr else .XOR64rr,
        .fabs => if (vector) .ANDPDrr else .AND64rr,
        .icmp => if (is32) .CMP32rr else .CMP64rr,
        .fcmp => if (is32) .UCOMISSrr else .UCOMISDrr,
        .sext => .MOVSXD64,
        .zext => .MOVZX32r8,
        .trunc => .MOV32rr,
        .bitcast => if (ty.isFloat()) (if (is32) .MOVSSrr else .MOVSDrr) else .MOV64rr,
        .sitofp, .uitofp => if (is32) .CVTSI2SS64 else .CVTSI2SD64,
        .fptosi, .fptoui => if (is32) .CVTTSS2SI64 else .CVTTSD2SI64,
        .fpext => .CVTSS2SDrr,
        .fptrunc => .CVTSD2SSrr,
        .select => if (is32) .CMOV32rr else .CMOV64rr,
        .splat => .PSHUFD,
        .extract => .PSHUFD,
        .insert => .PUNPCKLQDQ,
        .shuffle => .PSHUFD,
        .ptradd, .ref_derive => if (is32) .LEA32rm else .LEA64rm,
        .gc_load_ref => .MOV64rm,
        .gc_store_ref => .MOV64mr,
        .load => if (vector) .MOVDQUrm else if (ty.isFloat()) (if (is32) .MOVSSrm else .MOVSDrm) else switch (bits) {
            1, 8 => .MOVZX32m8,
            16 => .MOVZX32m16,
            32 => .MOV32rm,
            else => .MOV64rm,
        },
        .store => if (vector) .MOVDQUmr else if (ty.isFloat()) (if (is32) .MOVSSmr else .MOVSDmr) else switch (bits) {
            1, 8 => .MOV8mr,
            16 => .MOV16mr,
            32 => .MOV32mr,
            else => .MOV64mr,
        },
        .atomic_load => switch (bits) {
            8 => .MOVZX32m8,
            16 => .MOVZX32m16,
            32 => .MOV32rm,
            else => .MOV64rm,
        },
        .atomic_store => switch (bits) {
            8 => .MOV8mr,
            16 => .MOV16mr,
            32 => .MOV32mr,
            else => .MOV64mr,
        },
        .atomic_rmw => switch (bits) {
            8 => .XADD8mr,
            16 => .XADD16mr,
            32 => .XADD32mr,
            else => .XADD64mr,
        },
        .atomic_cmpxchg => switch (bits) {
            8 => .CMPXCHG8mr,
            16 => .CMPXCHG16mr,
            32 => .CMPXCHG32mr,
            else => .CMPXCHG64mr,
        },
        .fence => .MFENCE,
        .prefetch => .PREFETCHT0,
        .alloca => .LEA64rm,
        .global_addr => .LEA64rip,
        .call => .CALLrel32,
        .call_result, .asm_, .asm_result => .CALLrel32,
        .vector_op => .PSHUFD,
        .check_bounds => .CMP64rr,
        .br => .JMPrel32,
        .brif => .JCCrel32,
        .ret => .RET64,
        .unreachable_ => .UD2,
    };
    return scheduleFrom(id, inst.op);
}

pub const schedule_model = sched_mod.Model{
    .lookup = schedLookup,
    .cpu = .{
        .name = "generic",
        .overrides = &.{},
    },
};

pub const target_config = mir_target.Config{
    .int_arg_count = 6,
    .float_arg_count = 8,
    .gpr_pool = &gpr_pool,
    .leaf_gpr_pool = &leaf_gpr_pool,
    .int_arg_regs = &.{
        @backingInt(encode.Reg.rdi),
        @backingInt(encode.Reg.rsi),
        @backingInt(encode.Reg.rdx),
        @backingInt(encode.Reg.rcx),
        @backingInt(encode.Reg.r8),
        @backingInt(encode.Reg.r9),
    },
    .fpr_pool = &fpr_pool,
    .clobbers = clobbers,
    .callee_gprs = &callee_gprs,
    .gpr_caller_count = 2,
    .leaf_gpr_caller_count = 6,
    .fpr_caller_count = 8,
    .stack_alignment = 16,
    .frame_alignment = 8,
    .word_size = 8,
    .entry_stack_offset = 8,
    .sched_model = &schedule_model,
};

pub const lower_config = mir_lower.LowerConfig{
    .vector_gate = vector_meta.lowerGate(),
    .overflow_flags = true,
    .tail_calls = true,
    .custom_conventions = true,
    .win64_convention = true,
    .c_vectors = true,
    .vector_compare = true,
    .vector_ops = true,
    .inline_asm = true,
    .x87 = true,
};

pub fn lowerConfig(avx2: bool) mir_lower.LowerConfig {
    var config = lower_config;
    if (avx2) {
        config.vector_gate = vector_meta.avx2LowerGate();
        config.vector_bits = 256;
    }
    return config;
}

pub const opt_config = mir_opt.Config{
    .immediate_bits = 32,
    .compares_words = true,
};
