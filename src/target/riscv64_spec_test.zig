const std = @import("std");
const encode = @import("riscv64_gen");

fn expectCode(enc: *encode.Encoder, expected: []const u8) !void {
    try std.testing.expectEqualSlices(u8, expected, enc.code.items);
    enc.code.clearRetainingCapacity();
}

test "riscv64 encoder produces RV64IMFD encodings" {
    var enc = encode.Encoder.init(std.testing.allocator);
    defer enc.deinit();

    try encode.encode_ADD(&enc, 10, 11, 12);
    try expectCode(&enc, &.{ 0x33, 0x85, 0xC5, 0x00 });

    try encode.encode_ADDI(&enc, 10, 11, -5);
    try expectCode(&enc, &.{ 0x13, 0x85, 0xB5, 0xFF });

    try encode.encode_LD(&enc, 10, 11, 8);
    try expectCode(&enc, &.{ 0x03, 0xB5, 0x85, 0x00 });

    try encode.encode_SD(&enc, 10, 11, -8);
    try expectCode(&enc, &.{ 0x23, 0xBC, 0xA5, 0xFE });

    try encode.encode_LUI(&enc, 10, 74565);
    try expectCode(&enc, &.{ 0x37, 0x55, 0x34, 0x12 });

    try encode.encode_FADD32(&enc, 10, 11, 12);
    try expectCode(&enc, &.{ 0x53, 0xF5, 0xC5, 0x00 });

    try encode.encode_FADD64(&enc, 10, 11, 12);
    try expectCode(&enc, &.{ 0x53, 0xF5, 0xC5, 0x02 });

    try encode.encode_FSD(&enc, 10, 11, 8);
    try expectCode(&enc, &.{ 0x27, 0xB4, 0xA5, 0x00 });

    try encode.encode_EBREAK(&enc);
    try expectCode(&enc, &.{ 0x73, 0x00, 0x10, 0x00 });
}

test "riscv64 encoder validates immediates and encodings" {
    var enc = encode.Encoder.init(std.testing.allocator);
    defer enc.deinit();

    try std.testing.expectError(error.InvalidImmediate, encode.encode_ADDI(&enc, 10, 11, 2048));
    try std.testing.expectError(error.InvalidImmediate, encode.encode_BEQ(&enc, 10, 11, 1));
    try std.testing.expectError(error.InvalidImmediate, encode.encode_JAL(&enc, 1, 1));

    try encode.encode_BEQ(&enc, 10, 11, 16);
    try expectCode(&enc, &.{ 0x63, 0x08, 0xB5, 0x00 });

    try encode.encode_JAL(&enc, 1, 16);
    try expectCode(&enc, &.{ 0xEF, 0x00, 0x00, 0x01 });

    try encode.encode_JALR(&enc, 1, 10, 0);
    try expectCode(&enc, &.{ 0xE7, 0x00, 0x05, 0x00 });
}

