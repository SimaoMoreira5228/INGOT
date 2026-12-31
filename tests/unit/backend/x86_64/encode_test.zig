const std = @import("std");
const encode = @import("x86_64_gen");

fn expectCode(enc: *encode.Encoder, expected: []const u8) !void {
    try std.testing.expectEqualSlices(u8, expected, enc.code.items);
    enc.code.clearRetainingCapacity();
}

test "x86 generated encoder golden bytes" {
    var enc = encode.Encoder.init(std.testing.allocator);
    defer enc.deinit();

    try encode.encode_MOV64rr(&enc, .rax, .rcx);
    try expectCode(&enc, &.{ 0x48, 0x89, 0xC8 });
    try encode.encode_MOV64rr(&enc, .r10, .r11);
    try expectCode(&enc, &.{ 0x4D, 0x89, 0xDA });
    try encode.encode_MOV64ri(&enc, .r10, 0x1122334455667788);
    try expectCode(&enc, &.{ 0x49, 0xBA, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11 });
    try encode.encode_ADD64rr(&enc, .rax, .rcx);
    try expectCode(&enc, &.{ 0x48, 0x01, 0xC8 });
    try encode.encode_IMUL64rr(&enc, .rax, .rcx);
    try expectCode(&enc, &.{ 0x48, 0x0F, 0xAF, 0xC1 });
    try encode.encode_CMP64rr(&enc, .rax, .rcx);
    try expectCode(&enc, &.{ 0x48, 0x39, 0xC8 });
    try encode.encode_ADD64ri8(&enc, .rax, -5);
    try expectCode(&enc, &.{ 0x48, 0x83, 0xC0, 0xFB });
    try encode.encode_SUB64ri8(&enc, .rsp, 16);
    try expectCode(&enc, &.{ 0x48, 0x83, 0xEC, 0x10 });
    try encode.encode_MOV64rm(&enc, .rax, .{ .base = .rbx, .disp = 8 });
    try expectCode(&enc, &.{ 0x48, 0x8B, 0x43, 0x08 });
    try encode.encode_MOV64rm(&enc, .r10, .{ .base = .r12, .index = .r13, .scale = 8, .disp = 32 });
    try expectCode(&enc, &.{ 0x4F, 0x8B, 0x54, 0xEC, 0x20 });
    try encode.encode_MOV64mr(&enc, .rcx, .{ .base = .rbp, .disp = -8 });
    try expectCode(&enc, &.{ 0x48, 0x89, 0x4D, 0xF8 });
    try encode.encode_MOV8mr(&enc, .r11, .{ .base = .r10, .disp = 3 });
    try expectCode(&enc, &.{ 0x45, 0x88, 0x5A, 0x03 });
    try encode.encode_MOVZX32r8(&enc, .rax, .rcx);
    try expectCode(&enc, &.{ 0x0F, 0xB6, 0xC1 });
    try encode.encode_SETccReg(&enc, .e, .rax);
    try expectCode(&enc, &.{ 0x0F, 0x94, 0xC0 });
    try encode.encode_SETccReg(&enc, .ne, .r10);
    try expectCode(&enc, &.{ 0x41, 0x0F, 0x95, 0xC2 });
    try encode.encode_JCCrel32(&enc, .e, 7);
    try expectCode(&enc, &.{ 0x0F, 0x84, 0x07, 0x00, 0x00, 0x00 });
    try encode.encode_CALLrel32(&enc, 0x11223344);
    try expectCode(&enc, &.{ 0xE8, 0x44, 0x33, 0x22, 0x11 });
    try encode.encode_LEA64rip(&enc, .rax, 0);
    try expectCode(&enc, &.{ 0x48, 0x8D, 0x05, 0x00, 0x00, 0x00, 0x00 });
    try encode.encode_MOVSSrm(&enc, 9, .{ .base = .r10, .disp = 4 });
    try expectCode(&enc, &.{ 0xF3, 0x45, 0x0F, 0x10, 0x4A, 0x04 });
    try encode.encode_UCOMISDrr(&enc, 9, 10);
    try expectCode(&enc, &.{ 0x66, 0x45, 0x0F, 0x2E, 0xCA });
    try encode.encode_CVTSI2SS64(&enc, 9, .r10);
    try expectCode(&enc, &.{ 0xF3, 0x4D, 0x0F, 0x2A, 0xCA });
    try encode.encode_MOVDGprXmm32(&enc, 9, .r10);
    try expectCode(&enc, &.{ 0x66, 0x45, 0x0F, 0x6E, 0xCA });
    try encode.encode_MOVDXmmGpr32(&enc, .r10, 9);
    try expectCode(&enc, &.{ 0x66, 0x45, 0x0F, 0x7E, 0xCA });
    try encode.encode_PUSH64r(&enc, .r12);
    try expectCode(&enc, &.{ 0x41, 0x54 });
    try encode.encode_RET64(&enc);
    try expectCode(&enc, &.{0xC3});
    try encode.encode_UD2(&enc);
    try expectCode(&enc, &.{ 0x0F, 0x0B });
    try encode.encode_ENDBR64(&enc);
    try expectCode(&enc, &.{ 0xF3, 0x0F, 0x1E, 0xFA });
    try encode.encode_CQO(&enc);
    try expectCode(&enc, &.{ 0x48, 0x99 });
}

