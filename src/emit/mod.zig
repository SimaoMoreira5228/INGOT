const std = @import("std");
const ir = @import("../ir/mod.zig");
const x86_codegen = @import("../backend/x86_64/mod.zig");
const aarch64_codegen = @import("../backend/aarch64/mod.zig");
const riscv64_codegen = @import("../backend/riscv64/mod.zig");
pub const elf = @import("elf/mod.zig");
const gnu_property = @import("elf/gnu_property.zig");
pub const coff = @import("coff/mod.zig");
pub const rdi = @import("rdi/mod.zig");
pub const types = @import("types.zig");
const object_types = types;
const dwarf = @import("dwarf/mod.zig");
const debug_info = dwarf.debug_info;
const cache_mod = @import("../cache/mod.zig");
const lazy = @import("../ir/lazy.zig");
const fragments_mod = @import("fragments.zig");

pub const FragmentCache = fragments_mod.Cache;

pub const FunctionCompileOptions = struct {
    fragments: ?*FragmentCache = null,
    workers: usize = 1,
    blocked_functions: []const bool = &.{},
};

pub const Arch = object_types.Arch;
pub const ObjectFormat = object_types.ObjectFormat;
pub const HardeningOptions = object_types.HardeningOptions;
pub const CompileOptions = object_types.CompileOptions;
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
    try lazy.materializeNeeded(gpa, module);
    return switch (arch) {
        .x86_64 => x86_codegen.compileModuleWithFunctionOptions(gpa, module, options, .{
            .fragments = function_options.fragments,
            .workers = function_options.workers,
            .blocked_functions = function_options.blocked_functions,
        }),
        .aarch64 => aarch64_codegen.compileModule(gpa, module, options),
        .riscv64 => riscv64_codegen.compileModule(gpa, module, options),
    };
}

fn freeCompiled(gpa: std.mem.Allocator, compiled: CompiledModule) void {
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
    const cache_ptr = cache orelse return emitObjectBytesForArchFormat(gpa, module, options, arch, format);
    try validateTarget(options, arch, format);
    const effective = effectiveOptions(options, format);
    try lazy.materializeNeeded(gpa, module);

    // NOTE: the key is computed before codegen mutates the module; hits leave it untouched.
    const key = try cache_mod.computeObjectKey(gpa, module, effective, arch, format);
    if (try cache_ptr.get(&key)) |cached| {
        defer cache_ptr.gpa.free(cached);
        return gpa.dupe(u8, cached);
    }

    const fragments: ?*FragmentCache = if (arch == .x86_64 and format == .elf and !effective.debug_info)
        &cache_ptr.fragments
    else
        null;
    const bytes = try emitObjectBytesForArchFormatWithFragments(gpa, module, effective, arch, format, fragments);
    errdefer gpa.free(bytes);
    cache_ptr.put(&key, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    };
    return bytes;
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
    };
    const compiled = try compileModuleForArchWithFunctionOptions(gpa, module, effective, arch, compile_options);
    defer freeCompiled(gpa, compiled);
    return emitCompiledObject(gpa, module, arch, format, effective, compiled);
}

fn emitCompiledObject(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    arch: Arch,
    format: ObjectFormat,
    options: CompileOptions,
    compiled: CompiledModule,
) ![]u8 {
    // NOTE: the RDI writer has no data relocations, so dropping them silently would produce a wrong image.
    if (format == .rdi) {
        for (compiled.globals) |global| {
            if (global.relocs.len > 0 or global.thread_local) return error.Unsupported;
        }
        for (compiled.functions) |func| {
            if (func.linkage == .available) return error.Unsupported;
        }
    }

    // NOTE: COFF and RDI outputs do not carry stack maps yet.
    return switch (format) {
        .elf => elf.emitElf64ForArchDebugStackmaps(
            gpa,
            arch,
            compiled.text,
            compiled.functions,
            compiled.relocs,
            compiled.data,
            compiled.globals,
            compiled.traps,
            compiled.debug_lines,
            compiled.source_files,
            compiled.debug,
            compiled.stackmaps,
            gnu_property.build(arch, options.hardening),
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
