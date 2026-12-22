const std = @import("std");
const encode = @import("riscv64_gen");

fn expectCode(enc: *encode.Encoder, expected: []const u8) !void {
    try std.testing.expectEqualSlices(u8, expected, enc.code.items);
    enc.code.clearRetainingCapacity();
}

test "riscv64 encoder golden bytes cover integer, memory, float, and RTZ forms" {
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
    try encode.encode_AUIPC(&enc, 10, 0);
    try expectCode(&enc, &.{ 0x17, 0x05, 0x00, 0x00 });
    try encode.encode_FADD32(&enc, 10, 11, 12);
    try expectCode(&enc, &.{ 0x53, 0xF5, 0xC5, 0x00 });
    try encode.encode_FADD64(&enc, 10, 11, 12);
    try expectCode(&enc, &.{ 0x53, 0xF5, 0xC5, 0x02 });
    try encode.encode_FSD(&enc, 10, 11, 8);
    try expectCode(&enc, &.{ 0x27, 0xB4, 0xA5, 0x00 });
    try encode.encode_FCVT_L_D_RTZ(&enc, 10, 10);
    try expectCode(&enc, &.{ 0x53, 0x15, 0x25, 0xC2 });
    try encode.encode_FCVT_W_S_RTZ(&enc, 10, 10);
    try expectCode(&enc, &.{ 0x53, 0x15, 0x05, 0xC0 });
    try encode.encode_EBREAK(&enc);
    try expectCode(&enc, &.{ 0x73, 0x00, 0x10, 0x00 });
}

test "riscv64 decoder round-trips every spec form including RTZ conversions" {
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
        const decoded = encode.decode(enc.code.items) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(id, decoded.inst);
        try std.testing.expectEqualStrings(encode.instDesc(id).name, decoded.name);
        try std.testing.expectEqual(@as(usize, 4), decoded.length);
        try encode.encodeDecoded(id, &enc2, decoded.operands[0..@as(usize, decoded.operand_count)]);
        try std.testing.expectEqualSlices(u8, enc.code.items, enc2.code.items);
    }

    enc.code.clearRetainingCapacity();
    try encode.encode_FCVT_W_S_RTZ(&enc, 10, 11);
    const decoded = encode.decode(enc.code.items) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(encode.InstId.FCVT_W_S_RTZ, decoded.inst);
    const dis = (try encode.disassemble(alloc, enc.code.items)) orelse return error.TestUnexpectedResult;
    defer alloc.free(dis);
    try std.testing.expectEqualStrings("fcvt.w.s a0, fa1, rtz", dis);
}