test "x86 memory operands use the shortest displacement the base allows" {
    var enc = encode.Encoder.init(std.testing.allocator);
    defer enc.deinit();

    const cases = [_]struct { address: encode.AddrMode, bytes: []const u8 }{
        .{ .address = .{ .base = .rax }, .bytes = &.{ 0x48, 0x8B, 0x00 } },
        .{ .address = .{ .base = .rsp }, .bytes = &.{ 0x48, 0x8B, 0x04, 0x24 } },
        .{ .address = .{ .base = .r12 }, .bytes = &.{ 0x49, 0x8B, 0x04, 0x24 } },
        .{ .address = .{ .base = .rbp }, .bytes = &.{ 0x48, 0x8B, 0x45, 0x00 } },
        .{ .address = .{ .base = .r13 }, .bytes = &.{ 0x49, 0x8B, 0x45, 0x00 } },
        .{ .address = .{ .base = .r13, .index = .rcx }, .bytes = &.{ 0x49, 0x8B, 0x44, 0x0D, 0x00 } },
        .{ .address = .{ .base = .rax, .disp = 127 }, .bytes = &.{ 0x48, 0x8B, 0x40, 0x7F } },
        .{ .address = .{ .base = .rax, .disp = -128 }, .bytes = &.{ 0x48, 0x8B, 0x40, 0x80 } },
        .{ .address = .{ .base = .rax, .disp = 128 }, .bytes = &.{ 0x48, 0x8B, 0x80, 0x80, 0x00, 0x00, 0x00 } },
        .{ .address = .{ .base = .rax, .disp = -129 }, .bytes = &.{ 0x48, 0x8B, 0x80, 0x7F, 0xFF, 0xFF, 0xFF } },
    };
    for (cases) |case| {
        try encode.encode_MOV64rm(&enc, .rax, case.address);
        const decoded = encode.decode(enc.code.items) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(case.bytes.len, decoded.length);
        try std.testing.expectEqual(case.address.disp, decoded.operands[1].mem.disp);
        try expectCode(&enc, case.bytes);
    }
}

test "x86 generated decoder round-trips every spec form" {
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
        try std.testing.expectEqual(enc.code.items.len, decoded.length);
        try encode.encodeDecoded(id, &enc2, decoded.operands[0..@as(usize, decoded.operand_count)]);
        try std.testing.expectEqualSlices(u8, enc.code.items, enc2.code.items);
        const dis = (try encode.disassemble(alloc, enc.code.items)) orelse return error.TestUnexpectedResult;
        defer alloc.free(dis);
        try std.testing.expect(dis.len > 0);
    }
}

test "x86 generated decoder disassembles operands" {
    const alloc = std.testing.allocator;
    const add_bytes = [_]u8{ 0x48, 0x01, 0xC8 };
    const dec = encode.decode(&add_bytes) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(encode.InstId.ADD64rr, dec.inst);
    try std.testing.expectEqual(@as(u8, 2), dec.operand_count);
    try std.testing.expectEqual(@as(u8, 0), dec.operands[0].reg);
    try std.testing.expectEqual(@as(u8, 1), dec.operands[1].reg);
    const add_text = (try encode.disassemble(alloc, &add_bytes)) orelse return error.TestUnexpectedResult;
    defer alloc.free(add_text);
    try std.testing.expectEqualStrings("addq %rcx, %rax", add_text);

    const load_bytes = [_]u8{ 0x4F, 0x8B, 0x94, 0xEC, 0x20, 0x00, 0x00, 0x00 };
    const load_dec = encode.decode(&load_bytes) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(encode.InstId.MOV64rm, load_dec.inst);
    const load = load_dec.operands[1].mem;
    try std.testing.expectEqual(@as(u8, 12), @backingInt(load.base));
    try std.testing.expectEqual(@as(u8, 13), @backingInt(load.index.?));
    try std.testing.expectEqual(@as(u8, 8), load.scale);
    try std.testing.expectEqual(@as(i32, 32), load.disp);
    const load_text = (try encode.disassemble(alloc, &load_bytes)) orelse return error.TestUnexpectedResult;
    defer alloc.free(load_text);
    try std.testing.expectEqualStrings("movq 32(%r12,%r13,8), %r10", load_text);

    try std.testing.expect(encode.decode(&.{ 0x0F, 0x0B, 0x90 }) != null);
    try std.testing.expect(encode.decode(&.{ 0x48, 0x01 }) == null);
}

