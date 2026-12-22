const mir_target = @import("../../mir/target.zig");
const mir_lower = @import("../../mir/lower.zig");
const mir_opt = @import("../../mir/opt.zig");
const regalloc = @import("../../mir/regalloc.zig");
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

pub const target_config = mir_target.Config{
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
};

pub const lower_config = mir_lower.LowerConfig{
    .max_int_args = 8,
    .max_float_args = 8,
};

pub const opt_config = mir_opt.Config{
    .immediate_bits = 12,
};
