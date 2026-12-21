const std = @import("std");
const ir = @import("ir.zig");
const parser = @import("text_parser.zig");
const printer = @import("text_printer.zig");

pub const Error = parser.Error;

pub fn parseModule(gpa: std.mem.Allocator, ctx: *ir.Context, source: []const u8) !*ir.Module {
    return parser.parseModule(gpa, ctx, source);
}

pub fn printModule(gpa: std.mem.Allocator, module: *ir.Module) ![]u8 {
    return printer.printModule(gpa, module);
}
