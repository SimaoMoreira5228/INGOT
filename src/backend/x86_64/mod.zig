const std = @import("std");
const tail_position = @import("../../opt/passes/tail_position.zig");
pub const inline_asm = @import("mir/inline_asm.zig");
const constant_time = @import("../../analysis/constant_time.zig");
const abi_args = @import("../../opt/legalize/abi_args.zig");
const branch_split = @import("../../opt/passes/branch_split.zig");
const vector_constants = @import("../../opt/passes/vector_constants.zig");
const windows_convention = @import("../../opt/legalize/windows_convention.zig");
const x87 = @import("../../opt/legalize/x87.zig");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const verifier = @import("../../ir/verifier.zig");
const opt = @import("../../opt/mod.zig");
const vector_scalarize = @import("../../opt/legalize/vector_scalarize.zig");
const legalize = @import("../../opt/legalize/mod.zig");
const vector_abi = @import("../../opt/legalize/vector_abi.zig");
const vector_split = @import("../../opt/legalize/vector_split.zig");
const vector_op_expand = @import("../../opt/legalize/vector_op_expand.zig");
const vector_op = @import("mir/vector_op.zig");
const vector_width = @import("../../opt/legalize/vector_width.zig");
const encode = @import("x86_64_gen");
const ct = @import("types.zig");
const mir = @import("mir/mod.zig");
const mir_codegen = mir.codegen;
const mir_config = mir.config;
const debug_info = @import("../../emit/dwarf/debug_info.zig");
const runtime_stackmap = @import("../../runtime/stackmap.zig");
const fragments_mod = @import("../../emit/fragments.zig");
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

pub const FunctionCompileOptions = struct {
    fragments: ?*fragments_mod.Cache = null,
    workers: usize = 1,
    blocked_functions: []const bool = &.{},
    budget: ?*opt.budget.Budget = null,
    ledger: ?*opt.budget.Ledger = null,
};

fn targetVecUnit(features: @FieldType(CompileOptions, "features")) ?*const vec_unit.VecUnit {
    return encode.findVecUnit(if (features.avx2) "avx2" else "sse");
}

// NOTE: the target-aware passes on the IR, which code generation runs before it lowers anything further.
pub fn optimize(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    options: CompileOptions,
    budget: ?*opt.budget.Budget,
    ledger: ?*opt.budget.Ledger,
) !void {
    try opt.optimizeModuleWithOptions(gpa, module, options.opt_level, .{
        .unit = targetVecUnit(options.features),
        .avx2_unit = targetVecUnit(.{ .avx2 = true }),
        .features = options.features,
        .unaligned_memory = true,
        .optimize_size = options.optimize_size,
        .remarks = if (options.report) |report| &report.recorder else null,
        .budget = budget,
        .ledger = ledger,
    });
}

pub fn compileModule(gpa: std.mem.Allocator, module: *ir.Module, options: CompileOptions) Error!CompiledModule {
    return compileModuleWithFragments(gpa, module, options, null);
}

pub fn compileModuleWithFragments(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    options: CompileOptions,
    fragment_cache: ?*fragments_mod.Cache,
) Error!CompiledModule {
    return compileModuleWithFunctionOptions(gpa, module, options, .{ .fragments = fragment_cache });
}

