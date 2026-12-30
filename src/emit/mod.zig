const std = @import("std");
const ir = @import("../ir/mod.zig");
const verifier = @import("../ir/verifier.zig");
const x86_codegen = @import("../backend/x86_64/mod.zig");
const aarch64_codegen = @import("../backend/aarch64/mod.zig");
const riscv64_codegen = @import("../backend/riscv64/mod.zig");
pub const elf = @import("elf/mod.zig");
const gnu_property = @import("elf/gnu_property.zig");
pub const coff = @import("coff/mod.zig");
pub const rdi = @import("rdi/mod.zig");
pub const types = @import("types.zig");
pub const inline_asm_check = @import("inline_asm_check.zig");
const object_types = types;
const dwarf = @import("dwarf/mod.zig");
const debug_info = dwarf.debug_info;
const cache_mod = @import("../cache/mod.zig");
const lazy = @import("../ir/lazy.zig");
const fragments_mod = @import("fragments.zig");
const opt_budget = @import("../opt/budget.zig");

pub const FragmentCache = fragments_mod.Cache;

pub const FunctionCompileOptions = struct {
    fragments: ?*FragmentCache = null,
    workers: usize = 1,
    blocked_functions: []const bool = &.{},
    budget: ?*opt_budget.Budget = null,
    ledger: ?*opt_budget.Ledger = null,
};

pub const Arch = object_types.Arch;
pub const ObjectFormat = object_types.ObjectFormat;
pub const HardeningOptions = object_types.HardeningOptions;
pub const TargetFeatures = object_types.TargetFeatures;
pub const CompileOptions = object_types.CompileOptions;
pub const CodegenReport = object_types.CodegenReport;
pub const CompiledModule = object_types.CompiledModule;
pub const FunctionInfo = object_types.FunctionInfo;
pub const RelocKind = object_types.RelocKind;
pub const Reloc = object_types.Reloc;
pub const GlobalInfo = object_types.GlobalInfo;
pub const TrapInfo = object_types.TrapInfo;

pub fn compileModuleToText(gpa: std.mem.Allocator, module: *ir.Module, options: CompileOptions) !CompiledModule {
    try lazy.materializeNeeded(gpa, module);
    return x86_codegen.compileModule(gpa, module, options);
}

pub fn compileModuleForArch(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    options: CompileOptions,
    arch: Arch,
) !CompiledModule {
    return compileModuleForArchWithFragments(gpa, module, options, arch, null);
}

pub fn compileModuleForArchWithFragments(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    options: CompileOptions,
    arch: Arch,
    fragments: ?*FragmentCache,
) !CompiledModule {
    return compileModuleForArchWithFunctionOptions(
        gpa,
        module,
        options,
        arch,
        .{ .fragments = fragments },
    );
}

pub fn compileModuleForArchWithFunctionOptions(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    options: CompileOptions,
    arch: Arch,
    function_options: FunctionCompileOptions,
) !CompiledModule {
    if (!options.features.availableOn(arch)) return error.UnsupportedTargetFeature;
    try lazy.materializeNeeded(gpa, module);
    for (module.functions.items) |func| {
        if (!func.features.availableOn(arch)) return error.UnsupportedTargetFeature;
    }
    if (function_options.budget != null and arch != .x86_64) return error.Unsupported;
    return switch (arch) {
        .x86_64 => x86_codegen.compileModuleWithFunctionOptions(gpa, module, options, .{
            .fragments = function_options.fragments,
            .workers = function_options.workers,
            .blocked_functions = function_options.blocked_functions,
            .budget = function_options.budget,
            .ledger = function_options.ledger,
        }),
        .aarch64 => aarch64_codegen.compileModule(gpa, module, options),
        .riscv64 => riscv64_codegen.compileModule(gpa, module, options),
    };
}

pub fn freeCompiled(gpa: std.mem.Allocator, compiled: CompiledModule) void {
    gpa.free(compiled.text);
    gpa.free(compiled.functions);
    gpa.free(compiled.relocs);
    gpa.free(compiled.data);
    gpa.free(compiled.globals);
    gpa.free(compiled.traps);
    if (compiled.debug_lines.len > 0) gpa.free(compiled.debug_lines);
    if (compiled.source_files.len > 0) {
        for (compiled.source_files) |path| gpa.free(path);
        gpa.free(compiled.source_files);
    }
    debug_info.freeDebug(gpa, &compiled.debug);
    if (compiled.stackmaps.len > 0) gpa.free(compiled.stackmaps);
    if (compiled.owned_fragment_arena) |holder| {
        holder.deinit();
        gpa.destroy(holder);
    }
}