test "x86 generated disassembler emits canonical AT&T syntax" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { bytes: []const u8, text: []const u8 }{
        .{ .bytes = &.{ 0x4d, 0x89, 0xd1 }, .text = "movq %r10, %r9" },
        .{ .bytes = &.{ 0x49, 0xb9, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11 }, .text = "movabsq $1234605616436508552, %r9" },
        .{ .bytes = &.{ 0x48, 0x83, 0xc0, 0xfb }, .text = "addq $-5, %rax" },
        .{ .bytes = &.{ 0x4f, 0x8b, 0x94, 0xec, 0x20, 0x00, 0x00, 0x00 }, .text = "movq 32(%r12,%r13,8), %r10" },
        .{ .bytes = &.{ 0x4d, 0x0f, 0x41, 0xd3 }, .text = "cmovnoq %r11, %r10" },
        .{ .bytes = &.{ 0x0f, 0x84, 0x07, 0x00, 0x00, 0x00 }, .text = "je 7" },
        .{ .bytes = &.{ 0x49, 0xc1, 0xe1, 0x01 }, .text = "shlq $1, %r9" },
        .{ .bytes = &.{ 0x41, 0xff, 0xd1 }, .text = "callq *%r9" },
        .{ .bytes = &.{ 0xf3, 0x45, 0x0f, 0x58, 0xca }, .text = "addss %xmm10, %xmm9" },
        .{ .bytes = &.{ 0x45, 0x0f, 0xb6, 0xca }, .text = "movzbl %r10b, %r9d" },
    };
    for (cases) |item| {
        const text = (try encode.disassemble(alloc, item.bytes)) orelse return error.TestUnexpectedResult;
        defer alloc.free(text);
        try std.testing.expectEqualStrings(item.text, text);
    }
}

test "x86 generated isel patterns and metadata" {
    var matches: [16]encode.Match = undefined;
    const add_count = encode.matchOp(&matches, "add.i64", 2);
    try std.testing.expect(add_count > 0);
    try std.testing.expectEqual(encode.InstId.ADD64rr, matches[0].inst);
    try std.testing.expectEqualStrings("ADD64rr", encode.instDesc(matches[0].inst).name);

    const load_count = encode.matchOp(&matches, "load.i64", 1);
    try std.testing.expect(load_count > 0);
    try std.testing.expectEqual(encode.InstId.MOV64rm, matches[0].inst);

    const store_count = encode.matchOp(&matches, "store.i64", 2);
    try std.testing.expect(store_count > 0);
    try std.testing.expectEqual(encode.InstId.MOV64mr, matches[0].inst);

    const leaf = encode.Query{ .int = 7 };
    const args = [_]encode.Query{ leaf, leaf };
    const tree = encode.Query{ .op = .{ .name = "add.i64", .args = &args } };
    const tree_count = encode.matchTree(&matches, &tree);
    try std.testing.expect(tree_count > 0);
    try std.testing.expectEqual(encode.InstId.ADD64rr, matches[0].inst);

    try std.testing.expectEqualStrings("MOV64rr", encode.insts[0].name);
    try std.testing.expectEqual(@as(u16, 0), encode.inst_index.MOV64rr);
    try std.testing.expectEqual(encode.InstId.MOV64rr, encode.findInst("MOV64rr").?);
    try std.testing.expectEqual(@as(usize, 16), encode.regclasses[0].members.len);
    try std.testing.expectEqualStrings("rax", encode.regclasses[0].members[0]);
    try std.testing.expect(encode.regclasses[0].caller.len > 0);
    try std.testing.expect(encode.regclasses[0].callee.len > 0);
    try std.testing.expectEqualStrings("o", encode.enums[0].members[0]);
    try std.testing.expectEqualStrings("base", encode.addrmodes[0].fields[0].name);
    const add_desc = encode.instDesc(encode.findInst("ADD64rr").?);
    try std.testing.expect(add_desc.flags.writes.len > 0);
    try std.testing.expectEqualStrings("alu", encode.instDesc(.ADD64rr).sched.unit);
}

test "x86 rip-relative operands keep the immediate after the displacement" {
    var enc = encode.Encoder.init(std.testing.allocator);
    defer enc.deinit();
    const address = encode.AddrMode{ .base = .rbp, .rip = true, .disp = 4 };

    try encode.encode_MOV64rm(&enc, .r10, address);
    try expectCode(&enc, &.{ 0x4C, 0x8B, 0x15, 0x04, 0x00, 0x00, 0x00 });
    try encode.encode_MOV8mi(&enc, address, -1);
    try expectCode(&enc, &.{ 0xC6, 0x05, 0x04, 0x00, 0x00, 0x00, 0xFF });
    try encode.encode_MOV16mi(&enc, address, 300);
    try expectCode(&enc, &.{ 0x66, 0xC7, 0x05, 0x04, 0x00, 0x00, 0x00, 0x2C, 0x01 });
    try encode.encode_TEST8mi(&enc, .{ .base = .rdi, .disp = 16 }, 4);
    try expectCode(&enc, &.{ 0xF6, 0x47, 0x10, 0x04 });

    try encode.encode_MOV32rm(&enc, .rax, address);
    const decoded = encode.decode(enc.code.items) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(encode.InstId.MOV32rm, decoded.inst);
    try std.testing.expect(decoded.operands[1].mem.rip);
}
