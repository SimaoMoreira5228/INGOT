const std = @import("std");
const encode = @import("aarch64_gen");
const move_imm = @import("../../../../src/backend/aarch64/move_imm.zig");

const R = encode.Regs;
const Condition = encode.Condition;

fn expectCode(enc: *encode.Encoder, expected: []const u8) !void {
    try std.testing.expectEqualSlices(u8, expected, enc.code.items);
    enc.code.clearRetainingCapacity();
}

test "aarch64 encoder moves and integer operations" {
    var enc = encode.Encoder.init(std.testing.allocator);
    defer enc.deinit();

    try encode.encode_MOVZ64(&enc, R.x9, 0x1234, 16);
    try expectCode(&enc, &.{ 0x89, 0x46, 0xA2, 0xD2 });

    try encode.encode_MOVK64(&enc, R.x9, 0xABCD, 32);
    try expectCode(&enc, &.{ 0xA9, 0x79, 0xD5, 0xF2 });

    try move_imm.emit(&enc, R.x9, @bitCast(@as(i64, -5)));
    try expectCode(&enc, &.{ 0x89, 0x00, 0x80, 0x92 });

    try move_imm.emit(&enc, R.x9, 0x7FFF0000FFFF0000);
    try expectCode(&enc, &.{ 0xE9, 0xFF, 0xBF, 0xD2, 0xE9, 0xFF, 0xEF, 0xF2 });

    try encode.encode_ADD64ri(&enc, R.x9, R.x10, 0x123);
    try expectCode(&enc, &.{ 0x49, 0x8D, 0x04, 0x91 });

    try encode.encode_SUB64ri(&enc, R.x9, R.x10, 0x123);
    try expectCode(&enc, &.{ 0x49, 0x8D, 0x04, 0xD1 });

    try encode.encode_ADD64riLsl12(&enc, R.x9, R.x10, 1);
    try expectCode(&enc, &.{ 0x49, 0x05, 0x40, 0x91 });

    try encode.encode_SUB64riLsl12(&enc, R.x9, R.x10, 1);
    try expectCode(&enc, &.{ 0x49, 0x05, 0x40, 0xD1 });

    try encode.encode_AND64bitmask(&enc, R.x30, R.x30, 59, 58);
    try expectCode(&enc, &.{ 0xDE, 0xEB, 0x7B, 0x92 });

    try encode.encode_AND64bitmask(&enc, R.x30, R.x30, 58, 57);
    try expectCode(&enc, &.{ 0xDE, 0xE7, 0x7A, 0x92 });

    try encode.encode_ADD64rr(&enc, R.x9, R.x10, R.x11);
    try expectCode(&enc, &.{ 0x49, 0x01, 0x0B, 0x8B });

    try encode.encode_SUB32rr(&enc, R.x9, R.x10, R.x11);
    try expectCode(&enc, &.{ 0x49, 0x01, 0x0B, 0x4B });

    try encode.encode_AND64rr(&enc, R.x9, R.x10, R.x11);
    try expectCode(&enc, &.{ 0x49, 0x01, 0x0B, 0x8A });

    try encode.encode_ORR32rr(&enc, R.x9, R.x10, R.x11);
    try expectCode(&enc, &.{ 0x49, 0x01, 0x0B, 0x2A });

    try encode.encode_EOR64rr(&enc, R.x9, R.x10, R.x11);
    try expectCode(&enc, &.{ 0x49, 0x01, 0x0B, 0xCA });

    try encode.encode_MUL64rr(&enc, R.x9, R.x10, R.x11);
    try expectCode(&enc, &.{ 0x49, 0x7D, 0x0B, 0x9B });

    try encode.encode_SDIV32rr(&enc, R.x9, R.x10, R.x11);
    try expectCode(&enc, &.{ 0x49, 0x0D, 0xCB, 0x1A });

    try encode.encode_UDIV64rr(&enc, R.x9, R.x10, R.x11);
    try expectCode(&enc, &.{ 0x49, 0x09, 0xCB, 0x9A });

    try encode.encode_MSUB64rr(&enc, R.x9, R.x10, R.x11, R.x12);
    try expectCode(&enc, &.{ 0x49, 0xB1, 0x0B, 0x9B });

    try encode.encode_LSL64rr(&enc, R.x9, R.x10, R.x11);
    try expectCode(&enc, &.{ 0x49, 0x21, 0xCB, 0x9A });

    try encode.encode_LSR32rr(&enc, R.x9, R.x10, R.x11);
    try expectCode(&enc, &.{ 0x49, 0x25, 0xCB, 0x1A });

    try encode.encode_ASR64rr(&enc, R.x9, R.x10, R.x11);
    try expectCode(&enc, &.{ 0x49, 0x29, 0xCB, 0x9A });
}

