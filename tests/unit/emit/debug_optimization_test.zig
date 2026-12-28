const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const opt = @import("../../../src/opt/mod.zig");
const object = @import("../../../src/emit/mod.zig");
const object_types = @import("../../../src/emit/types.zig");
const die = @import("../../../src/emit/dwarf/die.zig");
const reader = @import("dwarf/dwarf_reader.zig");

const alloc = std.testing.allocator;

const source =
    \\file @0 "src/opt.c"
    \\debug_type 1 base "long" 8 signed
    \\debug_global "total" 1 @total loc 0:1:6
    \\global @total: i64 = 0
    \\local global @calls: i64 = 0
    \\func @caller(%x: i64) -> i64 {
    \\debug_function 1 loc 0:10:6 prototyped
    \\debug_scope 1 in 0 loc 0:11:3
    \\debug_variable "x" 1 loc 0:10:18 parameter 1 %px
    \\debug_variable "result" 1 loc 0:12:10 in 1 %result
    \\debug_variable "calls" 1 loc 0:13:15 @calls
    \\entry:
    \\  %px = alloca.i64, align 8
    \\  %result = alloca.i64, align 8
    \\  store.i64 %px, %x, loc 0:10:18
    \\  %v = load.i64 %px, loc 0:12:19 scope 1
    \\  %r = call.i64 @callee(%v), loc 0:12:12 scope 1
    \\  store.i64 %result, %r, loc 0:12:10 scope 1
    \\  %g = global.addr @calls, loc 0:13:15
    \\  store.i64 %g, %r, loc 0:13:15
    \\  ret %r, loc 0:14:3
    \\}
    \\local func @callee(%y: i64) -> i64 {
    \\debug_function 1 loc 0:20:6 prototyped
    \\debug_scope 1 in 0 loc 0:21:3
    \\debug_variable "y" 1 loc 0:20:18 parameter 1 %py
    \\debug_variable "doubled" 1 loc 0:22:10 in 1 %doubled
    \\entry:
    \\  %py = alloca.i64, align 8
    \\  %doubled = alloca.i64, align 8
    \\  store.i64 %py, %y, loc 0:20:18 prologue
    \\  %a = load.i64 %py, loc 0:22:20 scope 1
    \\  %d = add.i64 %a, %a, loc 0:22:18 scope 1
    \\  store.i64 %doubled, %d, loc 0:22:10 scope 1
    \\  ret %d, loc 0:23:3 scope 1
    \\}
    \\
;

const arches = [_]object_types.Arch{ .x86_64, .aarch64, .riscv64 };

fn emit(ctx: *ir.Context, arch: object_types.Arch, level: u8, debug_info: bool) ![]u8 {
    const module = try text.parseModule(alloc, ctx, source);
    const options = object.CompileOptions{ .opt_level = level, .debug_info = debug_info };
    return object.emitObjectBytesForArchFormat(alloc, module, options, arch, .elf);
}

test "debug info leaves the text of every optimization level unchanged" {
    for (arches) |arch| {
        for (0..4) |level| {
            var ctx = try ir.Context.init(alloc);
            defer ctx.deinit();
            const plain = try emit(&ctx, arch, @intCast(level), false);
            defer alloc.free(plain);
            const debug = try emit(&ctx, arch, @intCast(level), true);
            defer alloc.free(debug);

            try std.testing.expectEqualSlices(
                u8,
                reader.sectionBytes(plain, ".text").?,
                reader.sectionBytes(debug, ".text").?,
            );
            try reader.expectVerified(alloc, debug);
        }
    }
}

test "optimized code has no variable locations" {
    for (arches) |arch| {
        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        const obj = try emit(&ctx, arch, 2, true);
        defer alloc.free(obj);

        var unit = try reader.Unit.parse(alloc, obj);
        defer unit.deinit();

        const caller = try unit.child(0, die.tag.subprogram, "caller");
        const x = try unit.child(caller, die.tag.formal_parameter, "x");
        try std.testing.expect(!unit.has(x, die.at.location));
        try std.testing.expect(unit.has(x, die.at.type_));

        var variables: usize = 0;
        for (unit.dies, 0..) |entry, index| {
            if (entry.tag != die.tag.variable and entry.tag != die.tag.formal_parameter) continue;
            const name = unit.nameOf(index);
            // NOTE: static storage stays where it is at any level.
            if (std.mem.eql(u8, name, "total") or std.mem.eql(u8, name, "calls")) {
                try std.testing.expectEqualStrings(name, try unit.symbolOf(index, die.at.location));
                continue;
            }
            variables += 1;
            try std.testing.expect(!unit.has(index, die.at.location));
        }
        try std.testing.expect(variables > 0);
    }
}

test "inlining copies no variables and gives the code the scope of the call" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try text.parseModule(alloc, &ctx, source);
    try opt.optimizeModule(alloc, module, 2);
    try verifier.verifyModule(alloc, module);

    const caller = module.findFunction("caller").?;
    const described = caller.debug.?;
    try std.testing.expectEqual(@as(usize, 1), described.scopes.items.len);
    try std.testing.expectEqual(@as(usize, 3), described.variables.items.len);
    for (described.variables.items, [_][]const u8{ "x", "result", "calls" }) |variable, name| {
        try std.testing.expectEqualStrings(name, variable.name);
        try std.testing.expect(variable.storage != .address);
    }

    var inlined: usize = 0;
    for (caller.blocks.items) |block| {
        var instruction = block.first;
        while (instruction) |value| : (instruction = value.next) {
            try std.testing.expect(value.op != .call);
            const loc = value.source_loc orelse continue;
            try std.testing.expect(loc.scope <= 1);
            if (loc.line < 20) continue;
            try std.testing.expectEqual(@as(u32, 1), loc.scope);
            try std.testing.expect(!loc.prologue);
            inlined += 1;
        }
    }
    try std.testing.expect(inlined > 0);
}
