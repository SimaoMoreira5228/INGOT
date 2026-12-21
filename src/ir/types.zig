const std = @import("std");

pub const max_int_bits: u16 = 65535;

pub const Type = struct {
    kind: Kind,
    bits: u16 = 0,
    lanes: u32 = 1,
    scalable: bool = false,
    address_space: u32 = 0,
    elem: ?*const Type = null,

    pub const Kind = enum {
        void,
        int,
        float,
        ptr,
        vector,
    };

    pub fn isVoid(self: *const Type) bool {
        return self.kind == .void;
    }

    pub fn isInt(self: *const Type) bool {
        return self.kind == .int;
    }

    pub fn isFloat(self: *const Type) bool {
        return self.kind == .float;
    }

    pub fn isPtr(self: *const Type) bool {
        return self.kind == .ptr;
    }

    pub fn isVector(self: *const Type) bool {
        return self.kind == .vector;
    }

    pub fn scalar(self: *const Type) *const Type {
        return if (self.kind == .vector) self.elem.? else self;
    }

    pub fn laneBits(self: *const Type) u16 {
        return self.scalar().bits;
    }

    pub fn totalBits(self: *const Type) u32 {
        return switch (self.kind) {
            .vector => self.lanes * self.elem.?.bits,
            .ptr => 64,
            else => self.bits,
        };
    }

    pub fn sizeBytes(self: *const Type) u32 {
        return (self.totalBits() + 7) / 8;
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
            .int => std.fmt.bufPrint(buf, "i{d}", .{self.bits}) catch "i?",
            .float => std.fmt.bufPrint(buf, "f{d}", .{self.bits}) catch "f?",
            .vector => blk: {
                var ebuf: [16]u8 = undefined;
                const ename = self.elem.?.name(&ebuf);
                const prefix: []const u8 = if (self.scalable) "vs" else "v";
                break :blk std.fmt.bufPrint(buf, "{s}{d}x{s}", .{ prefix, self.lanes, ename }) catch "v?";
            },
        };
    }
};

pub const TypeKey = struct {
    kind: Type.Kind,
    bits: u16 = 0,
    lanes: u32 = 1,
    scalable: bool = false,
    address_space: u32 = 0,
    elem_kind: Type.Kind = .void,
    elem_bits: u16 = 0,
};
