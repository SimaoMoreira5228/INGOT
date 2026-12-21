const std = @import("std");

pub const Error = error{
    InvalidImmediate,
    OutputTooLarge,
} || std.mem.Allocator.Error;

pub const Reg = u5;
pub const FReg = u5;

pub const Regs = struct {
    pub const x0: Reg = 0;
    pub const x1: Reg = 1;
    pub const x2: Reg = 2;
    pub const x3: Reg = 3;
    pub const x4: Reg = 4;
    pub const x5: Reg = 5;
    pub const x6: Reg = 6;
    pub const x7: Reg = 7;
    pub const x8: Reg = 8;
    pub const x9: Reg = 9;
    pub const x10: Reg = 10;
    pub const x11: Reg = 11;
    pub const x12: Reg = 12;
    pub const x13: Reg = 13;
    pub const x14: Reg = 14;
    pub const x15: Reg = 15;
    pub const x16: Reg = 16;
    pub const x17: Reg = 17;
    pub const x18: Reg = 18;
    pub const x19: Reg = 19;
    pub const x20: Reg = 20;
    pub const x21: Reg = 21;
    pub const x22: Reg = 22;
    pub const x23: Reg = 23;
    pub const x24: Reg = 24;
    pub const x25: Reg = 25;
    pub const x26: Reg = 26;
    pub const x27: Reg = 27;
    pub const x28: Reg = 28;
    pub const x29: Reg = 29;
    pub const x30: Reg = 30;
    pub const sp: Reg = 31;
    pub const xzr: Reg = 31;
};

pub const Condition = enum(u4) {
    eq = 0x0,
    ne = 0x1,
    cs = 0x2,
    cc = 0x3,
    mi = 0x4,
    pl = 0x5,
    vs = 0x6,
    vc = 0x7,
    hi = 0x8,
    ls = 0x9,
    ge = 0xA,
    lt = 0xB,
    gt = 0xC,
    le = 0xD,
    al = 0xE,
    nv = 0xF,
};

