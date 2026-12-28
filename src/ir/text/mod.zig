const std = @import("std");
const ir = @import("../mod.zig");
const types = @import("../types.zig");
const verifier = @import("../verifier.zig");
const lexer = @import("lexer.zig");
const parser = @import("parser.zig");
const printer = @import("printer.zig");

pub const Error = parser.Error;

pub fn parseModule(gpa: std.mem.Allocator, ctx: *ir.Context, source: []const u8) !*ir.Module {
    return parseModuleInternal(gpa, ctx, source, false, null);
}

pub fn parseModuleWithSource(
    gpa: std.mem.Allocator,
    ctx: *ir.Context,
    source: []const u8,
    path: []const u8,
) !*ir.Module {
    return parseModuleInternal(gpa, ctx, source, true, path);
}

fn parseModuleInternal(
    gpa: std.mem.Allocator,
    ctx: *ir.Context,
    source: []const u8,
    assign_locations: bool,
    default_source_path: ?[]const u8,
) !*ir.Module {
    const tokens = try lexer.tokenize(gpa, source);
    defer gpa.free(tokens);

    var p = parser.Parser{
        .gpa = gpa,
        .ctx = ctx,
        .tokens = tokens,
        .signatures = std.StringHashMap(*const types.Type).init(gpa),
        .assign_locations = assign_locations,
        .default_source_path = default_source_path,
    };
    defer p.pending_globals.deinit(gpa);
    defer p.pending_storage.deinit(gpa);
    defer p.signatures.deinit();
    const module = try p.parse();
    try verifier.verifyModule(gpa, module);
    return module;
}

pub fn printModule(gpa: std.mem.Allocator, module: *ir.Module) ![]u8 {
    return printer.printModule(gpa, module);
}