pub fn compileModuleWithFunctionOptions(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    options: CompileOptions,
    function_options: FunctionCompileOptions,
) Error!CompiledModule {
    if (!options.features.availableOn(.x86_64)) return error.UnsupportedTargetFeature;
    const fragment_cache = if (options.report == null) function_options.fragments else null;
    try verifier.verifyModule(gpa, module);
    try constant_time.enforce(gpa, module);
    const windows = options.hardening.runtime == .windows;
    const width: vector_width.Width = if (options.features.avx2) .avx2 else .baseline;
    // NOTE: Windows x64 passes a 256-bit vector in memory, as a build without the registers does.
    try vector_abi.lowerModule(gpa, module, .x86_64, if (windows) .baseline else width, !windows);
    // TODO: Windows passes `long double` by reference, which is not lowered.
    if (windows and x87.isUsed(module)) return error.LongDoubleUnsupported;
    if (module.lowered_for_windows) |previous| {
        if (previous != windows) return error.Unsupported;
    }
    module.lowered_for_windows = windows;
    if (windows) try windows_convention.useWindowsConvention(module);
    try abi_args.lowerModule(module, .x86_64);
    try optimize(gpa, module, options, function_options.budget, function_options.ledger);
    try x87.lowerCasts(gpa, module);
    if (options.opt_level > 0) try vector_constants.run(gpa, module);
    try vector_op_expand.run(gpa, module, options.features, vector_op.nativeSse, vector_op.nativeAvx2);
    try vector_split.run(gpa, module, width);
    _ = try vector_scalarize.run(gpa, module, .{ .max_bits = width.bits });
    if (options.opt_level >= 2) try branch_split.run(gpa, module);
    _ = try legalize.legalizeModule(gpa, module, .{
        .legal_widths = mir_config.lower_config.int_widths,
        .arch = .x86_64,
        .homogeneous_float_results = mir_config.lower_config.max_float_results,
    });
    if (options.opt_level >= 2 and !windows and !options.hardening.keep_frame_pointer) try tail_position.markSiblingCalls(module);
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

    const use_fragments = fragment_cache != null and !options.debug_info;
    var key_builder: fragments_mod.KeyBuilder = undefined;
    var key_builder_ready = false;
    if (use_fragments) {
        try key_builder.init(gpa, module, options);
        key_builder_ready = true;
    }
    defer if (key_builder_ready) key_builder.deinit();
    var fragment_arena: ?*std.heap.ArenaAllocator = null;
    errdefer if (fragment_arena) |holder| {
        holder.deinit();
        gpa.destroy(holder);
    };

    if (function_options.workers > 1 and !options.debug_info and options.report == null and module.functions.items.len > 1) {
        try compileFunctionsParallel(
            gpa,
            module,
            options,
            function_options,
            &enc,
            &functions,
            &relocs,
            &traps,
            &stackmap_sites,
            &fragment_arena,
            if (key_builder_ready) &key_builder else null,
        );
    } else {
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
            var fragment_key: ?fragments_mod.Key = null;
            if (key_builder_ready) {
                const key = try key_builder.compute(func);
                fragment_key = key;
                if (!functionBlocked(function_options.blocked_functions, func_index)) {
                    if (try fragment_cache.?.get(arena, key)) |fragment| {
                        if (fragment_arena == null) {
                            const holder = try gpa.create(std.heap.ArenaAllocator);
                            holder.* = std.heap.ArenaAllocator.init(gpa);
                            fragment_arena = holder;
                        }
                        const info = try appendFragment(
                            gpa,
                            fragment_arena.?.allocator(),
                            &enc,
                            &relocs,
                            &traps,
                            &stackmap_sites,
                            options.optimize_size,
                            func,
                            &fragment,
                        );
                        try functions.append(gpa, info);
                        continue;
                    }
                }
            }
            enc.vex = options.features.avx2 or func.features.avx2;
            const reloc_start = relocs.items.len;
            const trap_start = traps.items.len;
            const site_start = stackmap_sites.items.len;
            const info = try compileFunction(
                gpa,
                arena,
                func,
                &enc,
                &relocs,
                &traps,
                &stackmap_sites,
                recorder,
                options.report,
                options.opt_level,
                options.optimize_size,
                options.hardening,
                options.pic,
            );
            if (fragment_key) |key| {
                const code = enc.code.items[info.offset..][0..info.size];
                const relative_relocs = try arena.alloc(fragments_mod.Reloc, relocs.items.len - reloc_start);
                for (relocs.items[reloc_start..], relative_relocs) |reloc, *dest| {
                    dest.* = reloc;
                    dest.offset = std.math.sub(u32, reloc.offset, info.offset) catch return error.OutputTooLarge;
                    if (reloc.anchor) |anchor| {
                        dest.anchor = std.math.sub(u32, anchor, info.offset) catch return error.OutputTooLarge;
                    }
                }
                const relative_traps = try arena.alloc(fragments_mod.TrapInfo, traps.items.len - trap_start);
                for (traps.items[trap_start..], relative_traps) |trap, *dest| {
                    dest.* = trap;
                    dest.offset = std.math.sub(u32, trap.offset, info.offset) catch return error.OutputTooLarge;
                }
                const relative_sites = try arena.alloc(runtime_stackmap.Site, stackmap_sites.items.len - site_start);
                for (stackmap_sites.items[site_start..], relative_sites) |site, *dest| {
                    dest.* = site;
                    dest.text_offset = std.math.sub(u32, site.text_offset, info.offset) catch return error.OutputTooLarge;
                }
                try fragment_cache.?.put(
                    key,
                    code,
                    relative_relocs,
                    relative_traps,
                    relative_sites,
                    info.unwind,
                );
            }
            if (options.debug_info) try debug_info.ownFunctionLocations(gpa, &debug_locations[func_index]);
            var linked = info;
            linked.linkage = func.linkage;
            linked.visibility = func.visibility;
            try functions.append(gpa, linked);
        }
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
        .owned_fragment_arena = fragment_arena,
    };
}