pub const Encoder = struct {
    gpa: std.mem.Allocator,
    code: std.ArrayList(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator) Encoder {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Encoder) void {
        self.code.deinit(self.gpa);
    }

    pub fn len(self: *const Encoder) usize {
        return self.code.items.len;
    }

    fn emit(self: *Encoder, word: u32) Error!usize {
        const offset = self.code.items.len;
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, word, .little);
        try self.code.appendSlice(self.gpa, &bytes);
        return offset;
    }

    fn emitVoid(self: *Encoder, word: u32) Error!void {
        _ = try self.emit(word);
    }

    pub fn patchWord(self: *Encoder, offset: usize, word: u32) void {
        std.mem.writeInt(u32, self.code.items[offset..][0..4], word, .little);
    }

    pub fn padTo(self: *Encoder, alignment: usize) Error!void {
        while (self.code.items.len % alignment != 0) {
            try self.nop();
        }
    }

    pub fn nop(self: *Encoder) Error!void {
        try self.emitVoid(0xD503201F);
    }

    pub fn ret(self: *Encoder) Error!void {
        try self.emitVoid(0xD65F03C0);
    }

    pub fn brk(self: *Encoder, code: u16) Error!void {
        try self.emitVoid(0xD4200000 | (@as(u32, code) << 5));
    }

    pub fn saveFrame(self: *Encoder) Error!void {
        try self.emitVoid(0xA9BF7BFD);
    }

    pub fn restoreFrame(self: *Encoder) Error!void {
        try self.emitVoid(0xA8C17BFD);
    }

    pub fn blr(self: *Encoder, rt: Reg) Error!void {
        try self.emitVoid(0xD63F0000 | (@as(u32, rt) << 5));
    }

    pub fn br(self: *Encoder, rt: Reg) Error!void {
        try self.emitVoid(0xD61F0000 | (@as(u32, rt) << 5));
    }

    fn moveWide(self: *Encoder, is64: bool, opc: u2, rd: Reg, imm16: u16, shift: u6) Error!void {
        const sf: u32 = if (is64) 0x80000000 else 0;
        const hw: u32 = shift / 16;
        const word = sf | (@as(u32, opc) << 29) | (0x25 << 23) |
            (hw << 21) | (@as(u32, imm16) << 5) | rd;
        try self.emitVoid(word);
    }

    pub fn movz64(self: *Encoder, rd: Reg, imm16: u16, shift: u6) Error!void {
        try self.moveWide(true, 2, rd, imm16, shift);
    }

    pub fn movk64(self: *Encoder, rd: Reg, imm16: u16, shift: u6) Error!void {
        try self.moveWide(true, 3, rd, imm16, shift);
    }

    pub fn movn64(self: *Encoder, rd: Reg, imm16: u16, shift: u6) Error!void {
        try self.moveWide(true, 0, rd, imm16, shift);
    }

    pub fn movImm64(self: *Encoder, rd: Reg, value: u64) Error!void {
        if (value == 0) {
            try self.movz64(rd, 0, 0);
            return;
        }

        var chunks: [4]u16 = undefined;
        var inverted: [4]u16 = undefined;
        var count: usize = 0;
        var inv_count: usize = 0;
        var i: usize = 0;
        while (i < 4) : (i += 1) {
            const shift: u6 = @intCast(i * 16);
            const chunk: u16 = @truncate(value >> shift);
            chunks[i] = chunk;
            inverted[i] = ~chunk;
            if (chunk != 0) count += 1;
            if (inverted[i] != 0) inv_count += 1;
        }

        if (inv_count < count) {
            if (inv_count == 0) {
                try self.movn64(rd, 0, 0);
                return;
            }
            var first: usize = 0;
            while (inverted[first] == 0) : (first += 1) {}
            try self.movn64(rd, inverted[first], @intCast(first * 16));
            i = first + 1;
            while (i < 4) : (i += 1) {
                if (inverted[i] == 0) continue;
                try self.movk64(rd, chunks[i], @intCast(i * 16));
            }
            return;
        }

        var first: usize = 0;
        while (chunks[first] == 0) : (first += 1) {}
        try self.movz64(rd, chunks[first], @intCast(first * 16));
        i = first + 1;
        while (i < 4) : (i += 1) {
            if (chunks[i] == 0) continue;
            try self.movk64(rd, chunks[i], @intCast(i * 16));
        }
    }

    pub fn addImm64(self: *Encoder, rd: Reg, rn: Reg, imm12: u12) Error!void {
        const word = 0x91000000 | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | rd;
        try self.emitVoid(word);
    }

    pub fn subImm64(self: *Encoder, rd: Reg, rn: Reg, imm12: u12) Error!void {
        const word = 0xD1000000 | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | rd;
        try self.emitVoid(word);
    }

    pub fn addImm64Lsl12(self: *Encoder, rd: Reg, rn: Reg, imm12: u12) Error!void {
        const word = 0x91400000 | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | rd;
        try self.emitVoid(word);
    }

    pub fn subImm64Lsl12(self: *Encoder, rd: Reg, rn: Reg, imm12: u12) Error!void {
        const word = 0xD1400000 | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | rd;
        try self.emitVoid(word);
    }

    fn shiftRegBase(self: *Encoder, base: u32, rd: Reg, rn: Reg, rm: Reg) Error!void {
        try self.emitVoid(base | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn addReg64(self: *Encoder, rd: Reg, rn: Reg, rm: Reg) Error!void {
        try self.shiftRegBase(0x8B000000, rd, rn, rm);
    }

    pub fn andAlign64(self: *Encoder, rd: Reg, rn: Reg, shift: u6) Error!void {
        if (shift < 1 or shift > 63) return error.InvalidImmediate;
        const immr: u32 = (64 - @as(u32, shift)) & 0x3F;
        const imms: u32 = (63 - @as(u32, shift)) & 0x3F;
        const word = 0x92400000 | (immr << 16) | (imms << 10) | (@as(u32, rn) << 5) | rd;
        try self.emitVoid(word);
    }

    pub fn addReg32(self: *Encoder, rd: Reg, rn: Reg, rm: Reg) Error!void {
        try self.shiftRegBase(0x0B000000, rd, rn, rm);
    }

    pub fn subReg64(self: *Encoder, rd: Reg, rn: Reg, rm: Reg) Error!void {
        try self.shiftRegBase(0xCB000000, rd, rn, rm);
    }

    pub fn subReg32(self: *Encoder, rd: Reg, rn: Reg, rm: Reg) Error!void {
        try self.shiftRegBase(0x4B000000, rd, rn, rm);
    }

    pub fn andReg64(self: *Encoder, rd: Reg, rn: Reg, rm: Reg) Error!void {
        try self.shiftRegBase(0x8A000000, rd, rn, rm);
    }

    pub fn andReg32(self: *Encoder, rd: Reg, rn: Reg, rm: Reg) Error!void {
        try self.shiftRegBase(0x0A000000, rd, rn, rm);
    }

    pub fn orrReg64(self: *Encoder, rd: Reg, rn: Reg, rm: Reg) Error!void {
        try self.shiftRegBase(0xAA000000, rd, rn, rm);
    }

    pub fn orrReg32(self: *Encoder, rd: Reg, rn: Reg, rm: Reg) Error!void {
        try self.shiftRegBase(0x2A000000, rd, rn, rm);
    }

    pub fn eorReg64(self: *Encoder, rd: Reg, rn: Reg, rm: Reg) Error!void {
        try self.shiftRegBase(0xCA000000, rd, rn, rm);
    }

    pub fn eorReg32(self: *Encoder, rd: Reg, rn: Reg, rm: Reg) Error!void {
        try self.shiftRegBase(0x4A000000, rd, rn, rm);
    }

    pub fn movReg64(self: *Encoder, rd: Reg, rm: Reg) Error!void {
        try self.orrReg64(rd, Regs.xzr, rm);
    }

    pub fn mulReg64(self: *Encoder, rd: Reg, rn: Reg, rm: Reg) Error!void {
        const word = 0x9B000000 | (@as(u32, rm) << 16) | (31 << 10) |
            (@as(u32, rn) << 5) | rd;
        try self.emitVoid(word);
    }

    pub fn mulReg32(self: *Encoder, rd: Reg, rn: Reg, rm: Reg) Error!void {
        const word = 0x1B000000 | (@as(u32, rm) << 16) | (31 << 10) |
            (@as(u32, rn) << 5) | rd;
        try self.emitVoid(word);
    }

    fn divBase(is64: bool, signed: bool) u32 {
        const base: u32 = if (is64) 0x9AC00000 else 0x1AC00000;
        return base | (if (signed) @as(u32, 3 << 10) else @as(u32, 2 << 10));
    }

    pub fn sdivReg64(self: *Encoder, rd: Reg, rn: Reg, rm: Reg) Error!void {
        try self.shiftRegBase(divBase(true, true), rd, rn, rm);
    }

    pub fn sdivReg32(self: *Encoder, rd: Reg, rn: Reg, rm: Reg) Error!void {
        try self.shiftRegBase(divBase(false, true), rd, rn, rm);
    }

    pub fn udivReg64(self: *Encoder, rd: Reg, rn: Reg, rm: Reg) Error!void {
        try self.shiftRegBase(divBase(true, false), rd, rn, rm);
    }

    pub fn udivReg32(self: *Encoder, rd: Reg, rn: Reg, rm: Reg) Error!void {
        try self.shiftRegBase(divBase(false, false), rd, rn, rm);
    }

    pub fn msubReg64(self: *Encoder, rd: Reg, rn: Reg, rm: Reg, ra: Reg) Error!void {
        const word = 0x9B008000 | (@as(u32, rm) << 16) | (@as(u32, ra) << 10) |
            (@as(u32, rn) << 5) | rd;
        try self.emitVoid(word);
    }

    pub fn msubReg32(self: *Encoder, rd: Reg, rn: Reg, rm: Reg, ra: Reg) Error!void {
        const word = 0x1B008000 | (@as(u32, rm) << 16) | (@as(u32, ra) << 10) |
            (@as(u32, rn) << 5) | rd;
        try self.emitVoid(word);
    }

    fn shiftVarBase(is64: bool, opcode: u32) u32 {
        return (if (is64) @as(u32, 0x9AC00000) else @as(u32, 0x1AC00000)) | (opcode << 10);
    }

    pub fn lslReg64(self: *Encoder, rd: Reg, rn: Reg, rm: Reg) Error!void {
        try self.shiftRegBase(shiftVarBase(true, 8), rd, rn, rm);
    }

    pub fn lslReg32(self: *Encoder, rd: Reg, rn: Reg, rm: Reg) Error!void {
        try self.shiftRegBase(shiftVarBase(false, 8), rd, rn, rm);
    }

    pub fn lsrReg64(self: *Encoder, rd: Reg, rn: Reg, rm: Reg) Error!void {
        try self.shiftRegBase(shiftVarBase(true, 9), rd, rn, rm);
    }

    pub fn lsrReg32(self: *Encoder, rd: Reg, rn: Reg, rm: Reg) Error!void {
        try self.shiftRegBase(shiftVarBase(false, 9), rd, rn, rm);
    }

    pub fn asrReg64(self: *Encoder, rd: Reg, rn: Reg, rm: Reg) Error!void {
        try self.shiftRegBase(shiftVarBase(true, 10), rd, rn, rm);
    }

    pub fn asrReg32(self: *Encoder, rd: Reg, rn: Reg, rm: Reg) Error!void {
        try self.shiftRegBase(shiftVarBase(false, 10), rd, rn, rm);
    }

    pub fn ubfm32(self: *Encoder, rd: Reg, rn: Reg, immr: u6, imms: u6) Error!void {
        const word = 0x53000000 | (@as(u32, immr) << 16) | (@as(u32, imms) << 10) |
            (@as(u32, rn) << 5) | rd;
        try self.emitVoid(word);
    }

    pub fn sbfm64(self: *Encoder, rd: Reg, rn: Reg, immr: u6, imms: u6) Error!void {
        const word = 0x93400000 | (@as(u32, immr) << 16) | (@as(u32, imms) << 10) |
            (@as(u32, rn) << 5) | rd;
        try self.emitVoid(word);
    }

    pub fn cmpReg64(self: *Encoder, rn: Reg, rm: Reg) Error!void {
        const word = 0xEB000000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | 31;
        try self.emitVoid(word);
    }

    pub fn cmpReg32(self: *Encoder, rn: Reg, rm: Reg) Error!void {
        const word = 0x6B000000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | 31;
        try self.emitVoid(word);
    }

    pub fn cselReg64(self: *Encoder, rd: Reg, rn: Reg, rm: Reg, cond: Condition) Error!void {
        const word = 0x9A800000 | (@as(u32, rm) << 16) |
            (@as(u32, @backingInt(cond)) << 12) | (@as(u32, rn) << 5) | rd;
        try self.emitVoid(word);
    }

    pub fn cselReg32(self: *Encoder, rd: Reg, rn: Reg, rm: Reg, cond: Condition) Error!void {
        const word = 0x1A800000 | (@as(u32, rm) << 16) |
            (@as(u32, @backingInt(cond)) << 12) | (@as(u32, rn) << 5) | rd;
        try self.emitVoid(word);
    }

    pub fn csetReg(self: *Encoder, rd: Reg, cond: Condition) Error!void {
        const inverted: u32 = @as(u32, @backingInt(cond)) ^ 1;
        const word = 0x9A800400 | (31 << 16) | (inverted << 12) | (31 << 5) | rd;
        try self.emitVoid(word);
    }

    fn scaledImm(offset: u32, scale: u5) Error!u12 {
        if (offset % scale != 0) return error.InvalidImmediate;
        const units = offset / scale;
        if (units > 0xFFF) return error.OutputTooLarge;
        return @intCast(units);
    }

    fn loadStoreImm(self: *Encoder, base: u32, rt: Reg, rn: Reg, offset: u32, scale: u5) Error!void {
        const imm = try scaledImm(offset, scale);
        const word = base | (@as(u32, imm) << 10) | (@as(u32, rn) << 5) | rt;
        try self.emitVoid(word);
    }

    pub fn ldr64(self: *Encoder, rt: Reg, rn: Reg, offset: u32) Error!void {
        try self.loadStoreImm(0xF9400000, rt, rn, offset, 8);
    }

    pub fn str64(self: *Encoder, rt: Reg, rn: Reg, offset: u32) Error!void {
        try self.loadStoreImm(0xF9000000, rt, rn, offset, 8);
    }

    pub fn ldr32(self: *Encoder, rt: Reg, rn: Reg, offset: u32) Error!void {
        try self.loadStoreImm(0xB9400000, rt, rn, offset, 4);
    }

    pub fn str32(self: *Encoder, rt: Reg, rn: Reg, offset: u32) Error!void {
        try self.loadStoreImm(0xB9000000, rt, rn, offset, 4);
    }

    pub fn ldr16(self: *Encoder, rt: Reg, rn: Reg, offset: u32) Error!void {
        try self.loadStoreImm(0x79400000, rt, rn, offset, 2);
    }

    pub fn str16(self: *Encoder, rt: Reg, rn: Reg, offset: u32) Error!void {
        try self.loadStoreImm(0x79000000, rt, rn, offset, 2);
    }

    pub fn ldr8(self: *Encoder, rt: Reg, rn: Reg, offset: u32) Error!void {
        try self.loadStoreImm(0x39400000, rt, rn, offset, 1);
    }

    pub fn str8(self: *Encoder, rt: Reg, rn: Reg, offset: u32) Error!void {
        try self.loadStoreImm(0x39000000, rt, rn, offset, 1);
    }

    pub fn ldrsw(self: *Encoder, rt: Reg, rn: Reg, offset: u32) Error!void {
        try self.loadStoreImm(0xB9800000, rt, rn, offset, 4);
    }

    pub fn ldrS(self: *Encoder, rt: FReg, rn: Reg, offset: u32) Error!void {
        try self.loadStoreImm(0xBD400000, rt, rn, offset, 4);
    }

    pub fn strS(self: *Encoder, rt: FReg, rn: Reg, offset: u32) Error!void {
        try self.loadStoreImm(0xBD000000, rt, rn, offset, 4);
    }

    pub fn ldrD(self: *Encoder, rt: FReg, rn: Reg, offset: u32) Error!void {
        try self.loadStoreImm(0xFD400000, rt, rn, offset, 8);
    }

    pub fn strD(self: *Encoder, rt: FReg, rn: Reg, offset: u32) Error!void {
        try self.loadStoreImm(0xFD000000, rt, rn, offset, 8);
    }

    pub fn ldrQ(self: *Encoder, rt: FReg, rn: Reg, offset: u32) Error!void {
        try self.loadStoreImm(0x3DC00000, rt, rn, offset, 16);
    }

    pub fn strQ(self: *Encoder, rt: FReg, rn: Reg, offset: u32) Error!void {
        try self.loadStoreImm(0x3D800000, rt, rn, offset, 16);
    }

    pub fn bPlaceholder(self: *Encoder) Error!usize {
        return self.emit(0x14000000);
    }

    pub fn blPlaceholder(self: *Encoder) Error!usize {
        return self.emit(0x94000000);
    }

    pub fn bcondPlaceholder(self: *Encoder, cond: Condition) Error!usize {
        return self.emit(0x54000000 | @as(u32, @backingInt(cond)));
    }

    pub fn cbzPlaceholder(self: *Encoder, rt: Reg) Error!usize {
        return self.emit(0xB4000000 | @as(u32, rt));
    }

    pub fn cbnzPlaceholder(self: *Encoder, rt: Reg) Error!usize {
        return self.emit(0xB5000000 | @as(u32, rt));
    }

    pub fn adrpPlaceholder(self: *Encoder, rd: Reg) Error!usize {
        return self.emit(0x90000000 | @as(u32, rd));
    }

    pub fn addLo12Placeholder(self: *Encoder, rd: Reg, rn: Reg) Error!usize {
        return self.emit(0x91000000 | (@as(u32, rn) << 5) | @as(u32, rd));
    }

    fn fpWord(base: u32, is_f64: bool) u32 {
        return base | (if (is_f64) @as(u32, 0x00400000) else 0);
    }

    fn fpBinary(self: *Encoder, base: u32, is_f64: bool, rd: FReg, rn: FReg, rm: FReg) Error!void {
        const word = fpWord(base, is_f64) | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd;
        try self.emitVoid(word);
    }

    pub fn fadd(self: *Encoder, is_f64: bool, rd: FReg, rn: FReg, rm: FReg) Error!void {
        try self.fpBinary(0x1E202800, is_f64, rd, rn, rm);
    }

    pub fn fsub(self: *Encoder, is_f64: bool, rd: FReg, rn: FReg, rm: FReg) Error!void {
        try self.fpBinary(0x1E203800, is_f64, rd, rn, rm);
    }

    pub fn fmul(self: *Encoder, is_f64: bool, rd: FReg, rn: FReg, rm: FReg) Error!void {
        try self.fpBinary(0x1E200800, is_f64, rd, rn, rm);
    }

    pub fn fdiv(self: *Encoder, is_f64: bool, rd: FReg, rn: FReg, rm: FReg) Error!void {
        try self.fpBinary(0x1E201800, is_f64, rd, rn, rm);
    }

    pub fn fneg(self: *Encoder, is_f64: bool, rd: FReg, rn: FReg) Error!void {
        const word = fpWord(0x1E214000, is_f64) | (@as(u32, rn) << 5) | rd;
        try self.emitVoid(word);
    }

    pub fn fabs(self: *Encoder, is_f64: bool, rd: FReg, rn: FReg) Error!void {
        const word = fpWord(0x1E20C000, is_f64) | (@as(u32, rn) << 5) | rd;
        try self.emitVoid(word);
    }

    pub fn fcmp(self: *Encoder, is_f64: bool, rn: FReg, rm: FReg) Error!void {
        const word = fpWord(0x1E202000, is_f64) | (@as(u32, rm) << 16) | (@as(u32, rn) << 5);
        try self.emitVoid(word);
    }

    pub fn scvtf(self: *Encoder, dst_f64: bool, rd: FReg, rn: Reg) Error!void {
        const word = 0x9E220000 | (if (dst_f64) @as(u32, 0x00400000) else 0) |
            (@as(u32, rn) << 5) | rd;
        try self.emitVoid(word);
    }

    pub fn ucvtf(self: *Encoder, dst_f64: bool, rd: FReg, rn: Reg) Error!void {
        const word = 0x9E230000 | (if (dst_f64) @as(u32, 0x00400000) else 0) |
            (@as(u32, rn) << 5) | rd;
        try self.emitVoid(word);
    }

    pub fn fcvtzs(self: *Encoder, src_f64: bool, rd: Reg, rn: FReg) Error!void {
        const word = 0x9E380000 | (if (src_f64) @as(u32, 0x00400000) else 0) |
            (@as(u32, rn) << 5) | rd;
        try self.emitVoid(word);
    }

    pub fn fcvtzu(self: *Encoder, src_f64: bool, rd: Reg, rn: FReg) Error!void {
        const word = 0x9E390000 | (if (src_f64) @as(u32, 0x00400000) else 0) |
            (@as(u32, rn) << 5) | rd;
        try self.emitVoid(word);
    }

    pub fn fcvtToD(self: *Encoder, rd: FReg, rn: FReg) Error!void {
        try self.emitVoid(0x1E22C000 | (@as(u32, rn) << 5) | rd);
    }

    pub fn fcvtToS(self: *Encoder, rd: FReg, rn: FReg) Error!void {
        try self.emitVoid(0x1E624000 | (@as(u32, rn) << 5) | rd);
    }

    pub fn fmovToS(self: *Encoder, sd: FReg, wn: Reg) Error!void {
        try self.emitVoid(0x1E270000 | (@as(u32, wn) << 5) | sd);
    }

    pub fn fmovFromS(self: *Encoder, wd: Reg, sn: FReg) Error!void {
        try self.emitVoid(0x1E260000 | (@as(u32, sn) << 5) | wd);
    }

    pub fn fmovToD(self: *Encoder, dd: FReg, xn: Reg) Error!void {
        try self.emitVoid(0x9E670000 | (@as(u32, xn) << 5) | dd);
    }

    pub fn fmovFromD(self: *Encoder, xd: Reg, dn: FReg) Error!void {
        try self.emitVoid(0x9E660000 | (@as(u32, dn) << 5) | xd);
    }
};
