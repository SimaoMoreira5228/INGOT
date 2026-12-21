const std = @import("std");
const ir = @import("../ir/ir.zig");
const verifier = @import("../ir/verifier.zig");
const lexer = @import("qbe_lexer.zig");
const parser = @import("qbe_parser.zig");
const lower = @import("qbe_lower.zig");

pub const Error = lexer.Error || parser.Error || lower.Error || verifier.Error;

pub fn importModule(gpa: std.mem.Allocator, ctx: *ir.Context, source: []const u8) !*ir.Module {
    var temp_arena = std.heap.ArenaAllocator.init(gpa);
    defer temp_arena.deinit();
    const temp = temp_arena.allocator();

    const tokens = try lexer.tokenize(temp, source);
    const ast = try parser.parseModule(temp, tokens);

    const module = try ctx.createModule("qbe");
    try lower.lowerModule(module, ast, temp);
    try verifier.verifyModule(gpa, module);
    return module;
}