test "riscv64 generated decoder round-trips every spec form" {
    const alloc = std.testing.allocator;
    var enc = encode.Encoder.init(alloc);
    defer enc.deinit();
    var enc2 = encode.Encoder.init(alloc);
    defer enc2.deinit();

    var i: usize = 0;
    while (i < encode.inst_count) : (i += 1) {
        const id: encode.InstId = @fromBackingInt(@intCast(i));
        enc.code.clearRetainingCapacity();
        enc2.code.clearRetainingCapacity();
        try encode.encodeSample(id, &enc);
        const decoded = encode.decode(enc.code.items) orelse {
            std.debug.print("decode failed for {s}: {x}\n", .{ encode.instDesc(id).name, enc.code.items });
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqual(id, decoded.inst);
        try std.testing.expectEqualStrings(encode.instDesc(id).name, decoded.name);
        try std.testing.expectEqual(@as(usize, 4), decoded.length);
        try encode.encodeDecoded(id, &enc2, decoded.operands[0..@as(usize, decoded.operand_count)]);
        try std.testing.expectEqualSlices(u8, enc.code.items, enc2.code.items);
        const dis = (try encode.disassemble(alloc, enc.code.items)) orelse return error.TestUnexpectedResult;
        try std.testing.expect(dis.len > 0);
        alloc.free(dis);
    }
}

test "riscv64 generated disassembler emits canonical syntax" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { bytes: []const u8, text: []const u8 }{
        .{ .bytes = &.{ 0x33, 0x85, 0xC5, 0x00 }, .text = "add a0, a1, a2" },
        .{ .bytes = &.{ 0x13, 0x85, 0xB5, 0xFF }, .text = "addi a0, a1, -5" },
        .{ .bytes = &.{ 0x03, 0xB5, 0x85, 0x00 }, .text = "ld a0, 8(a1)" },
        .{ .bytes = &.{ 0x23, 0xBC, 0xA5, 0xFE }, .text = "sd a0, -8(a1)" },
        .{ .bytes = &.{ 0x37, 0x55, 0x34, 0x12 }, .text = "lui a0, 74565" },
        .{ .bytes = &.{ 0x53, 0xF5, 0xC5, 0x00 }, .text = "fadd.s fa0, fa1, fa2" },
        .{ .bytes = &.{ 0x53, 0xA5, 0xB5, 0x22 }, .text = "fabs.d fa0, fa1" },
        .{ .bytes = &.{ 0x53, 0x95, 0xB5, 0x20 }, .text = "fneg.s fa0, fa1" },
        .{ .bytes = &.{ 0x53, 0xF5, 0x05, 0xC0 }, .text = "fcvt.w.s a0, fa1" },
        .{ .bytes = &.{ 0x53, 0x85, 0x05, 0xE0 }, .text = "fmv.x.w a0, fa1" },
        .{ .bytes = &.{ 0x63, 0x08, 0xB5, 0x00 }, .text = "beq a0, a1, 16" },
        .{ .bytes = &.{ 0x67, 0x80, 0x00, 0x00 }, .text = "ret" },
        .{ .bytes = &.{ 0x73, 0x00, 0x10, 0x00 }, .text = "ebreak" },
        .{ .bytes = &.{ 0x13, 0x00, 0x00, 0x00 }, .text = "nop" },
    };
    for (cases) |item| {
        const text = (try encode.disassemble(alloc, item.bytes)) orelse return error.TestUnexpectedResult;
        defer alloc.free(text);
        try std.testing.expectEqualStrings(item.text, text);
    }
}

test "riscv64 generated isel patterns and metadata" {
    var matches: [16]encode.Match = undefined;
    const add_count = encode.matchOp(&matches, "add.i64", 2);
    try std.testing.expect(add_count > 0);
    try std.testing.expectEqual(encode.InstId.ADD, matches[0].inst);
    const load_count = encode.matchOp(&matches, "load.i64", 1);
    try std.testing.expect(load_count > 0);
    try std.testing.expectEqual(encode.InstId.LD, matches[0].inst);
    const store_count = encode.matchOp(&matches, "store.i64", 2);
    try std.testing.expect(store_count > 0);
    try std.testing.expectEqual(encode.InstId.SD, matches[0].inst);
    const ret_count = encode.matchOp(&matches, "ret", 0);
    try std.testing.expect(ret_count > 0);
    try std.testing.expectEqual(encode.InstId.RET, matches[0].inst);

    try std.testing.expectEqual(@as(u5, 10), encode.Regs.a0);
    try std.testing.expectEqual(@as(u5, 10), encode.Regs.x10);
    try std.testing.expectEqual(@as(u5, 2), encode.Regs.sp);
    try std.testing.expectEqual(@as(u5, 1), encode.Regs.ra);
    try std.testing.expectEqual(@as(u5, 10), encode.FRegs.fa0);
    try std.testing.expectEqual(@as(u5, 10), encode.FRegs.f10);
    try std.testing.expectEqual(@as(u5, 16), encode.FRegs.f16);
    try std.testing.expect(encode.regclasses[0].caller.len > 0);
    try std.testing.expect(encode.regclasses[0].callee.len > 0);
}
