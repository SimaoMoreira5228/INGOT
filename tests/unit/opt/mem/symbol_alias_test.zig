const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const optimize = @import("../../../../src/opt/mod.zig");

const alloc = std.testing.allocator;

test "a store through a symbol alias is not assumed to miss its target" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx,
        \\module @m {
        \\  global @storage: i64 = 0, align 8
        \\  extern @view: i64
        \\  symbol_alias @view = @storage
        \\  func @f() -> i64 {
        \\  entry:
        \\    %storage = global.addr @storage
        \\    %view = global.addr @view
        \\    %one = const.i64 1
        \\    %two = const.i64 2
        \\    store.i64 %storage, %one
        \\    store.i64 %view, %two
        \\    %read = load.i64 %storage
        \\    ret %read
        \\  }
        \\}
    );
    try optimize.optimizeModule(alloc, module, 2);

    const printed = try text.printModule(alloc, module);
    defer alloc.free(printed);
    try std.testing.expect(std.mem.indexOf(u8, printed, "load.i64") != null);
}
