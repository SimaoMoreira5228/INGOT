const std = @import("std");
const ir = @import("../../../src/ir/mod.zig");
const text = @import("../../../src/ir/text/mod.zig");
const binary = @import("../../../src/ir/binary/mod.zig");
const verifier = @import("../../../src/ir/verifier.zig");
const object = @import("../../../src/emit/mod.zig");
const generator = @import("../../../tools/igfuzz/generator.zig");

const alloc = std.testing.allocator;
const sum_source = @embedFile("../../ir/sum.ig");
const fact_source = @embedFile("../../ir/fact.ig");
const globals_source = @embedFile("../../ir/globals.ig");

const Target = struct {
    arch: object.Arch,
    format: object.ObjectFormat,
};

fn parseFresh(ctx: *ir.Context, source: []const u8) !*ir.Module {
    const module = try text.parseModule(alloc, ctx, source);
    try verifier.verifyModule(alloc, module);
    return module;
}

fn emitFresh(source: []const u8, target: Target, opt_level: u8) ![]u8 {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseFresh(&ctx, source);
    return try object.emitObjectBytesForArchFormat(
        alloc,
        module,
        .{ .opt_level = opt_level },
        target.arch,
        target.format,
    );
}

fn encodeFresh(source: []const u8) ![]u8 {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseFresh(&ctx, source);
    return try binary.encodeModule(alloc, module);
}

fn decodeAndReencode(bytes: []const u8) ![]u8 {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try binary.decodeModule(alloc, &ctx, bytes);
    try verifier.verifyModule(alloc, module);
    return try binary.encodeModule(alloc, module);
}

fn printFresh(source: []const u8) ![]u8 {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();
    const module = try parseFresh(&ctx, source);
    return try text.printModule(alloc, module);
}

test "object emission is deterministic across fresh compilations" {
    const programs = [_][]const u8{ sum_source, fact_source, globals_source };
    const targets = [_]Target{
        .{ .arch = .x86_64, .format = .elf },
        .{ .arch = .aarch64, .format = .elf },
        .{ .arch = .riscv64, .format = .elf },
        .{ .arch = .x86_64, .format = .coff },
    };

    for (programs) |source| {
        for (targets) |target| {
            for ([_]u8{ 0, 1, 2, 3 }) |opt_level| {
                const first = try emitFresh(source, target, opt_level);
                defer alloc.free(first);
                const second = try emitFresh(source, target, opt_level);
                defer alloc.free(second);
                try std.testing.expectEqualSlices(u8, first, second);
            }
        }
    }
}

test "generated fuzz module emits deterministic x86_64 objects" {
    const source = try generator.generate(alloc, 37, .{});
    defer alloc.free(source);
    const targets = [_]Target{
        .{ .arch = .x86_64, .format = .elf },
        .{ .arch = .x86_64, .format = .coff },
    };

    for (targets) |target| {
        for ([_]u8{ 0, 1, 2, 3 }) |opt_level| {
            const first = try emitFresh(source, target, opt_level);
            defer alloc.free(first);
            const second = try emitFresh(source, target, opt_level);
            defer alloc.free(second);
            try std.testing.expectEqualSlices(u8, first, second);
        }
    }
}

test "binary and text IR encoding are deterministic across contexts" {
    const generated = try generator.generate(alloc, 59, .{});
    defer alloc.free(generated);
    const programs = [_][]const u8{ sum_source, fact_source, globals_source, generated };

    for (programs) |source| {
        const first = try encodeFresh(source);
        defer alloc.free(first);
        const second = try encodeFresh(source);
        defer alloc.free(second);
        try std.testing.expectEqualSlices(u8, first, second);

        const roundtrip = try decodeAndReencode(first);
        defer alloc.free(roundtrip);
        try std.testing.expectEqualSlices(u8, first, roundtrip);

        const printed_first = try printFresh(source);
        defer alloc.free(printed_first);
        const printed_second = try printFresh(source);
        defer alloc.free(printed_second);
        try std.testing.expectEqualStrings(printed_first, printed_second);
    }
}
