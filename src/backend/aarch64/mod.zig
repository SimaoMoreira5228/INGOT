const std = @import("std");
const tail_position = @import("../../opt/passes/tail_position.zig");
const constant_time = @import("../../analysis/constant_time.zig");
const abi_args = @import("../../opt/legalize/abi_args.zig");
const branch_split = @import("../../opt/passes/branch_split.zig");
const vector_constants = @import("../../opt/passes/vector_constants.zig");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const verifier = @import("../../ir/verifier.zig");
const x87 = @import("../../opt/legalize/x87.zig");
const opt = @import("../../opt/mod.zig");
const legalize = @import("../../opt/legalize/mod.zig");
const vector_abi = @import("../../opt/legalize/vector_abi.zig");
const vector_split = @import("../../opt/legalize/vector_split.zig");
const vector_op_expand = @import("../../opt/legalize/vector_op_expand.zig");
const vector_width = @import("../../opt/legalize/vector_width.zig");
const vector_scalarize = @import("../../opt/legalize/vector_scalarize.zig");
const encode = @import("aarch64_gen");
const ct = @import("types.zig");
const mir = @import("mir/mod.zig");
const mir_codegen = mir.codegen;
const mir_config = mir.config;
const debug_info = @import("../../emit/dwarf/debug_info.zig");
const runtime_stackmap = @import("../../runtime/stackmap.zig");
const vec_unit = @import("vec_unit");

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

fn targetVecUnit() ?*const vec_unit.VecUnit {
    if (comptime encode.vecunits.len == 0) return null;
    return &encode.vecunits[0];
}

pub fn optimize(gpa: std.mem.Allocator, module: *ir.Module, options: CompileOptions) !void {
    try opt.optimizeModuleWithOptions(gpa, module, options.opt_level, .{
        .unit = targetVecUnit(),
        .unaligned_memory = true,
        .optimize_size = options.optimize_size,
    });
}

