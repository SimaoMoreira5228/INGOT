const std = @import("std");
const encode = @import("encode.zig");

const R = encode.Regs;
const Condition = encode.Condition;

fn expectCode(enc: *encode.Encoder, expected: []const u8) !void {
    try std.testing.expectEqualSlices(u8, expected, enc.code.items);
    enc.code.clearRetainingCapacity();
}

test "aarch64 encoder moves and integer operations" {
    var enc = encode.Encoder.init(std.testing.allocator);
    defer enc.deinit();

    try enc.movz64(R.x9, 0x1234, 16);
    try expectCode(&enc, &.{ 0x89, 0x46, 0xA2, 0xD2 });

    try enc.movk64(R.x9, 0xABCD, 32);
    try expectCode(&enc, &.{ 0xA9, 0x79, 0xD5, 0xF2 });

    try enc.movImm64(R.x9, @bitCast(@as(i64, -5)));
    try expectCode(&enc, &.{ 0x89, 0x00, 0x80, 0x92 });

    try enc.movImm64(R.x9, 0x7FFF0000FFFF0000);
    try expectCode(&enc, &.{ 0xE9, 0xFF, 0xBF, 0xD2, 0xE9, 0xFF, 0xEF, 0xF2 });

    try enc.addImm64(R.x9, R.x10, 0x123);
    try expectCode(&enc, &.{ 0x49, 0x8D, 0x04, 0x91 });

    try enc.subImm64(R.x9, R.x10, 0x123);
    try expectCode(&enc, &.{ 0x49, 0x8D, 0x04, 0xD1 });

    try enc.addImm64Lsl12(R.x9, R.x10, 1);
    try expectCode(&enc, &.{ 0x49, 0x05, 0x40, 0x91 });

    try enc.subImm64Lsl12(R.x9, R.x10, 1);
    try expectCode(&enc, &.{ 0x49, 0x05, 0x40, 0xD1 });

    try enc.andAlign64(R.x30, R.x30, 5);
    try expectCode(&enc, &.{ 0xDE, 0xEB, 0x7B, 0x92 });

    try enc.andAlign64(R.x30, R.x30, 6);
    try expectCode(&enc, &.{ 0xDE, 0xE7, 0x7A, 0x92 });

    try enc.addReg64(R.x9, R.x10, R.x11);
    try expectCode(&enc, &.{ 0x49, 0x01, 0x0B, 0x8B });

    try enc.subReg32(R.x9, R.x10, R.x11);
    try expectCode(&enc, &.{ 0x49, 0x01, 0x0B, 0x4B });

    try enc.andReg64(R.x9, R.x10, R.x11);
    try expectCode(&enc, &.{ 0x49, 0x01, 0x0B, 0x8A });

    try enc.orrReg32(R.x9, R.x10, R.x11);
    try expectCode(&enc, &.{ 0x49, 0x01, 0x0B, 0x2A });

    try enc.eorReg64(R.x9, R.x10, R.x11);
    try expectCode(&enc, &.{ 0x49, 0x01, 0x0B, 0xCA });

    try enc.mulReg64(R.x9, R.x10, R.x11);
    try expectCode(&enc, &.{ 0x49, 0x7D, 0x0B, 0x9B });

    try enc.sdivReg32(R.x9, R.x10, R.x11);
    try expectCode(&enc, &.{ 0x49, 0x0D, 0xCB, 0x1A });

    try enc.udivReg64(R.x9, R.x10, R.x11);
    try expectCode(&enc, &.{ 0x49, 0x09, 0xCB, 0x9A });

    try enc.msubReg64(R.x9, R.x10, R.x11, R.x12);
    try expectCode(&enc, &.{ 0x49, 0xB1, 0x0B, 0x9B });

    try enc.lslReg64(R.x9, R.x10, R.x11);
    try expectCode(&enc, &.{ 0x49, 0x21, 0xCB, 0x9A });

    try enc.lsrReg32(R.x9, R.x10, R.x11);
    try expectCode(&enc, &.{ 0x49, 0x25, 0xCB, 0x1A });

    try enc.asrReg64(R.x9, R.x10, R.x11);
    try expectCode(&enc, &.{ 0x49, 0x29, 0xCB, 0x9A });
}

