const std = @import("std");

pub const max_int_bits: u16 = 65535;

pub const Type = struct {
    kind: Kind,
    bits: u16 = 0,
    lanes: u32 = 1,
    scalable: bool = false,
    address_space: u32 = 0,
    elem: ?*const Type = null,
    elems: []const *const Type = &.{},

    pub const Kind = enum {
        void,
        int,
        float,
        ptr,
        vector,
        ref,
        bf16,
        tuple,
        // NOTE: appended, since the binary format stores kinds by number.
        x87,
    };

    pub fn isVoid(self: *const Type) bool {
        return self.kind == .void;
    }

    pub fn isInt(self: *const Type) bool {
        return self.kind == .int;
    }

    pub fn isFloat(self: *const Type) bool {
        return self.kind == .float or self.kind == .bf16;
    }

    pub fn isBf16(self: *const Type) bool {
        return self.kind == .bf16;
    }

    // NOTE: not a float to `isFloat`, so that a float path refuses it unless it asks for it.
    pub fn isX87(self: *const Type) bool {
        return self.kind == .x87;
    }

    pub fn isPtr(self: *const Type) bool {
        return self.kind == .ptr;
    }

    pub fn isRef(self: *const Type) bool {
        return self.kind == .ref;
    }

    pub fn isPointer(self: *const Type) bool {
        return self.kind == .ptr or self.kind == .ref;
    }

    pub fn isVector(self: *const Type) bool {
        return self.kind == .vector;
    }

    pub fn isTuple(self: *const Type) bool {
        return self.kind == .tuple;
    }

    pub fn scalar(self: *const Type) *const Type {
        return if (self.kind == .vector) self.elem.? else self;
    }

    pub fn laneBits(self: *const Type) u16 {
        return self.scalar().bits;
    }

    pub fn totalBits(self: *const Type) u32 {
        return switch (self.kind) {
            .vector => blk: {
                const total = @as(u64, self.lanes) * self.elem.?.bits;
                break :blk @intCast(@min(total, std.math.maxInt(u32)));
            },
            .ptr, .ref => 64,
            .bf16 => 16,
            .tuple => 0,
            else => self.bits,
        };
    }

    pub fn storageSizeBytes(self: *const Type) u32 {
        if (self.kind == .int) {
            const bits = self.bits;
            if (bits <= 8) return 1;
            if (bits <= 16) return 2;
            if (bits <= 32) return 4;
            if (bits <= 64) return 8;
            return @intCast(((@as(u64, bits) + 63) / 64) * 8);
        }
        return self.sizeBytes();
    }

    pub fn sizeBytes(self: *const Type) u32 {
        if (self.kind == .vector) {
            const lanes = @as(u64, self.lanes);
            const elem_size = @as(u64, self.elem.?.sizeBytes());
            return @intCast(@min(lanes * elem_size, std.math.maxInt(u32)));
        }
        // NOTE: 80 bits of value in 16 bytes, as the x86-64 ABI lays it out.
        if (self.kind == .x87) return 16;
        const total = @as(u64, self.totalBits()) + 7;
        return @intCast(@min(total / 8, std.math.maxInt(u32)));
    }

    pub fn eql(a: *const Type, b: *const Type) bool {
        return a == b;
    }

    pub fn key(self: *const Type) TypeKey {
        const elem = self.elem;
        return .{
            .kind = self.kind,
            .bits = self.bits,
            .lanes = self.lanes,
            .scalable = self.scalable,
            .address_space = self.address_space,
            .elem_kind = if (elem) |e| e.kind else .void,
            .elem_bits = if (elem) |e| e.bits else 0,
        };
    }

    pub fn name(self: *const Type, buf: []u8) []const u8 {
        return switch (self.kind) {
            .void => "void",
            .ptr => if (self.address_space == 0) "ptr" else std.fmt.bufPrint(buf, "ptr.address_space{d}", .{self.address_space}) catch "ptr",
            .ref => if (self.address_space == 0) "ref" else std.fmt.bufPrint(buf, "ref.address_space{d}", .{self.address_space}) catch "ref",
            .bf16 => "bf16",
            .x87 => "x87",
            .int => std.fmt.bufPrint(buf, "i{d}", .{self.bits}) catch "i?",
            .float => std.fmt.bufPrint(buf, "f{d}", .{self.bits}) catch "f?",
            .vector => blk: {
                var ebuf: [512]u8 = undefined;
                const ename = self.elem.?.name(&ebuf);
                const prefix: []const u8 = if (self.scalable) "vs" else "v";
                break :blk std.fmt.bufPrint(buf, "{s}{d}x{s}", .{ prefix, self.lanes, ename }) catch "v?";
            },
            .tuple => formatTupleName(self.elems, buf),
        };
    }
};

fn formatTupleName(elems: []const *const Type, buf: []u8) []const u8 {
    if (buf.len < 2) return "?";

    var offset: usize = 0;
    buf[offset] = '(';
    offset += 1;

    for (elems, 0..) |elem, i| {
        if (i > 0) {
            if (offset + 2 >= buf.len) return "?";
            buf[offset] = ',';
            buf[offset + 1] = ' ';
            offset += 2;
        }
        var ebuf: [256]u8 = undefined;
        const ename = elem.name(&ebuf);
        if (offset + ename.len + 1 > buf.len) return "?";
        @memcpy(buf[offset .. offset + ename.len], ename);
        offset += ename.len;
    }

    buf[offset] = ')';
    offset += 1;
    return buf[0..offset];
}

pub const TypeKey = struct {
    kind: Type.Kind,
    bits: u16 = 0,
    lanes: u32 = 1,
    scalable: bool = false,
    address_space: u32 = 0,
    elem_kind: Type.Kind = .void,
    elem_bits: u16 = 0,
};

pub fn bf16ToF32Bits(bits: u16) u32 {
    return @as(u32, bits) << 16;
}

pub fn f32ToBf16Bits(bits: u32) u16 {
    const lsb: u32 = (bits >> 16) & 1;
    const rounding_bias: u32 = 0x7fff + lsb;
    return @truncate((bits +% rounding_bias) >> 16);
}