test "aarch64 encoder extensions, comparisons, memory, and branches" {
    var enc = encode.Encoder.init(std.testing.allocator);
    defer enc.deinit();

    try encode.encode_UBFM32(&enc, R.x9, R.x10, 0, 7);
    try expectCode(&enc, &.{ 0x49, 0x1D, 0x00, 0x53 });

    try encode.encode_SBFM64(&enc, R.x9, R.x10, 0, 7);
    try expectCode(&enc, &.{ 0x49, 0x1D, 0x40, 0x93 });

    try encode.encode_CMP64rr(&enc, R.x9, R.x10);
    try expectCode(&enc, &.{ 0x3F, 0x01, 0x0A, 0xEB });

    try encode.encode_CSET64(&enc, R.x9, encode.invertCondition(.lt));
    try expectCode(&enc, &.{ 0xE9, 0xA7, 0x9F, 0x9A });

    try encode.encode_CSEL64rr(&enc, R.x9, R.x10, R.x11, .ne);
    try expectCode(&enc, &.{ 0x49, 0x11, 0x8B, 0x9A });

    try encode.encode_LDR64rt(&enc, R.x9, R.sp, 16);
    try expectCode(&enc, &.{ 0xE9, 0x0B, 0x40, 0xF9 });

    try encode.encode_STR32rt(&enc, R.x9, R.x10, 0);
    try expectCode(&enc, &.{ 0x49, 0x01, 0x00, 0xB9 });

    try encode.encode_LDR16rt(&enc, R.x9, R.x10, 0);
    try expectCode(&enc, &.{ 0x49, 0x01, 0x40, 0x79 });

    try encode.encode_STR8rt(&enc, R.x9, R.x10, 0);
    try expectCode(&enc, &.{ 0x49, 0x01, 0x00, 0x39 });

    try encode.encode_LDRDrt(&enc, 0, R.x10, 0);
    try expectCode(&enc, &.{ 0x40, 0x01, 0x40, 0xFD });

    try encode.encode_STRSrt(&enc, 0, R.sp, 4);
    try expectCode(&enc, &.{ 0xE0, 0x07, 0x00, 0xBD });

    try encode.encode_LDRQrt(&enc, 0, R.x10, 16);
    try expectCode(&enc, &.{ 0x40, 0x05, 0xC0, 0x3D });

    try encode.encode_STRQrt(&enc, 0, R.sp, 16);
    try expectCode(&enc, &.{ 0xE0, 0x07, 0x80, 0x3D });

    try encode.encode_STP64pre(&enc, R.x29, R.x30, R.sp, -16);
    try expectCode(&enc, &.{ 0xFD, 0x7B, 0xBF, 0xA9 });

    try encode.encode_LDP64post(&enc, R.x29, R.x30, R.sp, 16);
    try expectCode(&enc, &.{ 0xFD, 0x7B, 0xC1, 0xA8 });

    try encode.encode_RET(&enc);
    try expectCode(&enc, &.{ 0xC0, 0x03, 0x5F, 0xD6 });

    try encode.encode_BRK(&enc, 0x1234);
    try expectCode(&enc, &.{ 0x80, 0x46, 0x22, 0xD4 });

    try encode.encode_BTI(&enc);
    try expectCode(&enc, &.{ 0x5F, 0x24, 0x03, 0xD5 });

    try encode.encode_PACIASP(&enc);
    try expectCode(&enc, &.{ 0x3F, 0x23, 0x03, 0xD5 });

    try encode.encode_AUTIASP(&enc);
    try expectCode(&enc, &.{ 0xBF, 0x23, 0x03, 0xD5 });

    try encode.encode_B(&enc, 0);
    try expectCode(&enc, &.{ 0x00, 0x00, 0x00, 0x14 });

    try encode.encode_BL(&enc, 0);
    try expectCode(&enc, &.{ 0x00, 0x00, 0x00, 0x94 });

    try encode.encode_BCC(&enc, .eq, 0);
    try expectCode(&enc, &.{ 0x00, 0x00, 0x00, 0x54 });

    try encode.encode_CBZ(&enc, R.x9, 0);
    try expectCode(&enc, &.{ 0x09, 0x00, 0x00, 0xB4 });

    try encode.encode_CBNZ(&enc, R.x9, 0);
    try expectCode(&enc, &.{ 0x09, 0x00, 0x00, 0xB5 });

    try encode.encode_ADRP(&enc, R.x9, 0, 0);
    try expectCode(&enc, &.{ 0x09, 0x00, 0x00, 0x90 });

    try encode.encode_ADD64ri(&enc, R.x9, R.x9, 0);
    try expectCode(&enc, &.{ 0x29, 0x01, 0x00, 0x91 });

    try encode.encode_BLR(&enc, R.x9);
    try expectCode(&enc, &.{ 0x20, 0x01, 0x3F, 0xD6 });

    try encode.encode_BR(&enc, R.x9);
    try expectCode(&enc, &.{ 0x20, 0x01, 0x1F, 0xD6 });
}

