const std = @import("std");
const generator = @import("../../../tools/igfuzz/generator.zig");
const reducer = @import("../../../tools/igfuzz/reduce.zig");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const interp = @import("../../../src/interp/mod.zig");
const jit_mod = @import("../../../src/jit/mod.zig");

const alloc = std.testing.allocator;

fn parseAndVerify(ctx: *ir.Context, source: []const u8) !*ir.Module {
    const module = try text.parseModule(alloc, ctx, source);
    try verifier.verifyModule(alloc, module);
    return module;
}

fn evalInterpreter(source: []const u8) !u64 {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseAndVerify(&ctx, source);
    const main = module.findFunction("main") orelse return error.MissingMain;
    const result = try interp.evalFunction(alloc, main, &.{});
    defer result.deinit(alloc);
    try std.testing.expect(!result.poison);
    try std.testing.expect(result.ty.isInt());
    try std.testing.expectEqual(@as(u16, 64), result.ty.bits);
    return @truncate(result.bits);
}

fn evalJit(source: []const u8, opt_level: u8) !u64 {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseAndVerify(&ctx, source);
    var jit = jit_mod.Jit.init(alloc);
    defer jit.deinit();
    try jit.addModule(module, .{ .opt_level = opt_level });
    const address = jit.lookup("main") orelse return error.MissingMain;
    const main_fn: *const fn () callconv(.c) i64 = @ptrCast(@alignCast(address));
    return @bitCast(main_fn());
}

test "igfuzz generation is deterministic per seed and varies between seeds" {
    const first = try generator.generate(alloc, 123, .{});
    defer alloc.free(first);
    const second = try generator.generate(alloc, 123, .{});
    defer alloc.free(second);
    try std.testing.expectEqualStrings(first, second);

    var differs = false;
    for ([_]u64{ 0, 1, 2, 124 }) |seed| {
        const other = try generator.generate(alloc, seed, .{});
        defer alloc.free(other);
        if (!std.mem.eql(u8, first, other)) differs = true;
    }
    try std.testing.expect(differs);
}

test "igfuzz generated programs verify and match interpreter across JIT opt levels" {
    var seed: u64 = 1;
    while (seed <= 24) : (seed += 1) {
        const source = try generator.generate(alloc, seed, .{});
        defer alloc.free(source);

        const interpreted = try evalInterpreter(source);
        for ([_]u8{ 0, 1, 2, 3 }) |opt_level| {
            const compiled = try evalJit(source, opt_level);
            try std.testing.expectEqual(interpreted, compiled);
        }
    }
}

