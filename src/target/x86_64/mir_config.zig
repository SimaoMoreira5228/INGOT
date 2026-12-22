const mir_target = @import("../../mir/target.zig");
const mir_lower = @import("../../mir/lower.zig");
const mir_opt = @import("../../mir/opt.zig");
const encode = @import("x86_64_gen");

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

pub const fpr_pool = [_]u8{ 8, 9, 10, 11, 12, 13, 14, 15 };

pub const callee_gprs = [_]u8{
    @backingInt(encode.Reg.rbx),
    @backingInt(encode.Reg.rbp),
    @backingInt(encode.Reg.r12),
    @backingInt(encode.Reg.r13),
    @backingInt(encode.Reg.r14),
    @backingInt(encode.Reg.r15),
};

pub fn regFromId(id: u8) error{InvalidRegister}!encode.Reg {
    if (id > @backingInt(encode.Reg.r15)) return error.InvalidRegister;
    return @fromBackingInt(@intCast(id));
}

pub const target_config = mir_target.Config{
    .gpr_pool = &gpr_pool,
    .leaf_gpr_pool = &leaf_gpr_pool,
    .fpr_pool = &fpr_pool,
    .callee_gprs = &callee_gprs,
    .gpr_caller_count = 2,
    .leaf_gpr_caller_count = 6,
    .fpr_caller_count = 8,
    .stack_alignment = 16,
    .frame_alignment = 8,
    .word_size = 8,
    .entry_stack_offset = 8,
};

pub const lower_config = mir_lower.LowerConfig{
    .max_int_args = 6,
    .max_float_args = 8,
};

pub const opt_config = mir_opt.Config{
    .immediate_bits = 32,
};
