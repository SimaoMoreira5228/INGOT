const mir_target = @import("../../../mir/target.zig");
const mir_lower = @import("../../../mir/lower/mod.zig");
const mir_opt = @import("../../../mir/opt/mod.zig");
const regalloc = @import("../../../regalloc/mod.zig");
const mir = @import("../../../mir/mod.zig");
const sched_mod = @import("../../../sched/model.zig");
const encode = @import("riscv64_gen");

const R = encode.Regs;
const F = encode.FRegs;

pub const gpr_pool = [_]u8{
    R.t3,
    R.t4,
    R.t5,
    R.t6,
    R.s1,
    R.s2,
    R.s3,
    R.s4,
    R.s5,
    R.s6,
    R.s7,
    R.s8,
    R.s9,
    R.s10,
    R.s11,
};

pub const leaf_gpr_pool = gpr_pool;

pub const fpr_pool = [_]u8{
    F.ft2,
    F.ft3,
    F.ft4,
    F.ft5,
    F.ft6,
    F.ft7,
    F.ft8,
    F.ft9,
    F.ft10,
    F.ft11,
    F.fs0,
    F.fs1,
    F.fs2,
    F.fs3,
    F.fs4,
    F.fs5,
    F.fs6,
    F.fs7,
    F.fs8,
    F.fs9,
    F.fs10,
    F.fs11,
};

pub const callee_gprs = [_]u8{
    R.s1,
    R.s2,
    R.s3,
    R.s4,
    R.s5,
    R.s6,
    R.s7,
    R.s8,
    R.s9,
    R.s10,
    R.s11,
};

pub const callee_fprs = [_]u8{
    F.fs0,
    F.fs1,
    F.fs2,
    F.fs3,
    F.fs4,
    F.fs5,
    F.fs6,
    F.fs7,
    F.fs8,
    F.fs9,
    F.fs10,
    F.fs11,
};

pub fn regFromId(id: u8) error{InvalidRegister}!encode.Reg {
    if (id > R.t6) return error.InvalidRegister;
    return @intCast(id);
}

pub fn fprFromId(id: u8) error{InvalidRegister}!encode.FReg {
    if (id > F.ft11) return error.InvalidRegister;
    return @intCast(id);
}

pub fn dwarfReg(location: regalloc.Location) ?u16 {
    return switch (location) {
        .gpr => |id| if (id <= 31) @as(u16, id) else null,
        .fpr => |id| if (id <= 31) 32 + @as(u16, id) else null,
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

fn intBinaryId(op: mir.Op, is32: bool) encode.InstId {
    return switch (op) {
        .add => if (is32) .ADDW else .ADD,
        .sub => if (is32) .SUBW else .SUB,
        .mul => if (is32) .MULW else .MUL,
        .and_ => .AND,
        .or_ => .OR,
        .xor => .XOR,
        .shl => if (is32) .SLLW else .SLL,
        .lshr => if (is32) .SRLW else .SRL,
        .ashr => if (is32) .SRAW else .SRA,
        else => .ADD,
    };
}

fn schedLookup(inst: *const mir.Inst) sched_mod.InstSchedule {
    const ty = inst.ty;
    if (ty.isVector()) {
        return .{ .unit = .other, .latency = 0 };
    }
    const bits = if (ty.isPointer()) @as(u16, 64) else ty.bits;
    const is32 = bits == 32;
    const id: ?encode.InstId = switch (inst.op) {
        .mov, .freeze => if (ty.isFloat()) (if (is32) .FSGNJ32 else .FSGNJ64) else .ADD,
        .const_int, .const_null, .const_float => .LUI,
        .add, .sub, .mul, .and_, .or_, .xor, .shl, .lshr, .ashr => intBinaryId(inst.op, is32),
        .rotl => .SLLI,
        .popcount, .byteswap, .ctz, .clz => .ADD,
        .udiv, .urem, .udiv_safe, .urem_safe => if (is32) .DIVUW else .DIVU,
        .sdiv, .srem, .sdiv_safe, .srem_safe => if (is32) .DIVW else .DIV,
        .fadd => if (is32) .FADD32 else .FADD64,
        .fsub => if (is32) .FSUB32 else .FSUB64,
        .fmul => if (is32) .FMUL32 else .FMUL64,
        .fdiv => if (is32) .FDIV32 else .FDIV64,
        .fneg => if (is32) .FNEG32 else .FNEG64,
        .fabs => if (is32) .FABS32 else .FABS64,
        .icmp => .SLT,
        .fcmp => if (is32) .FEQ32 else .FEQ64,
        .sext, .zext, .trunc => .ADDI,
        .bitcast => if (is32) .FMV_X_W else .FMV_X_D,
        .sitofp => if (is32) .FCVT_S_L else .FCVT_D_L,
        .uitofp => if (is32) .FCVT_S_LU else .FCVT_D_LU,
        .fptosi => if (is32) .FCVT_L_S else .FCVT_L_D,
        .fptoui => if (is32) .FCVT_LU_S else .FCVT_LU_D,
        .fpext => .FCVT_D_S,
        .fptrunc => .FCVT_S_D,
        .select => .ADD,
        .ptradd => .ADD,
        .load => if (ty.isFloat()) (if (is32) .FLW else .FLD) else switch (bits) {
            1, 8 => .LBU,
            16 => .LHU,
            32 => .LWU,
            else => .LD,
        },
        .store => if (ty.isFloat()) (if (is32) .FSW else .FSD) else switch (bits) {
            1, 8 => .SB,
            16 => .SH,
            32 => .SW,
            else => .SD,
        },
        .alloca => .ADDI,
        .alloca_dynamic => .SUB,
        .stack_save => .ADDI,
        .frame_address => .ADDI,
        .stack_restore => .ADDI,
        .prefetch => .ADDI,
        .global_addr => .AUIPC,
        .call => .JALR,
        .call_result, .asm_, .asm_result, .vector_op => .JALR,
        .check_bounds => .SLT,
        .br => .JAL,
        .brif => .BNE,
        .ret => .JALR,
        .unreachable_ => .EBREAK,
        else => null,
    };
    if (id) |inst_id| {
        return scheduleFrom(inst_id, inst.op);
    }
    return .{ .unit = .other, .latency = 0 };
}

pub const schedule_model = sched_mod.Model{
    .lookup = schedLookup,
    .cpu = .{
        .name = "generic",
        .overrides = &.{},
    },
};

pub const target_config = mir_target.Config{
    .int_arg_count = 8,
    .float_arg_count = 8,
    .float_overflow_uses_gpr = true,
    .gpr_pool = &gpr_pool,
    .leaf_gpr_pool = &leaf_gpr_pool,
    .fpr_pool = &fpr_pool,
    .callee_gprs = &callee_gprs,
    .callee_fprs = &callee_fprs,
    .gpr_caller_count = 4,
    .leaf_gpr_caller_count = 4,
    .fpr_caller_count = 10,
    .stack_alignment = 16,
    .frame_alignment = 8,
    .word_size = 8,
    .entry_stack_offset = 16,
    .sched_model = &schedule_model,
};

pub const lower_config = mir_lower.LowerConfig{
    .custom_conventions = true,
    .tail_calls = true,
};

pub const opt_config = mir_opt.Config{
    .immediate_bits = 12,
};