test "igfuzz generator covers calls loops memory vectors and scalar ops" {
    var saw_call = false;
    var saw_branch = false;
    var saw_loop_params = false;
    var saw_loop_memory = false;
    var saw_scalar_memory = false;
    var saw_v4i32 = false;
    var saw_v2i64 = false;
    var saw_add = false;
    var saw_sub = false;
    var saw_mul = false;
    var saw_and = false;
    var saw_or = false;
    var saw_xor = false;
    var saw_shl = false;
    var saw_lshr = false;
    var saw_ashr = false;
    var saw_compare = false;
    var saw_select = false;
    var saw_sext = false;
    var saw_zext = false;
    var saw_trunc = false;
    var saw_safe_div = false;

    var seed: u64 = 1;
    while (seed <= 24) : (seed += 1) {
        const source = try generator.generate(alloc, seed, .{});
        defer alloc.free(source);

        var ctx = try ir.Context.init(alloc);
        defer ctx.deinit();
        _ = try parseAndVerify(&ctx, source);

        if (std.mem.indexOf(u8, source, "call.i64 @helper") != null) saw_call = true;
        if (std.mem.indexOf(u8, source, "brif ") != null) saw_branch = true;
        if (std.mem.indexOf(u8, source, ": i64, %") != null) saw_loop_params = true;
        if (std.mem.indexOf(u8, source, "ptradd %") != null and std.mem.indexOf(u8, source, "alloca.i64 8") != null) {
            saw_loop_memory = true;
        }
        if (std.mem.indexOf(u8, source, "alloca.i64, align 8") != null and
            std.mem.indexOf(u8, source, "store.i64") != null and
            std.mem.indexOf(u8, source, "load.i64") != null)
        {
            saw_scalar_memory = true;
        }
        if (std.mem.indexOf(u8, source, "alloca.v4xi32") != null and
            std.mem.indexOf(u8, source, "splat.v4xi32") != null and
            std.mem.indexOf(u8, source, "insert.") != null and
            std.mem.indexOf(u8, source, "shuffle.v4xi32") != null and
            std.mem.indexOf(u8, source, "extract.") != null and
            std.mem.indexOf(u8, source, "store.v4xi32") != null and
            std.mem.indexOf(u8, source, "load.v4xi32") != null)
        {
            saw_v4i32 = true;
        }
        if (std.mem.indexOf(u8, source, "alloca.v2xi64") != null and
            std.mem.indexOf(u8, source, "splat.v2xi64") != null and
            std.mem.indexOf(u8, source, "shuffle.v2xi64") != null and
            std.mem.indexOf(u8, source, "store.v2xi64") != null and
            std.mem.indexOf(u8, source, "load.v2xi64") != null)
        {
            saw_v2i64 = true;
        }
        if (std.mem.indexOf(u8, source, "add.") != null) saw_add = true;
        if (std.mem.indexOf(u8, source, "sub.") != null) saw_sub = true;
        if (std.mem.indexOf(u8, source, "mul.") != null) saw_mul = true;
        if (std.mem.indexOf(u8, source, "and.") != null) saw_and = true;
        if (std.mem.indexOf(u8, source, "or.") != null) saw_or = true;
        if (std.mem.indexOf(u8, source, "xor.") != null) saw_xor = true;
        if (std.mem.indexOf(u8, source, "shl.") != null) saw_shl = true;
        if (std.mem.indexOf(u8, source, "lshr.") != null) saw_lshr = true;
        if (std.mem.indexOf(u8, source, "ashr.") != null) saw_ashr = true;
        if (std.mem.indexOf(u8, source, "icmp.") != null) saw_compare = true;
        if (std.mem.indexOf(u8, source, "select ") != null) saw_select = true;
        if (std.mem.indexOf(u8, source, "sext.") != null) saw_sext = true;
        if (std.mem.indexOf(u8, source, "zext.") != null) saw_zext = true;
        if (std.mem.indexOf(u8, source, "trunc.") != null) saw_trunc = true;
        if (std.mem.indexOf(u8, source, ".safe.") != null) saw_safe_div = true;
    }

    try std.testing.expect(saw_call);
    try std.testing.expect(saw_branch);
    try std.testing.expect(saw_loop_params);
    try std.testing.expect(saw_loop_memory);
    try std.testing.expect(saw_scalar_memory);
    try std.testing.expect(saw_v4i32);
    try std.testing.expect(saw_v2i64);
    try std.testing.expect(saw_add);
    try std.testing.expect(saw_sub);
    try std.testing.expect(saw_mul);
    try std.testing.expect(saw_and);
    try std.testing.expect(saw_or);
    try std.testing.expect(saw_xor);
    try std.testing.expect(saw_shl);
    try std.testing.expect(saw_lshr);
    try std.testing.expect(saw_ashr);
    try std.testing.expect(saw_compare);
    try std.testing.expect(saw_select);
    try std.testing.expect(saw_sext);
    try std.testing.expect(saw_zext);
    try std.testing.expect(saw_trunc);
    try std.testing.expect(saw_safe_div);
}

const CallCounter = struct {
    calls: usize = 0,
};

fn containsBad(alloc_in: std.mem.Allocator, source: []const u8, state: *CallCounter) !bool {
    _ = alloc_in;
    state.calls += 1;
    return std.mem.indexOf(u8, source, "BAD") != null;
}

fn neverFails(alloc_in: std.mem.Allocator, source: []const u8, state: *CallCounter) !bool {
    _ = alloc_in;
    _ = source;
    state.calls += 1;
    return false;
}