fn appendFragment(
    gpa: std.mem.Allocator,
    owned: std.mem.Allocator,
    enc: *encode.Encoder,
    relocs: *std.ArrayList(Reloc),
    traps: *std.ArrayList(TrapInfo),
    stackmap_sites: *std.ArrayList(runtime_stackmap.Site),
    optimize_size: bool,
    func: *const Function,
    fragment: *const fragments_mod.Fragment,
) Error!FunctionInfo {
    if (!optimize_size) try encode.padTo(enc, 16);
    const base_offset = std.math.cast(u32, enc.len()) orelse return error.OutputTooLarge;
    const end = std.math.add(usize, enc.len(), fragment.code.len) catch return error.OutputTooLarge;
    if (end > std.math.maxInt(u32)) return error.OutputTooLarge;
    try enc.code.appendSlice(gpa, fragment.code);

    for (fragment.relocs) |reloc| {
        var adjusted = reloc;
        adjusted.symbol = try owned.dupe(u8, reloc.symbol);
        adjusted.offset = std.math.add(u32, reloc.offset, base_offset) catch return error.OutputTooLarge;
        if (reloc.anchor) |anchor| {
            adjusted.anchor = std.math.add(u32, anchor, base_offset) catch return error.OutputTooLarge;
        }
        try relocs.append(gpa, adjusted);
    }
    for (fragment.traps) |trap| {
        var adjusted = trap;
        adjusted.offset = std.math.add(u32, trap.offset, base_offset) catch return error.OutputTooLarge;
        try traps.append(gpa, adjusted);
    }
    for (fragment.sites) |site| {
        var adjusted = site;
        adjusted.roots = try owned.dupe(i32, site.roots);
        adjusted.derived = try owned.dupe(runtime_stackmap.DerivedPair, site.derived);
        adjusted.text_offset = std.math.add(u32, site.text_offset, base_offset) catch return error.OutputTooLarge;
        try stackmap_sites.append(gpa, adjusted);
    }
    return .{
        .name = func.name,
        .linkage = func.linkage,
        .visibility = func.visibility,
        .offset = base_offset,
        .size = @intCast(fragment.code.len),
        .unwind = fragment.unwind,
    };
}

fn functionBlocked(blocked: []const bool, index: usize) bool {
    return index < blocked.len and blocked[index];
}

const ParallelTask = struct {
    func: *Function,
    key: ?fragments_mod.Key = null,
    blocked: bool = false,
    skipped: bool = false,
    has_arena: bool = false,
    arena: std.heap.ArenaAllocator = undefined,
    fragment: ?fragments_mod.Fragment = null,
    failure: ?Error = null,
};

const ParallelContext = struct {
    tasks: []ParallelTask,
    next: std.atomic.Value(usize),
    gpa: std.mem.Allocator,
    options: CompileOptions,
    fragment_cache: ?*fragments_mod.Cache,
};

fn parallelWorker(context: *ParallelContext) void {
    while (true) {
        const task_index = context.next.fetchAdd(1, .monotonic);
        if (task_index >= context.tasks.len) return;
        runParallelTask(
            &context.tasks[task_index],
            context.gpa,
            context.options,
            context.fragment_cache,
        );
    }
}

fn runParallelTask(
    task: *ParallelTask,
    gpa: std.mem.Allocator,
    options: CompileOptions,
    fragment_cache: ?*fragments_mod.Cache,
) void {
    if (task.skipped) return;
    runParallelTaskInner(task, gpa, options, fragment_cache) catch |err| {
        task.failure = err;
    };
}

fn runParallelTaskInner(
    task: *ParallelTask,
    gpa: std.mem.Allocator,
    options: CompileOptions,
    fragment_cache: ?*fragments_mod.Cache,
) Error!void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    if (task.key) |key| {
        if (!task.blocked) {
            const cache = fragment_cache orelse return error.Unsupported;
            if (try cache.get(arena, key)) |fragment| {
                task.arena = arena_state;
                task.has_arena = true;
                task.fragment = fragment;
                return;
            }
        }
    }

    var enc = encode.Encoder.init(gpa);
    defer enc.deinit();
    enc.vex = options.features.avx2 or task.func.features.avx2;
    var relocs: std.ArrayList(Reloc) = .empty;
    defer relocs.deinit(gpa);
    var traps: std.ArrayList(TrapInfo) = .empty;
    defer traps.deinit(gpa);
    var stackmap_sites: std.ArrayList(runtime_stackmap.Site) = .empty;
    defer stackmap_sites.deinit(gpa);

    const recorder = debug_info.Recorder{
        .gpa = gpa,
        .lines = null,
        .locations = null,
    };
    const info = try compileFunction(
        gpa,
        arena,
        task.func,
        &enc,
        &relocs,
        &traps,
        &stackmap_sites,
        recorder,
        null,
        options.opt_level,
        options.optimize_size,
        options.hardening,
        options.pic,
    );
    const code = try arena.dupe(u8, enc.code.items[info.offset..][0..info.size]);
    const relative_relocs = try arena.alloc(Reloc, relocs.items.len);
    for (relocs.items, relative_relocs) |reloc, *dest| {
        dest.* = reloc;
        dest.offset = std.math.sub(u32, reloc.offset, info.offset) catch return error.OutputTooLarge;
        if (reloc.anchor) |anchor| {
            dest.anchor = std.math.sub(u32, anchor, info.offset) catch return error.OutputTooLarge;
        }
    }
    const relative_traps = try arena.alloc(TrapInfo, traps.items.len);
    for (traps.items, relative_traps) |trap, *dest| {
        dest.* = trap;
        dest.offset = std.math.sub(u32, trap.offset, info.offset) catch return error.OutputTooLarge;
    }
    const relative_sites = try arena.alloc(runtime_stackmap.Site, stackmap_sites.items.len);
    for (stackmap_sites.items, relative_sites) |site, *dest| {
        dest.* = site;
        dest.text_offset = std.math.sub(u32, site.text_offset, info.offset) catch return error.OutputTooLarge;
    }
    if (task.key) |key| {
        const cache = fragment_cache orelse return error.Unsupported;
        try cache.put(
            key,
            code,
            relative_relocs,
            relative_traps,
            relative_sites,
            info.unwind,
        );
    }

    task.arena = arena_state;
    task.has_arena = true;
    task.fragment = .{
        .code = code,
        .relocs = relative_relocs,
        .traps = relative_traps,
        .sites = relative_sites,
        .unwind = info.unwind,
    };
}

