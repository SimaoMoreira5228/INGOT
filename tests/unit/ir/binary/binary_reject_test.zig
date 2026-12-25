const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const types = @import("../../../../src/ir/types.zig");
const binary = @import("../../../../src/ir/binary/mod.zig");
const format = @import("../../../../src/ir/binary/format.zig");
const alloc = std.testing.allocator;
const binary_test = @import("binary_test.zig");
const buildRawModule = binary_test.buildRawModule;
const expectRawError = binary_test.expectRawError;

test "binary corrupt header and truncation" {
    var ctx = try ir.Context.init(alloc);
    defer ctx.deinit();

    const bytes = try buildRawModule(alloc, .{});
    defer alloc.free(bytes);

    try std.testing.expectError(error.UnexpectedEof, binary.decodeModule(alloc, &ctx, ""));
    try std.testing.expectError(error.UnexpectedEof, binary.decodeModule(alloc, &ctx, "IGB"));
    try std.testing.expectError(error.UnexpectedEof, binary.decodeModule(alloc, &ctx, "IGB\x00"));
    try std.testing.expectError(error.UnexpectedEof, binary.decodeModule(alloc, &ctx, bytes[0..7]));

    var cut: usize = 0;
    while (cut < bytes.len) : (cut += 1) {
        try std.testing.expectError(error.UnexpectedEof, binary.decodeModule(alloc, &ctx, bytes[0..cut]));
    }

    const bad_magic = try alloc.dupe(u8, bytes);
    defer alloc.free(bad_magic);
    bad_magic[0] = 'X';
    try std.testing.expectError(error.InvalidMagic, binary.decodeModule(alloc, &ctx, bad_magic));

    const bad_version = try alloc.dupe(u8, bytes);
    defer alloc.free(bad_version);
    bad_version[4] = 3;
    try std.testing.expectError(error.UnsupportedVersion, binary.decodeModule(alloc, &ctx, bad_version));

    const trailing = try alloc.alloc(u8, bytes.len + 1);
    defer alloc.free(trailing);
    @memcpy(trailing[0..bytes.len], bytes);
    trailing[bytes.len] = 0;
    try std.testing.expectError(error.TrailingData, binary.decodeModule(alloc, &ctx, trailing));
}

test "binary rejects unknown tags and invalid types" {
    const unknown_op = @as(u8, @intCast(@backingInt(ir.Op.fence) + 1));
    try expectRawError(error.InvalidOpTag, .{ .values = &.{.{ .op_tag = unknown_op }} });
    try expectRawError(error.InvalidExtraTag, .{ .values = &.{.{ .extra_tag = 200 }} });

    const bad_kind = [_]u8{ 9, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 };
    try expectRawError(error.InvalidTypeTag, .{ .values = &.{.{ .type_raw = &bad_kind }} });

    const zero_bits = [_]u8{ 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 };
    try expectRawError(error.InvalidType, .{ .values = &.{.{ .type_raw = &zero_bits }} });

    const zero_lanes = [_]u8{ 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try expectRawError(error.InvalidType, .{ .values = &.{.{ .type_raw = &zero_lanes }} });

    const vector_of_void = [_]u8{
        4, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0,
    };
    try expectRawError(error.InvalidType, .{ .values = &.{.{ .type_raw = &vector_of_void }} });

    const bad_cc = [_]u8{200};
    try expectRawError(error.InvalidCallingConvention, .{ .values = &.{.{ .op_tag = @backingInt(ir.Op.call), .extra_tag = 6, .extra_payload = &bad_cc }} });

    const bad_pred = [_]u8{200};
    try expectRawError(error.InvalidCmpPred, .{ .values = &.{.{ .extra_tag = 3, .extra_payload = &bad_pred }} });

    const bad_callee = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 200 };
    try expectRawError(error.InvalidCalleeTag, .{ .values = &.{.{ .op_tag = @backingInt(ir.Op.call), .extra_tag = 6, .extra_payload = &bad_callee }} });

    var type_writer = format.Writer.init(alloc);
    defer type_writer.deinit();
    var depth: usize = 0;
    while (depth < 100) : (depth += 1) {
        try type_writer.writeU8(4);
        try type_writer.writeU16(0);
        try type_writer.writeU32(1);
        try type_writer.writeBool(false);
        try type_writer.writeU32(0);
    }
    try type_writer.writeU8(1);
    try type_writer.writeU16(8);
    try type_writer.writeU32(1);
    try type_writer.writeBool(false);
    try type_writer.writeU32(0);
    const deep_type = try type_writer.toOwnedSlice();
    defer alloc.free(deep_type);
    try expectRawError(error.TypeTooDeep, .{ .values = &.{.{ .type_raw = deep_type }} });
}

