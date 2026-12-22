const std = @import("std");
const ir = @import("../../../src/ir/ir.zig");
const text = @import("../../../src/ir/text.zig");
const debug_info = @import("../../../src/emit/dwarf/debug_info.zig");
const aarch64_codegen = @import("../../../src/backend/aarch64/codegen.zig");
const riscv64_codegen = @import("../../../src/backend/riscv64/codegen.zig");

const Gpa = std.testing.allocator;

fn freeCompiled(compiled: anytype) void {
    Gpa.free(compiled.text);
    Gpa.free(compiled.functions);
    Gpa.free(compiled.relocs);
    Gpa.free(compiled.data);
    Gpa.free(compiled.globals);
    Gpa.free(compiled.traps);
    if (compiled.debug_lines.len > 0) Gpa.free(compiled.debug_lines);
    if (compiled.source_files.len > 0) {
        for (compiled.source_files) |path| Gpa.free(path);
        Gpa.free(compiled.source_files);
    }
    debug_info.freeDebug(Gpa, &compiled.debug);
}

const compile_sanity_source =
    \\func @sum(%n: i64) -> i64 {
    \\entry:
    \\  %z = const.i64 0
    \\  %c = icmp.sgt.i64 %n, %z
    \\  brif %c, head(%n, %z), done(%z)
    \\head(%i: i64, %acc: i64):
    \\  %acc2 = add.i64 %acc, %i
    \\  %one = const.i64 1
    \\  %i2 = sub.i64 %i, %one
    \\  %more = icmp.sgt.i64 %i2, %z
    \\  brif %more, head(%i2, %acc2), done(%acc2)
    \\done(%r: i64):
    \\  ret %r
    \\}
    \\
;

fn expectTargetCompiles(comptime compileModule: anytype, opt_level: u8) !void {
    var ctx = try ir.Context.init(Gpa);
    defer ctx.deinit();
    const module = try text.parseModule(Gpa, &ctx, compile_sanity_source);
    var compiled = try compileModule(Gpa, module, .{ .opt_level = opt_level });
    defer freeCompiled(&compiled);
    try std.testing.expect(compiled.functions.len >= 1);
    try std.testing.expect(compiled.text.len > 0);
}

test "aarch64 and riscv64 compile module sanity at O1 and O2" {
    for ([_]u8{ 1, 2 }) |opt_level| {
        try expectTargetCompiles(aarch64_codegen.compileModule, opt_level);
        try expectTargetCompiles(riscv64_codegen.compileModule, opt_level);
    }
}