fn compileFunctionsParallel(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    options: CompileOptions,
    function_options: FunctionCompileOptions,
    enc: *encode.Encoder,
    functions: *std.ArrayList(FunctionInfo),
    relocs: *std.ArrayList(Reloc),
    traps: *std.ArrayList(TrapInfo),
    stackmap_sites: *std.ArrayList(runtime_stackmap.Site),
    fragment_arena: *?*std.heap.ArenaAllocator,
    key_builder: ?*fragments_mod.KeyBuilder,
) Error!void {
    const funcs = module.functions.items;
    const tasks = try gpa.alloc(ParallelTask, funcs.len);
    defer gpa.free(tasks);

    var initialized: usize = 0;
    defer {
        for (tasks[0..initialized]) |*task| {
            if (task.has_arena) task.arena.deinit();
        }
    }
    for (funcs, 0..) |func, index| {
        tasks[index] = .{
            .func = func,
            .skipped = func.linkage == .available,
        };
        initialized = index + 1;
        if (tasks[index].skipped) continue;
        if (key_builder) |builder| {
            tasks[index].key = try builder.compute(func);
        }
        tasks[index].blocked = functionBlocked(function_options.blocked_functions, index);
    }

    const worker_count = @max(1, @min(function_options.workers, funcs.len));
    var context = ParallelContext{
        .tasks = tasks,
        .next = std.atomic.Value(usize).init(0),
        .gpa = gpa,
        .options = options,
        .fragment_cache = function_options.fragments,
    };
    const threads = try gpa.alloc(std.Thread, worker_count - 1);
    defer gpa.free(threads);
    var spawned: usize = 0;
    while (spawned < threads.len) : (spawned += 1) {
        threads[spawned] = std.Thread.spawn(.{}, parallelWorker, .{&context}) catch break;
    }
    parallelWorker(&context);
    for (threads[0..spawned]) |thread| thread.join();

    const owned_holder = blk: {
        if (fragment_arena.*) |existing| break :blk existing;
        const holder = try gpa.create(std.heap.ArenaAllocator);
        holder.* = std.heap.ArenaAllocator.init(gpa);
        fragment_arena.* = holder;
        break :blk holder;
    };
    const owned = owned_holder.allocator();

    for (funcs, tasks) |func, *task| {
        if (func.linkage == .available) {
            const offset = std.math.cast(u32, enc.len()) orelse return error.OutputTooLarge;
            try functions.append(gpa, .{
                .name = func.name,
                .linkage = .available,
                .offset = offset,
                .size = 0,
            });
            continue;
        }
        if (task.failure) |err| return err;
        const fragment = task.fragment orelse return error.Unsupported;
        const info = try appendFragment(
            gpa,
            owned,
            enc,
            relocs,
            traps,
            stackmap_sites,
            options.optimize_size,
            func,
            &fragment,
        );
        try functions.append(gpa, info);
    }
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
    report: ?*ct.CodegenReport,
    opt_level: u8,
    optimize_size: bool,
    hardening: ct.HardeningOptions,
    pic: bool,
) Error!FunctionInfo {
    if (!mir_codegen.supports(func, enc.vex)) return error.Unsupported;
    return mir_codegen.compileFunction(
        gpa,
        arena,
        func,
        enc,
        relocs,
        traps,
        stackmap_sites,
        recorder,
        report,
        opt_level,
        optimize_size,
        &mir_config.target_config,
        hardening,
        pic,
    );
}
