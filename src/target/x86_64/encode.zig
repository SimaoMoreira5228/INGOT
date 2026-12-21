const std = @import("std");

pub const Reg = enum(u8) {
    rax = 0,
    rcx = 1,
    rdx = 2,
    rbx = 3,
    rsp = 4,
    rbp = 5,
    rsi = 6,
    rdi = 7,
    r8 = 8,
    r9 = 9,
    r10 = 10,
    r11 = 11,
    r12 = 12,
    r13 = 13,
    r14 = 14,
    r15 = 15,
};

pub const Condition = enum(u8) {
    o = 0x0,
    no = 0x1,
    b = 0x2,
    ae = 0x3,
    e = 0x4,
    ne = 0x5,
    be = 0x6,
    a = 0x7,
    s = 0x8,
    ns = 0x9,
    p = 0xA,
    np = 0xB,
    l = 0xC,
    ge = 0xD,
    le = 0xE,
    g = 0xF,
};

pub const SseBinaryOp = enum {
    add,
    sub,
    mul,
    div,

    fn opcode(self: SseBinaryOp) u8 {
        return switch (self) {
            .add => 0x58,
            .sub => 0x5C,
            .mul => 0x59,
            .div => 0x5E,
        };
    }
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

    fn byte(self: *Encoder, value: u8) !void {
        try self.code.append(self.gpa, value);
    }

    fn imm32(self: *Encoder, value: i32) !void {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(i32, &bytes, value, .little);
        try self.code.appendSlice(self.gpa, &bytes);
    }

    fn imm32u(self: *Encoder, value: u32) !void {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, value, .little);
        try self.code.appendSlice(self.gpa, &bytes);
    }

    fn imm64(self: *Encoder, value: u64) !void {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, value, .little);
        try self.code.appendSlice(self.gpa, &bytes);
    }

    fn rexFull(self: *Encoder, w: bool, r: bool, x: bool, b: bool, force: bool) !void {
        var value: u8 = 0x40;
        if (w) value |= 0x08;
        if (r) value |= 0x04;
        if (x) value |= 0x02;
        if (b) value |= 0x01;
        if (value != 0x40 or force) try self.byte(value);
    }

    fn rexX(self: *Encoder, w: bool, r: bool, x: bool, b: bool) !void {
        try self.rexFull(w, r, x, b, false);
    }

    fn rex(self: *Encoder, w: bool, r: bool, b: bool) !void {
        try self.rexX(w, r, false, b);
    }

    fn modrmReg(reg_field: u8, rm: u8) u8 {
        return 0xC0 | ((reg_field & 0x07) << 3) | (rm & 0x07);
    }

    fn modrmDisp(self: *Encoder, reg_field: u8, base: Reg, disp: i32) !void {
        const b = @backingInt(base);
        try self.byte(0x80 | ((reg_field & 0x07) << 3) | (b & 0x07));
        if ((b & 0x07) == 4) try self.byte(0x24);
        try self.imm32(disp);
    }

    fn modrmMem(self: *Encoder, reg_field: u8, base: Reg, index: ?Reg, scale: u8, disp: i32) !void {
        if (index) |idx| {
            const b = @backingInt(base);
            const x = @backingInt(idx);
            const scale_bits: u8 = switch (scale) {
                1 => 0,
                2 => 1,
                4 => 2,
                8 => 3,
                else => return error.Unsupported,
            };
            try self.byte(0x80 | ((reg_field & 0x07) << 3) | 0x04);
            try self.byte((scale_bits << 6) | ((x & 0x07) << 3) | (b & 0x07));
            try self.imm32(disp);
            return;
        }
        try self.modrmDisp(reg_field, base, disp);
    }

    fn emitMemOp(
        self: *Encoder,
        prefix: u8,
        opcode0: u8,
        opcode1: ?u8,
        rex_w: bool,
        force_rex: bool,
        reg_field: u8,
        base: Reg,
        index: ?Reg,
        scale: u8,
        disp: i32,
    ) !void {
        if (prefix != 0) try self.byte(prefix);
        const b = @backingInt(base);
        const x = if (index) |idx| @backingInt(idx) else 0;
        const x_high = index != null and x >= 8;
        try self.rexFull(rex_w, reg_field >= 8, x_high, b >= 8, force_rex);
        try self.byte(opcode0);
        if (opcode1) |second| try self.byte(second);
        try self.modrmMem(reg_field, base, index, scale, disp);
    }

    pub fn leaRipRel32Placeholder(self: *Encoder, dst: Reg) !usize {
        const d = @backingInt(dst);
        try self.rex(true, d >= 8, false);
        try self.byte(0x8D);
        try self.byte(0x05 | ((d & 0x07) << 3));
        const patch = self.code.items.len;
        try self.imm32(0);
        return patch;
    }

    pub fn padTo(self: *Encoder, alignment: usize) !void {
        while (self.code.items.len % alignment != 0) {
            try self.byte(0x90);
        }
    }

    pub fn ret(self: *Encoder) !void {
        try self.byte(0xC3);
    }

    pub fn ud2(self: *Encoder) !void {
        try self.byte(0x0F);
        try self.byte(0x0B);
    }

    pub fn pushReg(self: *Encoder, reg: Reg) !void {
        const r = @backingInt(reg);
        try self.rex(false, false, r >= 8);
        try self.byte(0x50 | (r & 0x07));
    }

    pub fn popReg(self: *Encoder, reg: Reg) !void {
        const r = @backingInt(reg);
        try self.rex(false, false, r >= 8);
        try self.byte(0x58 | (r & 0x07));
    }

    pub fn movRR64(self: *Encoder, dst: Reg, src: Reg) !void {
        const d = @backingInt(dst);
        const s = @backingInt(src);
        try self.rex(true, s >= 8, d >= 8);
        try self.byte(0x89);
        try self.byte(modrmReg(s, d));
    }

    pub fn movRR32(self: *Encoder, dst: Reg, src: Reg) !void {
        const d = @backingInt(dst);
        const s = @backingInt(src);
        try self.rex(false, s >= 8, d >= 8);
        try self.byte(0x89);
        try self.byte(modrmReg(s, d));
    }

    pub fn movRI64(self: *Encoder, dst: Reg, value: u64) !void {
        const d = @backingInt(dst);
        try self.rex(true, false, d >= 8);
        try self.byte(0xB8 | (d & 0x07));
        try self.imm64(value);
    }

    pub fn movRI32(self: *Encoder, dst: Reg, value: u32) !void {
        const d = @backingInt(dst);
        try self.rex(false, false, d >= 8);
        try self.byte(0xB8 | (d & 0x07));
        try self.imm32u(value);
    }

    pub fn movRM64(self: *Encoder, dst: Reg, base: Reg, disp: i32) !void {
        try self.emitMemOp(0, 0x8B, null, true, false, @backingInt(dst), base, null, 1, disp);
    }

    pub fn movRM64Sib(self: *Encoder, dst: Reg, base: Reg, index: Reg, scale: u8, disp: i32) !void {
        try self.emitMemOp(0, 0x8B, null, true, false, @backingInt(dst), base, index, scale, disp);
    }

    pub fn movMR64(self: *Encoder, base: Reg, disp: i32, src: Reg) !void {
        try self.emitMemOp(0, 0x89, null, true, false, @backingInt(src), base, null, 1, disp);
    }

    pub fn movMR64Sib(self: *Encoder, base: Reg, index: Reg, scale: u8, disp: i32, src: Reg) !void {
        try self.emitMemOp(0, 0x89, null, true, false, @backingInt(src), base, index, scale, disp);
    }

    pub fn movRM32(self: *Encoder, dst: Reg, base: Reg, disp: i32) !void {
        try self.emitMemOp(0, 0x8B, null, false, false, @backingInt(dst), base, null, 1, disp);
    }

    pub fn movRM32Sib(self: *Encoder, dst: Reg, base: Reg, index: Reg, scale: u8, disp: i32) !void {
        try self.emitMemOp(0, 0x8B, null, false, false, @backingInt(dst), base, index, scale, disp);
    }

    pub fn movMR32(self: *Encoder, base: Reg, disp: i32, src: Reg) !void {
        try self.emitMemOp(0, 0x89, null, false, false, @backingInt(src), base, null, 1, disp);
    }

    pub fn movMR32Sib(self: *Encoder, base: Reg, index: Reg, scale: u8, disp: i32, src: Reg) !void {
        try self.emitMemOp(0, 0x89, null, false, false, @backingInt(src), base, index, scale, disp);
    }

    pub fn movMR16(self: *Encoder, base: Reg, disp: i32, src: Reg) !void {
        try self.emitMemOp(0x66, 0x89, null, false, false, @backingInt(src), base, null, 1, disp);
    }

    pub fn movMR16Sib(self: *Encoder, base: Reg, index: Reg, scale: u8, disp: i32, src: Reg) !void {
        try self.emitMemOp(0x66, 0x89, null, false, false, @backingInt(src), base, index, scale, disp);
    }

    pub fn movMR8(self: *Encoder, base: Reg, disp: i32, src: Reg) !void {
        const s = @backingInt(src);
        try self.emitMemOp(0, 0x88, null, false, s >= 4, s, base, null, 1, disp);
    }

    pub fn movMR8Sib(self: *Encoder, base: Reg, index: Reg, scale: u8, disp: i32, src: Reg) !void {
        const s = @backingInt(src);
        try self.emitMemOp(0, 0x88, null, false, s >= 4, s, base, index, scale, disp);
    }

    pub fn movzxRR8(self: *Encoder, dst: Reg, src: Reg) !void {
        const d = @backingInt(dst);
        const s = @backingInt(src);
        if (d >= 8 or s >= 4) {
            var value: u8 = 0x40;
            if (d >= 8) value |= 0x04;
            if (s >= 8) value |= 0x01;
            try self.byte(value);
        }
        try self.byte(0x0F);
        try self.byte(0xB6);
        try self.byte(modrmReg(d, s));
    }

    pub fn movzxRR16(self: *Encoder, dst: Reg, src: Reg) !void {
        const d = @backingInt(dst);
        const s = @backingInt(src);
        try self.rex(false, d >= 8, s >= 8);
        try self.byte(0x0F);
        try self.byte(0xB7);
        try self.byte(modrmReg(d, s));
    }

    pub fn movzxRM8(self: *Encoder, dst: Reg, base: Reg, disp: i32) !void {
        try self.emitMemOp(0, 0x0F, 0xB6, false, false, @backingInt(dst), base, null, 1, disp);
    }

    pub fn movzxRM8Sib(self: *Encoder, dst: Reg, base: Reg, index: Reg, scale: u8, disp: i32) !void {
        try self.emitMemOp(0, 0x0F, 0xB6, false, false, @backingInt(dst), base, index, scale, disp);
    }

    pub fn movzxRM16(self: *Encoder, dst: Reg, base: Reg, disp: i32) !void {
        try self.emitMemOp(0, 0x0F, 0xB7, false, false, @backingInt(dst), base, null, 1, disp);
    }

    pub fn movzxRM16Sib(self: *Encoder, dst: Reg, base: Reg, index: Reg, scale: u8, disp: i32) !void {
        try self.emitMemOp(0, 0x0F, 0xB7, false, false, @backingInt(dst), base, index, scale, disp);
    }

    pub fn leaRM64(self: *Encoder, dst: Reg, base: Reg, disp: i32) !void {
        const d = @backingInt(dst);
        const b = @backingInt(base);
        try self.rex(true, d >= 8, b >= 8);
        try self.byte(0x8D);
        try self.modrmDisp(d, base, disp);
    }

    pub fn leaRM64Sib(self: *Encoder, dst: Reg, base: Reg, index: Reg, scale: u8, disp: i32) !void {
        try self.emitMemOp(0, 0x8D, null, true, false, @backingInt(dst), base, index, scale, disp);
    }

    pub fn leaRM32(self: *Encoder, dst: Reg, base: Reg, disp: i32) !void {
        const d = @backingInt(dst);
        const b = @backingInt(base);
        try self.rex(false, d >= 8, b >= 8);
        try self.byte(0x8D);
        try self.modrmDisp(d, base, disp);
    }

    pub fn leaRM32Sib(self: *Encoder, dst: Reg, base: Reg, index: Reg, scale: u8, disp: i32) !void {
        try self.emitMemOp(0, 0x8D, null, false, false, @backingInt(dst), base, index, scale, disp);
    }

    fn binOpRR64(self: *Encoder, opcode: u8, dst: Reg, src: Reg) !void {
        const d = @backingInt(dst);
        const s = @backingInt(src);
        try self.rex(true, s >= 8, d >= 8);
        try self.byte(opcode);
        try self.byte(modrmReg(s, d));
    }

    fn binOpRR32(self: *Encoder, opcode: u8, dst: Reg, src: Reg) !void {
        const d = @backingInt(dst);
        const s = @backingInt(src);
        try self.rex(false, s >= 8, d >= 8);
        try self.byte(opcode);
        try self.byte(modrmReg(s, d));
    }

    pub fn addRR64(self: *Encoder, dst: Reg, src: Reg) !void {
        try self.binOpRR64(0x01, dst, src);
    }

    pub fn addRR32(self: *Encoder, dst: Reg, src: Reg) !void {
        try self.binOpRR32(0x01, dst, src);
    }

    pub fn subRR64(self: *Encoder, dst: Reg, src: Reg) !void {
        try self.binOpRR64(0x29, dst, src);
    }

    pub fn subRR32(self: *Encoder, dst: Reg, src: Reg) !void {
        try self.binOpRR32(0x29, dst, src);
    }

    pub fn andRR64(self: *Encoder, dst: Reg, src: Reg) !void {
        try self.binOpRR64(0x21, dst, src);
    }

    pub fn andRR32(self: *Encoder, dst: Reg, src: Reg) !void {
        try self.binOpRR32(0x21, dst, src);
    }

    pub fn orRR64(self: *Encoder, dst: Reg, src: Reg) !void {
        try self.binOpRR64(0x09, dst, src);
    }

    pub fn orRR32(self: *Encoder, dst: Reg, src: Reg) !void {
        try self.binOpRR32(0x09, dst, src);
    }

    pub fn xorRR64(self: *Encoder, dst: Reg, src: Reg) !void {
        try self.binOpRR64(0x31, dst, src);
    }

    pub fn xorRR32(self: *Encoder, dst: Reg, src: Reg) !void {
        try self.binOpRR32(0x31, dst, src);
    }

    pub fn imulRR64(self: *Encoder, dst: Reg, src: Reg) !void {
        const d = @backingInt(dst);
        const s = @backingInt(src);
        try self.rex(true, d >= 8, s >= 8);
        try self.byte(0x0F);
        try self.byte(0xAF);
        try self.byte(modrmReg(d, s));
    }

    pub fn imulRR32(self: *Encoder, dst: Reg, src: Reg) !void {
        const d = @backingInt(dst);
        const s = @backingInt(src);
        try self.rex(false, d >= 8, s >= 8);
        try self.byte(0x0F);
        try self.byte(0xAF);
        try self.byte(modrmReg(d, s));
    }

    pub fn imulRRImm32(self: *Encoder, dst: Reg, src: Reg, value: i32) !void {
        const d = @backingInt(dst);
        const s = @backingInt(src);
        try self.rex(true, d >= 8, s >= 8);
        try self.byte(0x69);
        try self.byte(modrmReg(d, s));
        try self.imm32(value);
    }

    pub fn imulRR32Imm32(self: *Encoder, dst: Reg, src: Reg, value: i32) !void {
        const d = @backingInt(dst);
        const s = @backingInt(src);
        try self.rex(false, d >= 8, s >= 8);
        try self.byte(0x69);
        try self.byte(modrmReg(d, s));
        try self.imm32(value);
    }

    pub fn cmpRR64(self: *Encoder, lhs: Reg, rhs: Reg) !void {
        const l = @backingInt(lhs);
        const r = @backingInt(rhs);
        try self.rex(true, r >= 8, l >= 8);
        try self.byte(0x39);
        try self.byte(modrmReg(r, l));
    }

    pub fn testRR64(self: *Encoder, lhs: Reg, rhs: Reg) !void {
        const l = @backingInt(lhs);
        const r = @backingInt(rhs);
        try self.rex(true, r >= 8, l >= 8);
        try self.byte(0x85);
        try self.byte(modrmReg(r, l));
    }

    pub fn cmovCondition64(self: *Encoder, cond: Condition, dst: Reg, src: Reg) !void {
        const d = @backingInt(dst);
        const s = @backingInt(src);
        try self.rex(true, d >= 8, s >= 8);
        try self.byte(0x0F);
        try self.byte(0x40 | @backingInt(cond));
        try self.byte(modrmReg(d, s));
    }

    pub fn setccAl(self: *Encoder, cond: Condition) !void {
        try self.byte(0x0F);
        try self.byte(0x90 | @backingInt(cond));
        try self.byte(0xC0);
    }

    pub fn setccReg(self: *Encoder, cond: Condition, reg: Reg) !void {
        const r = @backingInt(reg);
        if (r >= 4) {
            var value: u8 = 0x40;
            if (r >= 8) value |= 0x01;
            try self.byte(value);
        }
        try self.byte(0x0F);
        try self.byte(0x90 | @backingInt(cond));
        try self.byte(modrmReg(0, r));
    }

    fn shiftImm(self: *Encoder, reg: Reg, extension: u8, amount: u8, wide: bool) !void {
        const r = @backingInt(reg);
        try self.rex(wide, false, r >= 8);
        try self.byte(0xC1);
        try self.byte(modrmReg(extension, r));
        try self.byte(amount);
    }

    pub fn shlImm64(self: *Encoder, reg: Reg, amount: u8) !void {
        try self.shiftImm(reg, 4, amount, true);
    }

    pub fn shrImm64(self: *Encoder, reg: Reg, amount: u8) !void {
        try self.shiftImm(reg, 5, amount, true);
    }

    pub fn sarImm64(self: *Encoder, reg: Reg, amount: u8) !void {
        try self.shiftImm(reg, 7, amount, true);
    }

    pub fn shlImm32(self: *Encoder, reg: Reg, amount: u8) !void {
        try self.shiftImm(reg, 4, amount, false);
    }

    pub fn shrImm32(self: *Encoder, reg: Reg, amount: u8) !void {
        try self.shiftImm(reg, 5, amount, false);
    }

    pub fn sarImm32(self: *Encoder, reg: Reg, amount: u8) !void {
        try self.shiftImm(reg, 7, amount, false);
    }

    fn shiftCl(self: *Encoder, reg: Reg, extension: u8, wide: bool) !void {
        const r = @backingInt(reg);
        try self.rex(wide, false, r >= 8);
        try self.byte(0xD3);
        try self.byte(modrmReg(extension, r));
    }

    pub fn shlRaxCl(self: *Encoder) !void {
        try self.shiftCl(.rax, 4, true);
    }

    pub fn shrRaxCl(self: *Encoder) !void {
        try self.shiftCl(.rax, 5, true);
    }

    pub fn sarRaxCl(self: *Encoder) !void {
        try self.shiftCl(.rax, 7, true);
    }

    pub fn shlRegCl(self: *Encoder, reg: Reg) !void {
        try self.shiftCl(reg, 4, true);
    }

    pub fn shrRegCl(self: *Encoder, reg: Reg) !void {
        try self.shiftCl(reg, 5, true);
    }

    pub fn sarRegCl(self: *Encoder, reg: Reg) !void {
        try self.shiftCl(reg, 7, true);
    }

    pub fn shlRegCl32(self: *Encoder, reg: Reg) !void {
        try self.shiftCl(reg, 4, false);
    }

    pub fn shrRegCl32(self: *Encoder, reg: Reg) !void {
        try self.shiftCl(reg, 5, false);
    }

    pub fn sarRegCl32(self: *Encoder, reg: Reg) !void {
        try self.shiftCl(reg, 7, false);
    }

    pub fn andRegImm32(self: *Encoder, reg: Reg, value: i32) !void {
        try self.aluRegImm32(4, reg, value);
    }

    fn aluRegImm32(self: *Encoder, extension: u8, reg: Reg, value: i32) !void {
        const r = @backingInt(reg);
        try self.rex(false, false, r >= 8);
        if (value >= -128 and value <= 127) {
            try self.byte(0x83);
            try self.byte(modrmReg(extension, r));
            try self.byte(@truncate(@as(u32, @bitCast(value))));
            return;
        }
        try self.byte(0x81);
        try self.byte(modrmReg(extension, r));
        try self.imm32(value);
    }

    pub fn addRegImm32(self: *Encoder, reg: Reg, value: i32) !void {
        try self.aluRegImm32(0, reg, value);
    }

    pub fn subRegImm32(self: *Encoder, reg: Reg, value: i32) !void {
        try self.aluRegImm32(5, reg, value);
    }

    pub fn orRegImm32(self: *Encoder, reg: Reg, value: i32) !void {
        try self.aluRegImm32(1, reg, value);
    }

    pub fn xorRegImm32(self: *Encoder, reg: Reg, value: i32) !void {
        try self.aluRegImm32(6, reg, value);
    }

    fn aluRegImm64(self: *Encoder, extension: u8, reg: Reg, value: i32) !void {
        const r = @backingInt(reg);
        try self.rex(true, false, r >= 8);
        try self.byte(0x81);
        try self.byte(modrmReg(extension, r));
        try self.imm32(value);
    }

    pub fn addRegImm64(self: *Encoder, reg: Reg, value: i32) !void {
        try self.aluRegImm64(0, reg, value);
    }

    pub fn subRegImm64(self: *Encoder, reg: Reg, value: i32) !void {
        try self.aluRegImm64(5, reg, value);
    }

    pub fn andRegImm64(self: *Encoder, reg: Reg, value: i32) !void {
        try self.aluRegImm64(4, reg, value);
    }

    pub fn orRegImm64(self: *Encoder, reg: Reg, value: i32) !void {
        try self.aluRegImm64(1, reg, value);
    }

    pub fn xorRegImm64(self: *Encoder, reg: Reg, value: i32) !void {
        try self.aluRegImm64(6, reg, value);
    }

    pub fn cmpRegImm64(self: *Encoder, reg: Reg, value: i32) !void {
        try self.aluRegImm64(7, reg, value);
    }

    pub fn divRR64(self: *Encoder, divisor: Reg) !void {
        const r = @backingInt(divisor);
        try self.rex(true, false, r >= 8);
        try self.byte(0xF7);
        try self.byte(modrmReg(6, r));
    }

    pub fn idivRR64(self: *Encoder, divisor: Reg) !void {
        const r = @backingInt(divisor);
        try self.rex(true, false, r >= 8);
        try self.byte(0xF7);
        try self.byte(modrmReg(7, r));
    }

    pub fn cqo(self: *Encoder) !void {
        try self.byte(0x48);
        try self.byte(0x99);
    }

    pub fn movsxd64(self: *Encoder, dst: Reg, src: Reg) !void {
        const d = @backingInt(dst);
        const s = @backingInt(src);
        try self.rex(true, d >= 8, s >= 8);
        try self.byte(0x63);
        try self.byte(modrmReg(d, s));
    }

    pub fn movsx64From8(self: *Encoder, dst: Reg, src: Reg) !void {
        const d = @backingInt(dst);
        const s = @backingInt(src);
        try self.rex(true, d >= 8, s >= 8);
        try self.byte(0x0F);
        try self.byte(0xBE);
        try self.byte(modrmReg(d, s));
    }

    pub fn movsx64From16(self: *Encoder, dst: Reg, src: Reg) !void {
        const d = @backingInt(dst);
        const s = @backingInt(src);
        try self.rex(true, d >= 8, s >= 8);
        try self.byte(0x0F);
        try self.byte(0xBF);
        try self.byte(modrmReg(d, s));
    }

    pub fn subRspImm32(self: *Encoder, amount: u32) !void {
        try self.rex(true, false, false);
        if (amount <= 127) {
            try self.byte(0x83);
            try self.byte(0xEC);
            try self.byte(@intCast(amount));
            return;
        }
        try self.byte(0x81);
        try self.byte(0xEC);
        try self.imm32u(amount);
    }

    pub fn addRspImm32(self: *Encoder, amount: u32) !void {
        try self.rex(true, false, false);
        if (amount <= 127) {
            try self.byte(0x83);
            try self.byte(0xC4);
            try self.byte(@intCast(amount));
            return;
        }
        try self.byte(0x81);
        try self.byte(0xC4);
        try self.imm32u(amount);
    }

    pub fn movssLoad(self: *Encoder, xmm: u8, base: Reg, disp: i32) !void {
        try self.emitMemOp(0xF3, 0x0F, 0x10, false, false, xmm, base, null, 1, disp);
    }

    pub fn movssLoadSib(self: *Encoder, xmm: u8, base: Reg, index: Reg, scale: u8, disp: i32) !void {
        try self.emitMemOp(0xF3, 0x0F, 0x10, false, false, xmm, base, index, scale, disp);
    }

    pub fn movsdLoad(self: *Encoder, xmm: u8, base: Reg, disp: i32) !void {
        try self.emitMemOp(0xF2, 0x0F, 0x10, false, false, xmm, base, null, 1, disp);
    }

    pub fn movsdLoadSib(self: *Encoder, xmm: u8, base: Reg, index: Reg, scale: u8, disp: i32) !void {
        try self.emitMemOp(0xF2, 0x0F, 0x10, false, false, xmm, base, index, scale, disp);
    }

    pub fn movssStore(self: *Encoder, xmm: u8, base: Reg, disp: i32) !void {
        try self.emitMemOp(0xF3, 0x0F, 0x11, false, false, xmm, base, null, 1, disp);
    }

    pub fn movssStoreSib(self: *Encoder, xmm: u8, base: Reg, index: Reg, scale: u8, disp: i32) !void {
        try self.emitMemOp(0xF3, 0x0F, 0x11, false, false, xmm, base, index, scale, disp);
    }

    pub fn movsdStore(self: *Encoder, xmm: u8, base: Reg, disp: i32) !void {
        try self.emitMemOp(0xF2, 0x0F, 0x11, false, false, xmm, base, null, 1, disp);
    }

    pub fn movsdStoreSib(self: *Encoder, xmm: u8, base: Reg, index: Reg, scale: u8, disp: i32) !void {
        try self.emitMemOp(0xF2, 0x0F, 0x11, false, false, xmm, base, index, scale, disp);
    }

    pub fn movdquLoad(self: *Encoder, xmm: u8, base: Reg, disp: i32) !void {
        try self.emitMemOp(0xF3, 0x0F, 0x6F, false, false, xmm, base, null, 1, disp);
    }

    pub fn movdquStore(self: *Encoder, xmm: u8, base: Reg, disp: i32) !void {
        try self.emitMemOp(0xF3, 0x0F, 0x7F, false, false, xmm, base, null, 1, disp);
    }

    pub fn sseArith(self: *Encoder, is_f32: bool, op: SseBinaryOp, dst_xmm: u8, src_xmm: u8) !void {
        try self.byte(if (is_f32) 0xF3 else 0xF2);
        try self.rex(false, dst_xmm >= 8, src_xmm >= 8);
        try self.byte(0x0F);
        try self.byte(op.opcode());
        try self.byte(modrmReg(dst_xmm, src_xmm));
    }

    pub fn sseMov(self: *Encoder, is_f32: bool, dst_xmm: u8, src_xmm: u8) !void {
        try self.byte(if (is_f32) 0xF3 else 0xF2);
        try self.rex(false, dst_xmm >= 8, src_xmm >= 8);
        try self.byte(0x0F);
        try self.byte(0x10);
        try self.byte(modrmReg(dst_xmm, src_xmm));
    }

    pub fn ucomis(self: *Encoder, is_f32: bool, lhs_xmm: u8, rhs_xmm: u8) !void {
        if (!is_f32) try self.byte(0x66);
        try self.rex(false, lhs_xmm >= 8, rhs_xmm >= 8);
        try self.byte(0x0F);
        try self.byte(0x2E);
        try self.byte(modrmReg(lhs_xmm, rhs_xmm));
    }

    pub fn cvtsi2f(self: *Encoder, is_f32: bool, dst_xmm: u8, src_gpr: Reg) !void {
        const s = @backingInt(src_gpr);
        try self.byte(if (is_f32) 0xF3 else 0xF2);
        try self.rex(true, dst_xmm >= 8, s >= 8);
        try self.byte(0x0F);
        try self.byte(0x2A);
        try self.byte(modrmReg(dst_xmm, s));
    }

    pub fn cvttf2si(self: *Encoder, is_f32: bool, dst_gpr: Reg, src_xmm: u8) !void {
        const d = @backingInt(dst_gpr);
        try self.byte(if (is_f32) 0xF3 else 0xF2);
        try self.rex(true, d >= 8, src_xmm >= 8);
        try self.byte(0x0F);
        try self.byte(0x2C);
        try self.byte(modrmReg(d, src_xmm));
    }

    pub fn cvtFloatWidth(self: *Encoder, to_f64: bool, dst_xmm: u8, src_xmm: u8) !void {
        try self.byte(if (to_f64) 0xF3 else 0xF2);
        try self.rex(false, dst_xmm >= 8, src_xmm >= 8);
        try self.byte(0x0F);
        try self.byte(0x5A);
        try self.byte(modrmReg(dst_xmm, src_xmm));
    }

    pub fn movdXmmToGpr32(self: *Encoder, dst_gpr: Reg, src_xmm: u8) !void {
        const d = @backingInt(dst_gpr);
        try self.byte(0x66);
        try self.rex(false, src_xmm >= 8, d >= 8);
        try self.byte(0x0F);
        try self.byte(0x7E);
        try self.byte(modrmReg(src_xmm, d));
    }

    pub fn movqXmmToGpr64(self: *Encoder, dst_gpr: Reg, src_xmm: u8) !void {
        const d = @backingInt(dst_gpr);
        try self.byte(0x66);
        try self.rex(true, src_xmm >= 8, d >= 8);
        try self.byte(0x0F);
        try self.byte(0x7E);
        try self.byte(modrmReg(src_xmm, d));
    }

    pub fn movqGprToXmm64(self: *Encoder, dst_xmm: u8, src_gpr: Reg) !void {
        const s = @backingInt(src_gpr);
        try self.byte(0x66);
        try self.rex(true, dst_xmm >= 8, s >= 8);
        try self.byte(0x0F);
        try self.byte(0x6E);
        try self.byte(modrmReg(dst_xmm, s));
    }

    pub fn movdGprToXmm32(self: *Encoder, dst_xmm: u8, src_gpr: Reg) !void {
        const s = @backingInt(src_gpr);
        try self.byte(0x66);
        try self.rex(false, dst_xmm >= 8, s >= 8);
        try self.byte(0x0F);
        try self.byte(0x6E);
        try self.byte(modrmReg(dst_xmm, s));
    }

    pub fn callReg(self: *Encoder, reg: Reg) !void {
        const r = @backingInt(reg);
        try self.rex(false, false, r >= 8);
        try self.byte(0xFF);
        try self.byte(modrmReg(2, r));
    }

    pub fn jmpReg(self: *Encoder, reg: Reg) !void {
        const r = @backingInt(reg);
        try self.rex(false, false, r >= 8);
        try self.byte(0xFF);
        try self.byte(modrmReg(4, r));
    }

    pub fn callRel32Placeholder(self: *Encoder) !usize {
        try self.byte(0xE8);
        const field = self.code.items.len;
        try self.code.appendSlice(self.gpa, &[_]u8{ 0, 0, 0, 0 });
        return field;
    }

    pub fn jmpRel32Placeholder(self: *Encoder) !usize {
        try self.byte(0xE9);
        const field = self.code.items.len;
        try self.code.appendSlice(self.gpa, &[_]u8{ 0, 0, 0, 0 });
        return field;
    }

    pub fn jccRel32Placeholder(self: *Encoder, cond: Condition) !usize {
        try self.byte(0x0F);
        try self.byte(0x80 | @backingInt(cond));
        const field = self.code.items.len;
        try self.code.appendSlice(self.gpa, &[_]u8{ 0, 0, 0, 0 });
        return field;
    }

    pub fn patchRel32(self: *Encoder, field: usize, displacement: i32) void {
        std.mem.writeInt(i32, self.code.items[field..][0..4], displacement, .little);
    }
};