pub fn emitObjectBytes(gpa: std.mem.Allocator, module: *ir.Module, options: CompileOptions) ![]u8 {
    return emitObjectBytesForArch(gpa, module, options, .x86_64);
}

pub fn emitObjectBytesForArch(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    options: CompileOptions,
    arch: Arch,
) ![]u8 {
    return emitObjectBytesForArchFormat(gpa, module, options, arch, .elf);
}

fn validateTarget(options: CompileOptions, arch: Arch, format: ObjectFormat) !void {
    if (options.pic and format != .elf) return error.Unsupported;
    if (format == .coff and arch != .x86_64 and arch != .aarch64) return error.Unsupported;
    if (format == .rdi and arch != .x86_64) return error.Unsupported;
}

fn effectiveOptions(options: CompileOptions, format: ObjectFormat) CompileOptions {
    var effective = options;
    if (format == .rdi) effective.debug_info = true;
    effective.hardening.runtime = switch (format) {
        .coff, .rdi => .windows,
        .elf => if (types.RuntimeAbi.native == .posix) .posix else .linux,
    };
    return effective;
}

pub fn emitObjectBytesCached(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    options: CompileOptions,
    cache: ?*cache_mod.Cache,
) ![]u8 {
    return emitObjectBytesForArchFormatCached(gpa, module, options, .x86_64, .elf, cache);
}

pub fn emitObjectBytesForArchFormatCached(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    options: CompileOptions,
    arch: Arch,
    format: ObjectFormat,
    cache: ?*cache_mod.Cache,
) ![]u8 {
    return emitObjectBytesForArchFormatCachedWithFunctionOptions(
        gpa,
        module,
        options,
        arch,
        format,
        cache,
        .{},
    );
}

pub fn emitObjectBytesForArchFormatCachedWithFunctionOptions(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    options: CompileOptions,
    arch: Arch,
    format: ObjectFormat,
    cache: ?*cache_mod.Cache,
    function_options: FunctionCompileOptions,
) ![]u8 {
    const cache_ptr = cache orelse return emitObjectBytesForArchFormatWithFunctionOptions(
        gpa,
        module,
        options,
        arch,
        format,
        function_options,
    );
    try validateTarget(options, arch, format);
    const effective = effectiveOptions(options, format);
    try lazy.materializeNeeded(gpa, module);

    var policy_identity: ?[32]u8 = null;
    if (function_options.budget) |active_budget| {
        if (active_budget.cancel != null or active_budget.contract == .interactive) {
            return emitObjectBytesForArchFormatWithFunctionOptions(
                gpa,
                module,
                options,
                arch,
                format,
                function_options,
            );
        }
        policy_identity = active_budget.policyIdentity();
    }

    // NOTE: compute the key before codegen mutates the module.
    const key = try cache_mod.computeObjectKeyWithPolicy(
        gpa,
        module,
        effective,
        arch,
        format,
        if (policy_identity) |*identity| identity else null,
    );
    if (try cache_ptr.get(&key)) |cached| {
        defer cache_ptr.gpa.free(cached);
        return gpa.dupe(u8, cached);
    }

    var compile_options = function_options;
    if (arch == .x86_64 and format == .elf and !effective.debug_info) {
        if (compile_options.fragments == null) compile_options.fragments = &cache_ptr.fragments;
    } else {
        compile_options.fragments = null;
    }
    const bytes = try emitObjectBytesForArchFormatWithFunctionOptions(
        gpa,
        module,
        effective,
        arch,
        format,
        compile_options,
    );
    errdefer gpa.free(bytes);
    cache_ptr.put(&key, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    };
    return bytes;
}

// NOTE: leaves the module as code generation would see it before lowering it to the target.
pub fn optimizeForArch(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    options: CompileOptions,
    arch: Arch,
    format: ObjectFormat,
) !void {
    try validateTarget(options, arch, format);
    try verifier.verifyModule(gpa, module);
    const effective = effectiveOptions(options, format);
    switch (arch) {
        .x86_64 => try x86_codegen.optimize(gpa, module, effective, null, null),
        .aarch64 => try aarch64_codegen.optimize(gpa, module, effective),
        .riscv64 => try riscv64_codegen.optimize(gpa, module, effective),
    }
}

pub fn emitObjectBytesForArchFormat(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    options: CompileOptions,
    arch: Arch,
    format: ObjectFormat,
) ![]u8 {
    return emitObjectBytesForArchFormatWithFragments(gpa, module, options, arch, format, null);
}