pub fn compileModule(gpa: std.mem.Allocator, module: *ir.Module, options: CompileOptions) Error!CompiledModule {
    try verifier.verifyModule(gpa, module);
    if (x87.isUsed(module)) return error.LongDoubleUnsupported;
    try constant_time.enforce(gpa, module);
    try vector_abi.lowerModule(gpa, module, .aarch64, .baseline, false);
    try abi_args.lowerModule(module, .aarch64);
    try optimize(gpa, module, options);
    if (options.opt_level > 0) try vector_constants.run(gpa, module);
    try vector_op_expand.run(gpa, module, .{}, vector_op_expand.none, vector_op_expand.none);
    try vector_split.run(gpa, module, .baseline);
    _ = try vector_scalarize.run(gpa, module, .{ .sse = false });
    if (options.opt_level >= 2) try branch_split.run(gpa, module);
    _ = try legalize.legalizeModule(gpa, module, .{
        .legal_widths = mir_config.lower_config.int_widths,
        .arch = .aarch64,
        .homogeneous_float_results = mir_config.lower_config.max_float_results,
    });
    if (options.opt_level >= 2 and options.hardening.runtime != .windows and !options.hardening.keep_frame_pointer) try tail_position.markSiblingCalls(module);
    try verifier.verifyModule(gpa, module);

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

    var stackmap_sites: std.ArrayList(runtime_stackmap.Site) = .empty;
    defer stackmap_sites.deinit(gpa);

    var debug_lines: std.ArrayList(ct.DebugLine) = .empty;
    defer debug_lines.deinit(gpa);
    var debug_locations: []debug_info.DebugFunctionLocations = &.{};
    if (options.debug_info) {
        debug_locations = try gpa.alloc(debug_info.DebugFunctionLocations, module.functions.items.len);
        for (debug_locations) |*entry| entry.* = .{};
    }
    defer if (debug_locations.len > 0) debug_info.freeFunctionLocations(gpa, debug_locations);

    for (module.functions.items, 0..) |func, func_index| {
        _ = arena_state.reset(.free_all);
        const recorder = debug_info.Recorder{
            .gpa = gpa,
            .lines = if (options.debug_info) &debug_lines else null,
            .locations = if (options.debug_info) &debug_locations[func_index] else null,
        };
        // NOTE: an entry with no code keeps the list in step with the module's functions.
        if (func.linkage == .available) {
            const offset = std.math.cast(u32, enc.len()) orelse return error.OutputTooLarge;
            try functions.append(gpa, .{ .name = func.name, .linkage = .available, .offset = offset, .size = 0 });
            continue;
        }
        const info = try compileFunction(
            gpa,
            arena,
            func,
            &enc,
            &relocs,
            &traps,
            &stackmap_sites,
            recorder,
            options.opt_level,
            options.hardening,
            options.pic,
        );
        if (options.debug_info) try debug_info.ownFunctionLocations(gpa, &debug_locations[func_index]);
        var linked = info;
        linked.linkage = func.linkage;
        linked.visibility = func.visibility;
        try functions.append(gpa, linked);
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
    const line_slice: []ct.DebugLine = if (options.debug_info and debug_lines.items.len > 0)
        try debug_lines.toOwnedSlice(gpa)
    else
        &.{};
    errdefer if (line_slice.len > 0) gpa.free(line_slice);
    const source_files: []const []const u8 = if (options.debug_info)
        try debug_info.copySourceFiles(gpa, module)
    else
        &.{};
    errdefer debug_info.freeSourceFiles(gpa, source_files);
    const debug_data: debug_info.DebugInfo = if (options.debug_info)
        try debug_info.collect(gpa, module, func_slice, line_slice, debug_locations)
    else
        .{};
    errdefer debug_info.freeDebug(gpa, &debug_data);
    const stackmap_bytes: []u8 = if (stackmap_sites.items.len == 0)
        &.{}
    else
        try runtime_stackmap.encode(gpa, stackmap_sites.items);
    errdefer if (stackmap_bytes.len > 0) gpa.free(stackmap_bytes);

    return .{
        .text = text,
        .functions = func_slice,
        .relocs = reloc_slice,
        .data = data_slice,
        .globals = global_slice,
        .traps = trap_slice,
        .debug_lines = line_slice,
        .source_files = source_files,
        .debug = debug_data,
        .stackmaps = stackmap_bytes,
    };
}

fn compileGlobals(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    data: *std.ArrayList(u8),
    globals: *std.ArrayList(GlobalInfo),
) Error!void {
    for (module.globals.items) |global| {
        if (global.is_extern) {
            if (global.linkage == .weak) {
                try globals.append(gpa, .{
                    .name = global.name,
                    .linkage = global.linkage,
                    .visibility = global.visibility,
                    .is_extern = true,
                    .thread_local = global.thread_local,
                    .offset = 0,
                    .size = 0,
                    .alignment = global.alignment,
                });
            }
            continue;
        }
        if (global.ty.isVoid()) return error.Unsupported;
        const is_vector = global.ty.isVector();
        if (is_vector) {
            if (global.ty.scalable) return error.Unsupported;
        } else if (!global.ty.isInt() and !typeSupported(global.ty)) {
            return error.Unsupported;
        }
        const size: u64 = if (is_vector)
            global.ty.sizeBytes()
        else if (global.ty.isInt())
            global.ty.storageSizeBytes()
        else
            typeSize(global.ty);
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
            .linkage = global.linkage,
            .visibility = global.visibility,
            .section = global.section,
            .is_const = global.is_const,
            .is_extern = false,
            .thread_local = global.thread_local,
            .relocs = global.relocs,
            .offset = @intCast(offset),
            .size = @intCast(size),
            .alignment = alignment,
        });
    }
}

fn compileFunction(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    func: *const Function,
    enc: *encode.Encoder,
    relocs: *std.ArrayList(Reloc),
    traps: *std.ArrayList(TrapInfo),
    stackmap_sites: *std.ArrayList(runtime_stackmap.Site),
    recorder: debug_info.Recorder,
    opt_level: u8,
    hardening: ct.HardeningOptions,
    pic: bool,
) Error!FunctionInfo {
    if (!mir_codegen.supports(func)) return error.Unsupported;
    return mir_codegen.compileFunction(
        gpa,
        arena,
        func,
        enc,
        relocs,
        traps,
        stackmap_sites,
        recorder,
        opt_level,
        &mir_config.target_config,
        hardening,
        pic,
    );
}