test "aarch64 encoder extensions, comparisons, memory, and branches" {
    var enc = encode.Encoder.init(std.testing.allocator);
    defer enc.deinit();

    try enc.ubfm32(R.x9, R.x10, 0, 7);
    try expectCode(&enc, &.{ 0x49, 0x1D, 0x00, 0x53 });

    try enc.sbfm64(R.x9, R.x10, 0, 7);
    try expectCode(&enc, &.{ 0x49, 0x1D, 0x40, 0x93 });

    try enc.cmpReg64(R.x9, R.x10);
    try expectCode(&enc, &.{ 0x3F, 0x01, 0x0A, 0xEB });

    try enc.csetReg(R.x9, .lt);
    try expectCode(&enc, &.{ 0xE9, 0xA7, 0x9F, 0x9A });

    try enc.cselReg64(R.x9, R.x10, R.x11, .ne);
    try expectCode(&enc, &.{ 0x49, 0x11, 0x8B, 0x9A });

    try enc.ldr64(R.x9, R.sp, 16);
    try expectCode(&enc, &.{ 0xE9, 0x0B, 0x40, 0xF9 });

    try enc.str32(R.x9, R.x10, 0);
    try expectCode(&enc, &.{ 0x49, 0x01, 0x00, 0xB9 });

    try enc.ldr16(R.x9, R.x10, 0);
    try expectCode(&enc, &.{ 0x49, 0x01, 0x40, 0x79 });

    try enc.str8(R.x9, R.x10, 0);
    try expectCode(&enc, &.{ 0x49, 0x01, 0x00, 0x39 });

    try enc.ldrD(0, R.x10, 0);
    try expectCode(&enc, &.{ 0x40, 0x01, 0x40, 0xFD });

    try enc.strS(0, R.sp, 4);
    try expectCode(&enc, &.{ 0xE0, 0x07, 0x00, 0xBD });

    try enc.ldrQ(0, R.x10, 16);
    try expectCode(&enc, &.{ 0x40, 0x05, 0xC0, 0x3D });

    try enc.strQ(0, R.sp, 16);
    try expectCode(&enc, &.{ 0xE0, 0x07, 0x80, 0x3D });

    try enc.saveFrame();
    try expectCode(&enc, &.{ 0xFD, 0x7B, 0xBF, 0xA9 });

    try enc.restoreFrame();
    try expectCode(&enc, &.{ 0xFD, 0x7B, 0xC1, 0xA8 });

    try enc.ret();
    try expectCode(&enc, &.{ 0xC0, 0x03, 0x5F, 0xD6 });

    try enc.brk(0x1234);
    try expectCode(&enc, &.{ 0x80, 0x46, 0x22, 0xD4 });

    _ = try enc.bPlaceholder();
    try expectCode(&enc, &.{ 0x00, 0x00, 0x00, 0x14 });

    _ = try enc.blPlaceholder();
    try expectCode(&enc, &.{ 0x00, 0x00, 0x00, 0x94 });

    _ = try enc.bcondPlaceholder(.eq);
    try expectCode(&enc, &.{ 0x00, 0x00, 0x00, 0x54 });

    _ = try enc.cbzPlaceholder(R.x9);
    try expectCode(&enc, &.{ 0x09, 0x00, 0x00, 0xB4 });

    _ = try enc.cbnzPlaceholder(R.x9);
    try expectCode(&enc, &.{ 0x09, 0x00, 0x00, 0xB5 });

    _ = try enc.adrpPlaceholder(R.x9);
    try expectCode(&enc, &.{ 0x09, 0x00, 0x00, 0x90 });

    _ = try enc.addLo12Placeholder(R.x9, R.x9);
    try expectCode(&enc, &.{ 0x29, 0x01, 0x00, 0x91 });

    try enc.blr(R.x9);
    try expectCode(&enc, &.{ 0x20, 0x01, 0x3F, 0xD6 });

    try enc.br(R.x9);
    try expectCode(&enc, &.{ 0x20, 0x01, 0x1F, 0xD6 });
}

test "aarch64 encoder floating point instructions" {
    var enc = encode.Encoder.init(std.testing.allocator);
    defer enc.deinit();

    try enc.fadd(false, 0, 1, 2);
    try expectCode(&enc, &.{ 0x20, 0x28, 0x22, 0x1E });

    try enc.fsub(true, 0, 1, 2);
    try expectCode(&enc, &.{ 0x20, 0x38, 0x62, 0x1E });

    try enc.fmul(false, 0, 1, 2);
    try expectCode(&enc, &.{ 0x20, 0x08, 0x22, 0x1E });

    try enc.fdiv(true, 0, 1, 2);
    try expectCode(&enc, &.{ 0x20, 0x18, 0x62, 0x1E });

    try enc.fneg(false, 0, 1);
    try expectCode(&enc, &.{ 0x20, 0x40, 0x21, 0x1E });

    try enc.fabs(true, 0, 1);
    try expectCode(&enc, &.{ 0x20, 0xC0, 0x60, 0x1E });

    try enc.fcmp(false, 0, 1);
    try expectCode(&enc, &.{ 0x00, 0x20, 0x21, 0x1E });

    try enc.fcmp(true, 0, 1);
    try expectCode(&enc, &.{ 0x00, 0x20, 0x61, 0x1E });

    try enc.scvtf(false, 0, R.x9);
    try expectCode(&enc, &.{ 0x20, 0x01, 0x22, 0x9E });

    try enc.ucvtf(true, 0, R.x9);
    try expectCode(&enc, &.{ 0x20, 0x01, 0x63, 0x9E });

    try enc.fcvtzs(false, R.x9, 0);
    try expectCode(&enc, &.{ 0x09, 0x00, 0x38, 0x9E });

    try enc.fcvtzu(true, R.x9, 0);
    try expectCode(&enc, &.{ 0x09, 0x00, 0x79, 0x9E });

    try enc.fcvtToD(0, 1);
    try expectCode(&enc, &.{ 0x20, 0xC0, 0x22, 0x1E });

    try enc.fcvtToS(0, 1);
    try expectCode(&enc, &.{ 0x20, 0x40, 0x62, 0x1E });

    try enc.fmovToS(0, R.x9);
    try expectCode(&enc, &.{ 0x20, 0x01, 0x27, 0x1E });

    try enc.fmovFromS(R.x9, 0);
    try expectCode(&enc, &.{ 0x09, 0x00, 0x26, 0x1E });

    try enc.fmovToD(0, R.x9);
    try expectCode(&enc, &.{ 0x20, 0x01, 0x67, 0x9E });

    try enc.fmovFromD(R.x9, 0);
    try expectCode(&enc, &.{ 0x09, 0x00, 0x66, 0x9E });
}

test "aarch64 encoder pads functions with nops" {
    var enc = encode.Encoder.init(std.testing.allocator);
    defer enc.deinit();

    try enc.ret();
    try enc.padTo(16);
    try std.testing.expectEqual(@as(usize, 16), enc.code.items.len);
    try std.testing.expectEqualSlices(u8, &.{ 0xC0, 0x03, 0x5F, 0xD6 }, enc.code.items[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0x1F, 0x20, 0x03, 0xD5 }, enc.code.items[4..8]);
}
