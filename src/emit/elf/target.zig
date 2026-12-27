const std = @import("std");
const object_types = @import("../types.zig");

const Arch = object_types.Arch;

const r_x86_64_64: u32 = 1;
const r_x86_64_pc32: u32 = 2;
const r_x86_64_plt32: u32 = 4;
const r_x86_64_32: u32 = 10;
const r_aarch64_abs64: u32 = 257;
const r_aarch64_abs32: u32 = 258;
const r_aarch64_prel32: u32 = 261;
const r_aarch64_adr_prel_pg_hi21: u32 = 275;
const r_aarch64_add_abs_lo12_nc: u32 = 277;
const r_aarch64_jump26: u32 = 282;
const r_aarch64_call26: u32 = 283;
const r_riscv_32: u32 = 1;
const r_riscv_64: u32 = 2;
const r_riscv_branch: u32 = 16;
const r_riscv_jal: u32 = 17;
const r_riscv_call_plt: u32 = 19;
const r_riscv_pcrel_hi20: u32 = 23;
const r_riscv_pcrel_lo12_i: u32 = 24;
const r_riscv_32_pcrel: u32 = 57;
const em_x86_64: u16 = 62;
const em_aarch64: u16 = 183;
const em_riscv: u16 = 243;
const ef_riscv_float_abi_double: u32 = 0x4;

pub fn flagsFor(arch: Arch) u32 {
    return switch (arch) {
        .x86_64 => 0,
        .aarch64 => 0,
        .riscv64 => ef_riscv_float_abi_double,
    };
}

pub fn relocType(arch: Arch, kind: object_types.RelocKind) error{RelocationArchMismatch}!u32 {
    return switch (arch) {
        .x86_64 => switch (kind) {
            .call32, .jump32 => r_x86_64_plt32,
            .pc32 => r_x86_64_pc32,
            .x86_gottpoff => 22,
            .x86_gotpcrel => 42,
            .x86_tlsdesc => 34,
            .x86_tlsdesc_call => 35,
            else => error.RelocationArchMismatch,
        },
        .aarch64 => switch (kind) {
            .call26 => r_aarch64_call26,
            .jump26 => r_aarch64_jump26,
            .adr_prel_pg_hi21 => r_aarch64_adr_prel_pg_hi21,
            .add_abs_lo12_nc => r_aarch64_add_abs_lo12_nc,
            .aarch64_tlsie_page21 => 541,
            .aarch64_tlsie_lo12 => 542,
            .aarch64_got_page => 311,
            .aarch64_got_lo12 => 312,
            .aarch64_tlsdesc_page => 562,
            .aarch64_tlsdesc_load => 563,
            .aarch64_tlsdesc_add => 564,
            .aarch64_tlsdesc_call => 569,
            else => error.RelocationArchMismatch,
        },
        .riscv64 => switch (kind) {
            .riscv_64 => r_riscv_64,
            .riscv_branch => r_riscv_branch,
            .riscv_jal => r_riscv_jal,
            .riscv_call_plt => r_riscv_call_plt,
            .riscv_pcrel_hi20 => r_riscv_pcrel_hi20,
            .riscv_pcrel_lo12_i => r_riscv_pcrel_lo12_i,
            .riscv_tls_got_hi20 => 21,
            .riscv_got_hi20 => 20,
            else => error.RelocationArchMismatch,
        },
    };
}

pub fn addressRelocType(arch: Arch) u32 {
    return switch (arch) {
        .x86_64 => r_x86_64_64,
        .aarch64 => r_aarch64_abs64,
        .riscv64 => r_riscv_64,
    };
}

pub fn abs32RelocType(arch: Arch) u32 {
    return switch (arch) {
        .x86_64 => r_x86_64_32,
        .aarch64 => r_aarch64_abs32,
        .riscv64 => r_riscv_32,
    };
}

pub fn abs64RelocType(arch: Arch) u32 {
    return switch (arch) {
        .x86_64 => 1,
        .aarch64 => 257,
        .riscv64 => 2,
    };
}

pub fn ehFrameRelocType(arch: Arch) u32 {
    return switch (arch) {
        .x86_64 => r_x86_64_pc32,
        .aarch64 => r_aarch64_prel32,
        .riscv64 => r_riscv_32_pcrel,
    };
}

pub fn machineFor(arch: Arch) u16 {
    return switch (arch) {
        .x86_64 => em_x86_64,
        .aarch64 => em_aarch64,
        .riscv64 => em_riscv,
    };
}
