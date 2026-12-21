const std = @import("std");
const ir = @import("../ir/ir.zig");
const codegen = @import("../target/x86_64/codegen.zig");
const elf = @import("elf.zig");

pub const CompileOptions = codegen.CompileOptions;
pub const CompiledModule = codegen.CompiledModule;
pub const FunctionInfo = codegen.FunctionInfo;
pub const RelocKind = codegen.RelocKind;
pub const Reloc = codegen.Reloc;
pub const GlobalInfo = codegen.GlobalInfo;

pub fn compileModuleToText(gpa: std.mem.Allocator, module: *ir.Module, options: CompileOptions) !CompiledModule {
    return codegen.compileModule(gpa, module, options);
}

pub fn emitObjectBytes(gpa: std.mem.Allocator, module: *ir.Module, options: CompileOptions) ![]u8 {
    const compiled = try codegen.compileModule(gpa, module, options);
    defer {
        gpa.free(compiled.text);
        gpa.free(compiled.functions);
        gpa.free(compiled.relocs);
        gpa.free(compiled.data);
        gpa.free(compiled.globals);
    }
    return elf.emitElf64(gpa, compiled.text, compiled.functions, compiled.relocs, compiled.data, compiled.globals);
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