test "binary rejects huge counts and invalid ids" {
    try expectRawError(error.CountExceedsInput, .{ .alias_count_override = std.math.maxInt(u32) });
    try expectRawError(error.CountExceedsInput, .{ .block_count_override = std.math.maxInt(u32) });
    try expectRawError(error.CountExceedsInput, .{ .value_count_override = std.math.maxInt(u32) });
    try expectRawError(error.CountExceedsInput, .{ .values = &.{.{ .operand_count_override = std.math.maxInt(u32) }} });

    try expectRawError(error.ValueIdOutOfRange, .{ .next_value_id = 0 });
    try expectRawError(error.BlockIdOutOfRange, .{ .blocks = &.{.{ .id = 1 }}, .next_block_id = 1 });
    try expectRawError(error.DuplicateValueId, .{ .values = &.{ .{}, .{} } });
    try expectRawError(error.DuplicateBlockId, .{ .blocks = &.{ .{}, .{} }, .next_block_id = 2 });
    try expectRawError(error.UnknownBlockId, .{ .entry_block_id = 9 });
    try expectRawError(error.UnknownBlockId, .{ .values = &.{.{ .block_id = 9 }} });
    try expectRawError(error.UnknownValueId, .{ .values = &.{.{ .operands = &.{9} }} });
    try expectRawError(error.UnknownValueId, .{ .blocks = &.{.{ .inst_ids = &.{9} }} });
}

test "binary rejects invalid edges" {
    const missing_arg = [_]u8{ 0, 0, 0, 0, 1, 0, 0, 0, 0 };
    try expectRawError(error.MissingEdgeArg, .{ .values = &.{.{ .op_tag = @backingInt(ir.Op.br), .extra_tag = 8, .extra_payload = &missing_arg }} });

    const unknown_block = [_]u8{ 99, 0, 0, 0, 0, 0, 0, 0 };
    try expectRawError(error.UnknownBlockId, .{ .values = &.{.{ .op_tag = @backingInt(ir.Op.br), .extra_tag = 8, .extra_payload = &unknown_block }} });

    const unknown_value = [_]u8{ 0, 0, 0, 0, 1, 0, 0, 0, 1, 55, 0, 0, 0 };
    try expectRawError(error.UnknownValueId, .{ .values = &.{.{ .op_tag = @backingInt(ir.Op.br), .extra_tag = 8, .extra_payload = &unknown_value }} });

    const bad_arg_tag = [_]u8{ 0, 0, 0, 0, 1, 0, 0, 0, 7 };
    try expectRawError(error.InvalidEdgeArgTag, .{ .values = &.{.{ .op_tag = @backingInt(ir.Op.br), .extra_tag = 8, .extra_payload = &bad_arg_tag }} });
}

test "binary rejects inconsistent block lists" {
    try expectRawError(error.InvalidBlockLink, .{ .blocks = &.{.{ .inst_ids = &.{0} }}, .values = &.{.{ .block_tag = 0 }} });
    try expectRawError(error.DuplicateInstructionReference, .{ .blocks = &.{.{ .inst_ids = &.{ 0, 0 } }}, .values = &.{.{ .operands = &.{} }} });
    try expectRawError(error.UnreferencedInstruction, .{ .blocks = &.{.{ .inst_ids = &.{} }} });
    try expectRawError(error.InvalidBlockInstruction, .{ .values = &.{.{ .op_tag = @backingInt(ir.Op.param), .name = "p" }} });
}