fn requiresMarkers(alloc_in: std.mem.Allocator, source: []const u8, state: *CallCounter) !bool {
    _ = alloc_in;
    state.calls += 1;
    return std.mem.indexOf(u8, source, "BUG marker") != null and
        std.mem.indexOf(u8, source, "!!") != null and
        std.mem.indexOf(u8, source, "##") != null;
}

fn keepsFunctionAndRequired(alloc_in: std.mem.Allocator, source: []const u8, state: *CallCounter) !bool {
    _ = alloc_in;
    state.calls += 1;
    return std.mem.indexOf(u8, source, "required") != null and
        std.mem.indexOf(u8, source, "func @b") != null;
}

test "reducer removes filler while preserving the failing line" {
    const input =
        \\filler one
        \\filler two
        \\KEEP BAD LINE
        \\filler three
        \\filler four
        \\
    ;
    var state = CallCounter{};
    const reduced = try reducer.reduce(alloc, input, &state, containsBad);
    defer alloc.free(reduced);
    try std.testing.expect(std.mem.indexOf(u8, reduced, "KEEP BAD LINE") != null);
    try std.testing.expect(std.mem.indexOf(u8, reduced, "filler") == null);
    try std.testing.expect(reduced.len < input.len);
    try std.testing.expect(state.calls > 0);

    var state_again = CallCounter{};
    const repeated = try reducer.reduce(alloc, input, &state_again, containsBad);
    defer alloc.free(repeated);
    try std.testing.expectEqualStrings(reduced, repeated);
}

test "reducer preserves required lines and removes structural filler" {
    const input =
        \\func @a() -> void {
        \\  entry:
        \\    ret
        \\}
        \\func @b() -> void {
        \\  entry:
        \\    ret
        \\}
        \\required
        \\removable
        \\
    ;
    var state = CallCounter{};
    const reduced = try reducer.reduce(alloc, input, &state, keepsFunctionAndRequired);
    defer alloc.free(reduced);
    try std.testing.expect(std.mem.indexOf(u8, reduced, "func @a") == null);
    try std.testing.expect(std.mem.indexOf(u8, reduced, "func @b") != null);
    try std.testing.expect(std.mem.indexOf(u8, reduced, "required") != null);
    try std.testing.expect(std.mem.indexOf(u8, reduced, "removable") == null);
}

test "reducer handles original success empty input and bounded attempts" {
    const input = "unchanged one\nBAD marker\nunchanged two\n";
    var state = CallCounter{};
    const unchanged = try reducer.reduce(alloc, input, &state, neverFails);
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings(input, unchanged);
    try std.testing.expectEqual(@as(usize, 1), state.calls);

    var empty_state = CallCounter{};
    const empty = try reducer.reduce(alloc, "", &empty_state, containsBad);
    defer alloc.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);

    const markers =
        \\needed one !!
        \\removable a
        \\BUG marker
        \\removable b
        \\needed two ##
        \\
    ;
    var marker_state = CallCounter{};
    const marked = try reducer.reduce(alloc, markers, &marker_state, requiresMarkers);
    defer alloc.free(marked);
    try std.testing.expect(std.mem.indexOf(u8, marked, "BUG marker") != null);
    try std.testing.expect(std.mem.indexOf(u8, marked, "!!") != null);
    try std.testing.expect(std.mem.indexOf(u8, marked, "##") != null);
    try std.testing.expect(std.mem.indexOf(u8, marked, "removable") == null);

    const bounded_input =
        \\first filler
        \\keep BAD line
        \\second filler
        \\third filler
        \\fourth filler
        \\
    ;
    var bounded_state = CallCounter{};
    const bounded = try reducer.reduceWithLimit(alloc, bounded_input, &bounded_state, containsBad, 2);
    defer alloc.free(bounded);
    try std.testing.expect(bounded_state.calls <= 3);
    try std.testing.expect(bounded.len < bounded_input.len);
    try std.testing.expect(std.mem.indexOf(u8, bounded, "BAD") != null);
}
