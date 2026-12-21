const std = @import("std");
const ir = @import("../../ir/ir.zig");
const types = @import("../../ir/types.zig");
const verifier = @import("../../ir/verifier.zig");

const Type = types.Type;

pub const CompileOptions = struct {
    opt_level: u8 = 0,
    debug_info: bool = false,
};

pub const FunctionInfo = struct {
    name: []const u8,
    offset: u32,
    size: u32,
};

pub const RelocKind = enum {
    call32,
    jump32,
    pc32,
};

pub const Reloc = struct {
    offset: u32,
    symbol: []const u8,
    kind: RelocKind,
    addend: i64 = -4,
};

pub const GlobalInfo = struct {
    name: []const u8,
    offset: u32,
    size: u32,
    alignment: u32,
};

pub const CompiledModule = struct {
    text: []u8,
    functions: []FunctionInfo,
    relocs: []Reloc,
    data: []u8,
    globals: []GlobalInfo,
};

pub const Error = error{
    Unsupported,
    OutputTooLarge,
    MissingSlot,
    InvalidEdgeArg,
    InvalidBlock,
    UnboundLabel,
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
        .vector, .bf16, .tuple => false,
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
