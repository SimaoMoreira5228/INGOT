const mir_target = @import("../../../mir/target.zig");
const mir_lower = @import("../../../mir/lower/mod.zig");
const mir_opt = @import("../../../mir/opt/mod.zig");
const regalloc = @import("../../../regalloc/mod.zig");
const mir = @import("../../../mir/mod.zig");
const sched_mod = @import("../../../sched/model.zig");
const encode = @import("aarch64_gen");
const vector_gate = @import("../../../mir/vector_gate.zig");

const R = encode.Regs;

pub const gpr_pool = [_]u8{
    R.x10,
    R.x9,
    R.x11,
    R.x12,
    R.x13,
    R.x14,
    R.x15,
    R.x19,
    R.x20,
    R.x21,
    R.x22,
    R.x23,
    R.x24,
    R.x25,
    R.x26,
    R.x27,
    R.x28,
};

pub const leaf_gpr_pool = gpr_pool;

pub const fpr_pool = [_]u8{
    16,
    17,
    18,
    19,
    20,
    21,
    22,
    23,
    24,
    25,
    26,
    27,
    28,
    29,
    30,
    31,
    8,
    9,
    10,
    11,
    12,
    13,
    14,
    15,
};

pub const callee_gprs = [_]u8{
    R.x19,
    R.x20,
    R.x21,
    R.x22,
    R.x23,
    R.x24,
    R.x25,
    R.x26,
    R.x27,
    R.x28,
};

pub const callee_fprs = [_]u8{ 8, 9, 10, 11, 12, 13, 14, 15 };

pub fn regFromId(id: u8) error{InvalidRegister}!encode.Reg {
    if (id > R.x30) return error.InvalidRegister;
    return @intCast(id);
}

pub fn fprFromId(id: u8) error{InvalidRegister}!encode.FReg {
    if (id > 31) return error.InvalidRegister;
    return @intCast(id);
}

pub fn dwarfReg(location: regalloc.Location) ?u16 {
    return switch (location) {
        .gpr => |id| if (id <= 31) @as(u16, id) else null,
        .fpr => |id| if (id <= 31) 64 + @as(u16, id) else null,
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
        .add => if (is32) .ADD32rr else .ADD64rr,
        .sub => if (is32) .SUB32rr else .SUB64rr,
        .mul => if (is32) .MUL32rr else .MUL64rr,
        .and_ => if (is32) .AND32rr else .AND64rr,
        .or_ => if (is32) .ORR32rr else .ORR64rr,
        .xor => if (is32) .EOR32rr else .EOR64rr,
        .shl => if (is32) .LSL32rr else .LSL64rr,
        .lshr => if (is32) .LSR32rr else .LSR64rr,
        .ashr => if (is32) .ASR32rr else .ASR64rr,
        else => .ADD64rr,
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
        .mov, .freeze => if (ty.isFloat()) .FMOVDGpr else .ADD64rr,
        .const_int, .const_null, .const_float => .MOVZ64,
        .add, .sub, .mul, .and_, .or_, .xor, .shl, .lshr, .ashr => intBinaryId(inst.op, is32),
        .rotl => if (is32) .EXTR32rr else .EXTR64rr,
        .popcount => if (is32) .ADD32rr else .ADD64rr,
        .ctz, .clz => if (is32) .CLZW else .CLZX,
        .byteswap => switch (bits) {
            16 => .REV16W,
            32 => .REV32W,
            else => .REV64X,
        },
        .udiv, .urem, .udiv_safe, .urem_safe => if (is32) .UDIV32rr else .UDIV64rr,
        .sdiv, .srem, .sdiv_safe, .srem_safe => if (is32) .SDIV32rr else .SDIV64rr,
        .fadd => if (is32) .FADD32rr else .FADD64rr,
        .fsub => if (is32) .FSUB32rr else .FSUB64rr,
        .fmul => if (is32) .FMUL32rr else .FMUL64rr,
        .fdiv => if (is32) .FDIV32rr else .FDIV64rr,
        .fneg => if (is32) .FNEG32 else .FNEG64,
        .fabs => if (is32) .FABS32 else .FABS64,
        .icmp => if (is32) .CMP32rr else .CMP64rr,
        .fcmp => if (is32) .FCMP32 else .FCMP64,
        .sext => .SBFM64,
        .zext, .trunc => .UBFM32,
        .bitcast => .FMOVDGpr,
        .sitofp => if (is32) .SCVTF32 else .SCVTF64,
        .uitofp => if (is32) .UCVTF32 else .UCVTF64,
        .fptosi => .FCVTZSD,
        .fptoui => .FCVTZUD,
        .fpext => .FCVTS2D,
        .fptrunc => .FCVTD2S,
        .select => if (is32) .CSEL32rr else .CSEL64rr,
        .ptradd => .ADD64rr,
        .load => if (ty.isFloat()) (if (is32) .LDRSrt else .LDRDrt) else switch (bits) {
            1, 8 => .LDR8rt,
            16 => .LDR16rt,
            32 => .LDR32rt,
            else => .LDR64rt,
        },
        .store => if (ty.isFloat()) (if (is32) .STRSrt else .STRDrt) else switch (bits) {
            1, 8 => .STR8rt,
            16 => .STR16rt,
            32 => .STR32rt,
            else => .STR64rt,
        },
        .alloca => .ADD64ri,
        .alloca_dynamic => .SUB64rr,
        .stack_save => .ADD64ri,
        .frame_address => .ADD64ri,
        .stack_restore => .ADD64ri,
        .prefetch => .PRFM_PLDL1KEEP,
        .global_addr => .ADRP,
        .call => .BL,
        .call_result, .asm_, .asm_result, .vector_op => .BL,
        .check_bounds => .CMP64rr,
        .br => .B,
        .brif => .BCC,
        .ret => .RET,
        .unreachable_ => .BRK,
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
    .gpr_pool = &gpr_pool,
    .leaf_gpr_pool = &leaf_gpr_pool,
    .fpr_pool = &fpr_pool,
    .callee_gprs = &callee_gprs,
    .callee_fprs = &callee_fprs,
    .gpr_caller_count = 7,
    .leaf_gpr_caller_count = 7,
    .fpr_caller_count = 16,
    .stack_alignment = 16,
    .frame_alignment = 8,
    .word_size = 8,
    .entry_stack_offset = 0,
    .sched_model = &schedule_model,
};

pub const lower_config = mir_lower.LowerConfig{
    .vector_gate = vector_gate.Gate(encode, "neon").lowerGate(),
    .max_float_results = 4,
    .tail_calls = true,
    .custom_conventions = true,
};

pub const opt_config = mir_opt.Config{
    .immediate_bits = 32,
};