test "aarch64 encoder floating point instructions" {
    var enc = encode.Encoder.init(std.testing.allocator);
    defer enc.deinit();

    try encode.encode_FADD32rr(&enc, 0, 1, 2);
    try expectCode(&enc, &.{ 0x20, 0x28, 0x22, 0x1E });

    try encode.encode_FSUB64rr(&enc, 0, 1, 2);
    try expectCode(&enc, &.{ 0x20, 0x38, 0x62, 0x1E });

    try encode.encode_FMUL32rr(&enc, 0, 1, 2);
    try expectCode(&enc, &.{ 0x20, 0x08, 0x22, 0x1E });

    try encode.encode_FDIV64rr(&enc, 0, 1, 2);
    try expectCode(&enc, &.{ 0x20, 0x18, 0x62, 0x1E });

    try encode.encode_FNEG32(&enc, 0, 1);
    try expectCode(&enc, &.{ 0x20, 0x40, 0x21, 0x1E });

    try encode.encode_FABS64(&enc, 0, 1);
    try expectCode(&enc, &.{ 0x20, 0xC0, 0x60, 0x1E });

    try encode.encode_FCMP32(&enc, 0, 1);
    try expectCode(&enc, &.{ 0x00, 0x20, 0x21, 0x1E });

    try encode.encode_FCMP64(&enc, 0, 1);
    try expectCode(&enc, &.{ 0x00, 0x20, 0x61, 0x1E });

    try encode.encode_SCVTF32(&enc, 0, R.x9);
    try expectCode(&enc, &.{ 0x20, 0x01, 0x22, 0x9E });

    try encode.encode_UCVTF64(&enc, 0, R.x9);
    try expectCode(&enc, &.{ 0x20, 0x01, 0x63, 0x9E });

    try encode.encode_FCVTZSS(&enc, R.x9, 0);
    try expectCode(&enc, &.{ 0x09, 0x00, 0x38, 0x9E });

    try encode.encode_FCVTZUD(&enc, R.x9, 0);
    try expectCode(&enc, &.{ 0x09, 0x00, 0x79, 0x9E });

    try encode.encode_FCVTS2D(&enc, 0, 1);
    try expectCode(&enc, &.{ 0x20, 0xC0, 0x22, 0x1E });

    try encode.encode_FCVTD2S(&enc, 0, 1);
    try expectCode(&enc, &.{ 0x20, 0x40, 0x62, 0x1E });

    try encode.encode_FMOVSGpr(&enc, 0, R.x9);
    try expectCode(&enc, &.{ 0x20, 0x01, 0x27, 0x1E });

    try encode.encode_FMOVGprS(&enc, R.x9, 0);
    try expectCode(&enc, &.{ 0x09, 0x00, 0x26, 0x1E });

    try encode.encode_FMOVDGpr(&enc, 0, R.x9);
    try expectCode(&enc, &.{ 0x20, 0x01, 0x67, 0x9E });

    try encode.encode_FMOVGprD(&enc, R.x9, 0);
    try expectCode(&enc, &.{ 0x09, 0x00, 0x66, 0x9E });
}

test "aarch64 encoder pads functions with nops" {
    var enc = encode.Encoder.init(std.testing.allocator);
    defer enc.deinit();

    try encode.encode_RET(&enc);
    try encode.padTo(&enc, 16);
    try std.testing.expectEqual(@as(usize, 16), enc.code.items.len);
    try std.testing.expectEqualSlices(u8, &.{ 0xC0, 0x03, 0x5F, 0xD6 }, enc.code.items[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0x1F, 0x20, 0x03, 0xD5 }, enc.code.items[4..8]);
}

