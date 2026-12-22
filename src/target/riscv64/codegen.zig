const std = @import("std");
const ir = @import("../../ir/ir.zig");
const verifier = @import("../../ir/verifier.zig");
const opt = @import("../../opt/optimize.zig");
const encode = @import("riscv64_gen");
const ct = @import("codegen_types.zig");
const mir_codegen = @import("mir_codegen.zig");

const Function = ir.Function;
const alignUpU64 = ct.alignUpU64;
const typeSupported = ct.typeSupported;
const typeSize = ct.typeSize;

pub const CompileOptions = ct.CompileOptions;
pub const FunctionInfo = ct.FunctionInfo;
pub const RelocKind = ct.RelocKind;
pub const Reloc = ct.Reloc;
pub const GlobalInfo = ct.GlobalInfo;
pub const TrapInfo = ct.TrapInfo;
pub const CompiledModule = ct.CompiledModule;
pub const Error = ct.Error;

pub fn compileModule(gpa: std.mem.Allocator, module: *ir.Module, options: CompileOptions) Error!CompiledModule {
    try verifier.verifyModule(gpa, module);
    if (options.opt_level > 0) {
        try opt.optimizeModule(gpa, module, options.opt_level);
        try verifier.verifyModule(gpa, module);
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var enc = encode.Encoder.init(gpa);
    errdefer enc.deinit();

    var functions: std.ArrayList(FunctionInfo) = .empty;
    errdefer functions.deinit(gpa);

    var relocs: std.ArrayList(Reloc) = .empty;
    errdefer relocs.deinit(gpa);

    var traps: std.ArrayList(TrapInfo) = .empty;
    errdefer traps.deinit(gpa);

    for (module.functions.items) |func| {
        if (!mir_codegen.supports(func)) return error.Unsupported;
        const info = try mir_codegen.compileFunction(gpa, arena, func, &enc, &relocs, &traps);
        try functions.append(gpa, info);
    }

    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(gpa);
    var globals: std.ArrayList(GlobalInfo) = .empty;
    errdefer globals.deinit(gpa);
    try compileGlobals(gpa, module, &data, &globals);

    const text = try enc.code.toOwnedSlice(gpa);
    errdefer gpa.free(text);
    const func_slice = try functions.toOwnedSlice(gpa);
    errdefer gpa.free(func_slice);
    const reloc_slice = try relocs.toOwnedSlice(gpa);
    errdefer gpa.free(reloc_slice);
    const trap_slice = try traps.toOwnedSlice(gpa);
    errdefer gpa.free(trap_slice);
    const data_slice = try data.toOwnedSlice(gpa);
    errdefer gpa.free(data_slice);
    const global_slice = try globals.toOwnedSlice(gpa);
    errdefer gpa.free(global_slice);

    return .{
        .text = text,
        .functions = func_slice,
        .relocs = reloc_slice,
        .data = data_slice,
        .globals = global_slice,
        .traps = trap_slice,
    };
}

fn compileGlobals(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    data: *std.ArrayList(u8),
    globals: *std.ArrayList(GlobalInfo),
) Error!void {
    for (module.globals.items) |global| {
        if (global.is_extern) continue;
        if (global.ty.isVoid()) return error.Unsupported;
        if (!typeSupported(global.ty)) return error.Unsupported;
        const size: u64 = typeSize(global.ty);
        if (size == 0) return error.Unsupported;
        const alignment = global.alignment;
        if (alignment == 0 or !std.math.isPowerOfTwo(alignment) or alignment > 4096) return error.Unsupported;

        const offset = alignUpU64(data.items.len, alignment);
        if (offset > std.math.maxInt(u32) or size > std.math.maxInt(u32)) return error.OutputTooLarge;
        const new_len = std.math.add(usize, @intCast(offset), @intCast(size)) catch return error.OutputTooLarge;
        const old_len = data.items.len;
        try data.resize(gpa, new_len);
        @memset(data.items[old_len..new_len], 0);
        if (global.init) |init| {
            const count = @min(@as(usize, @intCast(size)), init.len);
            @memcpy(data.items[@intCast(offset)..][0..count], init[0..count]);
        }
        try globals.append(gpa, .{
            .name = global.name,
            .offset = @intCast(offset),
            .size = @intCast(size),
            .alignment = alignment,
        });
    }
}

pub fn compileFunction(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    func: *Function,
    enc: *encode.Encoder,
    relocs: *std.ArrayList(Reloc),
    traps: *std.ArrayList(TrapInfo),
) Error!FunctionInfo {
    if (!mir_codegen.supports(func)) return error.Unsupported;
    return mir_codegen.compileFunction(gpa, arena, func, enc, relocs, traps);
}
