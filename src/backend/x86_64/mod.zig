const std = @import("std");
const constant_time = @import("../../analysis/constant_time.zig");
const abi_args = @import("../../opt/legalize/abi_args.zig");
const windows_convention = @import("../../opt/legalize/windows_convention.zig");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const verifier = @import("../../ir/verifier.zig");
const opt = @import("../../opt/mod.zig");
const legalize = @import("../../opt/legalize/mod.zig");
const encode = @import("x86_64_gen");
const abi = @import("abi.zig");
const ct = @import("types.zig");
const legacy = @import("legacy/mod.zig");
const mir = @import("mir/mod.zig");
const fn_compile = legacy.fn_compile;
const mir_codegen = mir.codegen;
const mir_config = mir.config;
const unwind_mod = @import("unwind.zig");
const mir_debug = @import("../../mir/debug.zig");
const debug_info = @import("../../emit/dwarf/debug_info.zig");
const runtime_stackmap = @import("../../runtime/stackmap.zig");
const vec_unit = @import("vec_unit");

const Type = types.Type;
const Function = ir.Function;
const no_slot = ct.no_slot;
const no_label = ct.no_label;
const alignUpU64 = ct.alignUpU64;
const typeSupported = ct.typeSupported;
const typeSize = ct.typeSize;
const FnCompiler = fn_compile.FnCompiler;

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