test "aarch64 generated decoder round-trips every spec form" {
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

test "aarch64 generated decoder disassembles operands" {
    const alloc = std.testing.allocator;
    var enc = encode.Encoder.init(alloc);
    defer enc.deinit();
    try encode.encode_LDR64rt(&enc, R.x9, R.sp, 16);
    const decoded = encode.decode(enc.code.items) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(encode.InstId.LDR64rt, decoded.inst);
    try std.testing.expectEqual(@as(u8, 9), decoded.operands[0].reg);
    try std.testing.expectEqual(@as(u8, 31), decoded.operands[1].reg);
    try std.testing.expectEqual(@as(i64, 16), decoded.operands[2].imm);
    const text = (try encode.disassemble(alloc, enc.code.items)) orelse return error.TestUnexpectedResult;
    defer alloc.free(text);
    try std.testing.expectEqualStrings("ldr x9, [sp, #16]", text);

    enc.code.clearRetainingCapacity();
    try encode.encode_FSUB64rr(&enc, 0, 1, 2);
    const fdec = encode.decode(enc.code.items) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(encode.InstId.FSUB64rr, fdec.inst);
    const ftext = (try encode.disassemble(alloc, enc.code.items)) orelse return error.TestUnexpectedResult;
    defer alloc.free(ftext);
    try std.testing.expectEqualStrings("fsub d0, d1, d2", ftext);
    try std.testing.expect(encode.decode(&.{ 0x00, 0x00, 0x00 }) == null);
}

test "aarch64 generated disassembler emits canonical syntax" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { bytes: []const u8, text: []const u8 }{
        .{ .bytes = &.{ 0x83, 0x00, 0x05, 0x8b }, .text = "add x3, x4, x5" },
        .{ .bytes = &.{ 0x83, 0x04, 0x00, 0x91 }, .text = "add x3, x4, #1" },
        .{ .bytes = &.{ 0x83, 0x04, 0x40, 0x91 }, .text = "add x3, x4, #1, lsl #12" },
        .{ .bytes = &.{ 0x83, 0x04, 0x40, 0xf9 }, .text = "ldr x3, [x4, #8]" },
        .{ .bytes = &.{ 0x83, 0x00, 0x40, 0xf9 }, .text = "ldr x3, [x4]" },
        .{ .bytes = &.{ 0xfd, 0x7b, 0xbf, 0xa9 }, .text = "stp x29, x30, [sp, #-16]!" },
        .{ .bytes = &.{ 0x23, 0x00, 0x00, 0xb0 }, .text = "adrp x3, #20480" },
        .{ .bytes = &.{ 0x21, 0x00, 0x00, 0x54 }, .text = "b.ne #4" },
        .{ .bytes = &.{ 0xe3, 0x17, 0x9f, 0x9a }, .text = "cset x3, eq" },
        .{ .bytes = &.{ 0x23, 0x00, 0xa0, 0xd2 }, .text = "mov x3, #65536" },
        .{ .bytes = &.{ 0x83, 0x04, 0x41, 0x92 }, .text = "and x3, x4, #0x8000000000000001" },
        .{ .bytes = &.{ 0x83, 0x04, 0x41, 0x93 }, .text = "sbfx x3, x4, #1, #1" },
        .{ .bytes = &.{ 0x83, 0x04, 0xc0, 0x3d }, .text = "ldr q3, [x4, #16]" },
        .{ .bytes = &.{ 0x01, 0x00, 0x00, 0x14 }, .text = "b #4" },
    };
    for (cases) |item| {
        const text = (try encode.disassemble(alloc, item.bytes)) orelse return error.TestUnexpectedResult;
        defer alloc.free(text);
        try std.testing.expectEqualStrings(item.text, text);
    }
}

test "aarch64 generated isel patterns and metadata" {
    var matches: [16]encode.Match = undefined;
    const add_count = encode.matchOp(&matches, "add.i64", 2);
    try std.testing.expect(add_count > 0);
    try std.testing.expectEqual(encode.InstId.ADD64rr, matches[0].inst);
    const load_count = encode.matchOp(&matches, "load.i64", 1);
    try std.testing.expect(load_count > 0);
    try std.testing.expectEqual(encode.InstId.LDR64rt, matches[0].inst);
    const store_count = encode.matchOp(&matches, "store.i64", 2);
    try std.testing.expect(store_count > 0);
    try std.testing.expectEqual(encode.InstId.STR64rt, matches[0].inst);
    const select_count = encode.matchOp(&matches, "select.i64", 3);
    try std.testing.expect(select_count > 0);
    try std.testing.expectEqual(encode.InstId.CSEL64rr, matches[0].inst);
    const ret_count = encode.matchOp(&matches, "ret", 0);
    try std.testing.expect(ret_count > 0);
    try std.testing.expectEqual(encode.InstId.RET, matches[0].inst);

    const leaf = encode.Query{ .int = 1 };
    const args = [_]encode.Query{ leaf, leaf };
    const tree = encode.Query{ .op = .{ .name = "add.i64", .args = &args } };
    const tree_count = encode.matchTree(&matches, &tree);
    try std.testing.expect(tree_count > 0);
    try std.testing.expectEqual(encode.InstId.ADD64rr, matches[0].inst);

    try std.testing.expectEqual(@as(u5, 31), encode.Regs.xzr);
    try std.testing.expectEqual(@as(u5, 31), encode.Regs.sp);
    try std.testing.expect(encode.regclasses[0].caller.len > 0);
    try std.testing.expect(encode.regclasses[0].callee.len > 0);
}
