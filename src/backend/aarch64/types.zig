const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const verifier = @import("../../ir/verifier.zig");
const object_types = @import("../../emit/types.zig");

const Type = types.Type;

pub const HardeningOptions = object_types.HardeningOptions;
pub const CompileOptions = object_types.CompileOptions;
pub const FunctionInfo = object_types.FunctionInfo;
pub const RelocKind = object_types.RelocKind;
pub const Reloc = object_types.Reloc;
pub const GlobalInfo = object_types.GlobalInfo;
pub const TrapInfo = object_types.TrapInfo;
pub const UnwindInfo = object_types.UnwindInfo;
pub const SavedReg = object_types.SavedReg;
pub const DebugLine = object_types.DebugLine;
pub const CompiledModule = object_types.CompiledModule;

pub const Error = error{
    SecretLeak,
    LongDoubleUnsupported,
    Unsupported,
    OutputTooLarge,
    MissingSlot,
    InvalidEdgeArg,
    InvalidBlock,
    UnboundLabel,
    InvalidImmediate,
    InvalidRegister,
    UnsupportedScale,
    InvalidOperand,
    MissingStackmapSite,
} || verifier.Error || std.mem.Allocator.Error;

pub const no_slot: u32 = std.math.maxInt(u32);
pub const no_label: usize = std.math.maxInt(usize);
pub const max_frame_size: u64 = @intCast(std.math.maxInt(i32) - 16);

pub fn alignUpU64(value: u64, alignment: u64) u64 {
    return (value + alignment - 1) & ~(alignment - 1);
}

pub fn typeSupported(ty: *const Type) bool {
    return switch (ty.kind) {
        .void => true,
        .int => ty.bits == 1 or ty.bits == 8 or ty.bits == 16 or ty.bits == 32 or ty.bits == 64,
        .float => ty.bits == 32 or ty.bits == 64,
        .ptr, .ref => true,
        .vector, .bf16, .tuple, .x87 => false,
    };
}

pub fn typeSize(ty: *const Type) u64 {
    return switch (ty.kind) {
        .int => (@as(u64, ty.bits) + 7) / 8,
        .float => ty.bits / 8,
        .ptr, .ref => 8,
        else => 0,
    };
}

pub fn intWidthValid(bits: u16) bool {
    return bits == 1 or bits == 8 or bits == 16 or bits == 32 or bits == 64;
}