pub fn compileModule(gpa: std.mem.Allocator, module: *ir.Module, options: CompileOptions) Error!CompiledModule {
    try verifier.verifyModule(gpa, module);
    try constant_time.enforce(gpa, module);
    const windows = options.hardening.runtime == .windows;
    if (module.lowered_for_windows) |previous| {
        if (previous != windows) return error.Unsupported;
    }
    module.lowered_for_windows = windows;
    if (windows) try windows_convention.useWindowsConvention(module);
    try abi_args.lowerModule(module, .x86_64);
    if (options.opt_level > 0) {
        try opt.optimizeModuleWithVecUnit(gpa, module, options.opt_level, targetVecUnit());
    }
    _ = try legalize.legalizeModule(gpa, module, .{
        .legal_widths = mir_config.lower_config.int_widths,
        .arch = .x86_64,
        .homogeneous_float_results = mir_config.lower_config.max_float_results,
    });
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
        debug_locations = try arena.alloc(debug_info.DebugFunctionLocations, module.functions.items.len);
        for (debug_locations) |*entry| entry.* = .{};
    }

    for (module.functions.items, 0..) |func, func_index| {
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
        try debug_info.collect(gpa, module, func_slice, debug_locations)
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
        if (global.is_extern) continue;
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
    func: *Function,
    enc: *encode.Encoder,
    relocs: *std.ArrayList(Reloc),
    traps: *std.ArrayList(TrapInfo),
    stackmap_sites: *std.ArrayList(runtime_stackmap.Site),
    recorder: debug_info.Recorder,
    opt_level: u8,
    hardening: ct.HardeningOptions,
    pic: bool,
) Error!FunctionInfo {
    if (mir_codegen.supports(func)) {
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
    // NOTE: the legacy emitter addresses every symbol directly.
    if (pic or abi_args.needsMirBackend(func)) return error.Unsupported;

    var custom: ?abi.Convention = null;
    switch (func.cc) {
        .c => {},
        .custom => custom = try abi.resolve(arena, func.module, func.cc),
        else => return error.Unsupported,
    }
    if (!typeSupported(func.ret_type)) return error.Unsupported;

    if (custom) |conv| {
        const loc = try conv.returnLocation(func.ret_type);
        switch (loc) {
            .gpr => |reg| if (conv.isPreservedGpr(reg)) return error.Unsupported,
            else => {},
        }

        var int_params: usize = 0;
        var float_params: usize = 0;
        for (func.params.items) |param| {
            if (!typeSupported(param.ty) or param.ty.isVoid()) return error.Unsupported;
            switch (param.ty.kind) {
                .float => {
                    if (param.ty.bits != 32 and param.ty.bits != 64) return error.Unsupported;
                    float_params += 1;
                    if (float_params > conv.fp_args.len) return error.Unsupported;
                },
                .int, .ptr, .ref => {
                    int_params += 1;
                    if (int_params > conv.args.len) return error.Unsupported;
                },
                else => return error.Unsupported,
            }
        }
    } else {
        var int_params: usize = 0;
        var float_params: usize = 0;
        for (func.params.items) |param| {
            if (!typeSupported(param.ty) or param.ty.isVoid()) return error.Unsupported;
            switch (param.ty.kind) {
                .float => {
                    float_params += 1;
                    if (float_params > 8) return error.Unsupported;
                },
                .int, .ptr, .ref => {
                    int_params += 1;
                    if (int_params > 6) return error.Unsupported;
                },
                else => return error.Unsupported,
            }
        }
    }

    var preserved: []abi.Preserved = &.{};
    if (custom) |conv| {
        preserved = conv.preserved;
    } else if (funcHasCustomCall(func)) {
        preserved = try cPreserved(arena);
    }

    try encode.padTo(enc, 16);
    const start = enc.len();
    if (start > std.math.maxInt(u32)) return error.OutputTooLarge;

    const slots = try arena.alloc(u32, func.next_value_id);
    @memset(slots, no_slot);
    const alloca_offsets = try arena.alloc(u32, func.next_value_id);
    @memset(alloca_offsets, no_slot);
    const block_labels = try arena.alloc(u32, func.next_block_id);
    @memset(block_labels, no_slot);

    var max_params: usize = 0;
    for (func.blocks.items) |block| {
        max_params = @max(max_params, block.params.items.len);
    }
    const temp_slots = try arena.alloc(u32, max_params);

    var labels: std.ArrayList(usize) = .empty;
    for (func.blocks.items) |block| {
        if (block.id >= block_labels.len) return error.InvalidBlock;
        const label_id: u32 = @intCast(labels.items.len);
        block_labels[block.id] = label_id;
        try labels.append(arena, no_label);
    }

    var self = FnCompiler{
        .gpa = gpa,
        .arena = arena,
        .func = func,
        .enc = enc,
        .relocs = relocs,
        .traps = traps,
        .slots = slots,
        .alloca_offsets = alloca_offsets,
        .temp_slots = temp_slots,
        .labels = labels,
        .fixups = .empty,
        .block_labels = block_labels,
        .frame_size = 0,
        .custom = custom,
        .preserved = preserved,
        .preserve_slots = &.{},
        .recorder = recorder,
        .hardening = hardening,
    };

    const frame = try self.layout();
    try self.emitPrologue(frame);
    const prologue_end = enc.len() - start;
    try self.emitBlocks();
    try self.resolveFixups();

    const end = enc.len();
    const size = end - start;
    if (size > std.math.maxInt(u32)) return error.OutputTooLarge;
    const unwind = try unwind_mod.buildFallbackUnwind(self.preserved, self.preserve_slots, frame, prologue_end);
    if (recorder.locations) |locations| {
        const stack_align: u32 = if (self.custom) |conv| @max(@as(u32, 16), conv.stack_align) else 16;
        if (stack_align <= 16) {
            locations.* = .{ .values = try mir_debug.collectSlotLocations(arena, func, self.slots, 16) };
        }
    }

    return .{
        .name = func.name,
        .offset = @intCast(start),
        .size = @intCast(size),
        .unwind = unwind,
    };
}

fn funcHasCustomCall(func: *Function) bool {
    for (func.values.items) |v| {
        if (v.op != .call) continue;
        const info = switch (v.extra) {
            .call => |c| c,
            else => continue,
        };
        switch (info.cc) {
            .custom => return true,
            else => {},
        }
    }
    return false;
}

fn cPreserved(arena: std.mem.Allocator) ![]abi.Preserved {
    const list = try arena.alloc(abi.Preserved, 5);
    list[0] = .{ .gpr = .rbx };
    list[1] = .{ .gpr = .r12 };
    list[2] = .{ .gpr = .r13 };
    list[3] = .{ .gpr = .r14 };
    list[4] = .{ .gpr = .r15 };
    return list;
}