pub fn emitObjectBytesForArchFormatWithFragments(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    options: CompileOptions,
    arch: Arch,
    format: ObjectFormat,
    fragments: ?*FragmentCache,
) ![]u8 {
    return emitObjectBytesForArchFormatWithFunctionOptions(
        gpa,
        module,
        options,
        arch,
        format,
        .{ .fragments = fragments },
    );
}

pub fn emitObjectBytesForArchFormatWithFunctionOptions(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    options: CompileOptions,
    arch: Arch,
    format: ObjectFormat,
    function_options: FunctionCompileOptions,
) ![]u8 {
    try validateTarget(options, arch, format);

    const effective = effectiveOptions(options, format);
    const eligible_fragments: ?*FragmentCache = if (arch == .x86_64 and format == .elf and !effective.debug_info)
        function_options.fragments
    else
        null;
    const compile_options = FunctionCompileOptions{
        .fragments = eligible_fragments,
        .workers = function_options.workers,
        .blocked_functions = function_options.blocked_functions,
        .budget = function_options.budget,
        .ledger = function_options.ledger,
    };
    const compiled = try compileModuleForArchWithFunctionOptions(gpa, module, effective, arch, compile_options);
    defer freeCompiled(gpa, compiled);
    return emitCompiledObject(gpa, module, arch, format, effective, compiled);
}

fn functionSections(arena: std.mem.Allocator, module: *const ir.Module) ![]const ?[]const u8 {
    for (module.functions.items) |func| {
        if (func.section != null) break;
    } else return &.{};

    const sections = try arena.alloc(?[]const u8, module.functions.items.len);
    for (sections, module.functions.items) |*section, func| {
        section.* = func.section;
    }
    return sections;
}

fn emitCompiledObject(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    arch: Arch,
    format: ObjectFormat,
    options: CompileOptions,
    compiled: CompiledModule,
) ![]u8 {
    // NOTE: the RDI writer has no data relocations, so dropping them would silently produce a wrong image.
    if (format == .rdi) {
        for (compiled.globals) |global| {
            if (global.relocs.len > 0 or global.thread_local or global.section != null) return error.Unsupported;
        }
        for (compiled.functions) |func| {
            if (func.linkage == .available) return error.Unsupported;
        }
    }

    if (format != .elf and module.symbol_aliases.count() > 0) return error.Unsupported;

    var sections_arena = std.heap.ArenaAllocator.init(gpa);
    defer sections_arena.deinit();
    const sections = try functionSections(sections_arena.allocator(), module);
    if (format != .elf and sections.len != 0) return error.Unsupported;

    // TODO: COFF and RDI outputs do not carry stack maps yet.
    return switch (format) {
        .elf => elf.emitElf64ForArchDebugStackmaps(
            gpa,
            arch,
            compiled.text,
            compiled.functions,
            compiled.relocs,
            compiled.data,
            compiled.globals,
            module.symbol_aliases.values(),
            compiled.traps,
            compiled.debug_lines,
            compiled.source_files,
            compiled.debug,
            compiled.stackmaps,
            gnu_property.build(arch, options.hardening),
            sections,
        ),
        .coff => coff.emitCoff64ForArch(
            gpa,
            arch,
            compiled.text,
            compiled.functions,
            compiled.relocs,
            compiled.data,
            compiled.globals,
            compiled.traps,
        ),
        .rdi => rdi.emitFromCompiled(
            gpa,
            &compiled,
            if (module.name.len != 0) module.name else null,
        ),
    };
}

pub fn emitRdiBytes(gpa: std.mem.Allocator, module: *ir.Module, options: CompileOptions) ![]u8 {
    try lazy.materializeNeeded(gpa, module);
    const compiled = try x86_codegen.compileModule(
        gpa,
        module,
        .{ .opt_level = options.opt_level, .debug_info = true },
    );
    defer freeCompiled(gpa, compiled);
    return rdi.emitFromCompiled(
        gpa,
        &compiled,
        if (module.name.len != 0) module.name else null,
    );
}

pub fn emitRdiFromCompiled(gpa: std.mem.Allocator, compiled: *const CompiledModule) ![]u8 {
    return rdi.emitRdiFromCompiled(gpa, compiled);
}

pub fn writeObjectFile(gpa: std.mem.Allocator, module: *ir.Module, options: CompileOptions, path: []const u8) !void {
    const bytes = try emitObjectBytes(gpa, module, options);
    defer gpa.free(bytes);

    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = bytes,
    });
}
