const mir_target = @import("../../mir/target.zig");
const mir_lower = @import("../../mir/lower.zig");
const mir_opt = @import("../../mir/opt.zig");
const regalloc = @import("../../mir/regalloc.zig");
const encode = @import("aarch64_gen");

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

pub const target_config = mir_target.Config{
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
};

pub const lower_config = mir_lower.LowerConfig{
    .max_int_args = 8,
    .max_float_args = 8,
};

pub const opt_config = mir_opt.Config{
    .immediate_bits = 32,
};
