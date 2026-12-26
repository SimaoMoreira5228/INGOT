const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const object = @import("../../../src/emit/mod.zig");

pub const alloc = std.testing.allocator;
pub const io = std.testing.io;

pub fn compileWithAllocator(
    gpa: std.mem.Allocator,
    source: []const u8,
    options: object.CompileOptions,
    fragments: ?*object.FragmentCache,
) ![]u8 {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try text.parseModule(gpa, &ctx, source);
    try verifier.verifyModule(gpa, module);
    return object.emitObjectBytesForArchFormatWithFragments(
        gpa,
        module,
        options,
        .x86_64,
        .elf,
        fragments,
    );
}

pub fn compile(
    source: []const u8,
    options: object.CompileOptions,
    fragments: ?*object.FragmentCache,
) ![]u8 {
    return compileWithAllocator(alloc, source, options, fragments);
}

pub fn compileWithFunctionOptions(
    gpa: std.mem.Allocator,
    source: []const u8,
    options: object.CompileOptions,
    function_options: object.FunctionCompileOptions,
) ![]u8 {
    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const module = try text.parseModule(gpa, &ctx, source);
    try verifier.verifyModule(gpa, module);
    return object.emitObjectBytesForArchFormatWithFunctionOptions(
        gpa,
        module,
        options,
        .x86_64,
        .elf,
        function_options,
    );
}

pub fn sourceFor(allocator: std.mem.Allocator, changed: ?usize) ![]u8 {
    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(allocator);
    for (0..5) |index| {
        const value: usize = if (changed != null and changed.? == index) 99 else index + 1;
        const product: usize = if (changed != null and changed.? == index) 3 else 2;
        try source.print(allocator,
            \\func @f{d}(%x: i64) -> i64 {{
            \\entry:
            \\  %a = add.i64 %x, {d}
            \\  %b = mul.i64 %a, {d}
            \\  ret %b
            \\}}
            \\
        , .{ index, value, product });
    }
    try source.print(allocator,
        \\func @caller(%x: i64) -> i64 {{
        \\entry:
        \\  %a = call.i64 @f0(%x)
        \\  %b = call.i64 @f2(%a)
        \\  ret %b
        \\}}
        \\
    , .{});
    return source.toOwnedSlice(allocator);
}
