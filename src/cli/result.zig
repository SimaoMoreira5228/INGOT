const std = @import("std");
const ingot = @import("ingot");
const types = ingot.types;
const interp = ingot.interp;

const Allocator = std.mem.Allocator;
const Io = std.Io;

fn writeResultValue(w: anytype, alloc: Allocator, result: interp.Result) !void {
    const ty = result.ty;
    if (ty.isVoid()) return;
    if (result.poison) {
        try w.writeAll("poison");
        return;
    }
    if (ty.isTuple()) {
        for (result.elements, 0..) |element, i| {
            if (i > 0) try w.writeAll(", ");
            try writeResultValue(w, alloc, element);
        }
        return;
    }
    if (ty.isVector()) {
        try w.writeAll("[");
        for (result.elements, 0..) |element, i| {
            if (i > 0) try w.writeAll(", ");
            try writeResultValue(w, alloc, element);
        }
        try w.writeAll("]");
        return;
    }
    if (ty.isInt()) {
        if (ty.bits > 128) {
            const limbs = result.wide orelse return error.UnsupportedType;
            const decimal = try interp.wide.formatDecimal(alloc, ty, limbs);
            defer alloc.free(decimal);
            try w.writeAll(decimal);
        } else if (ty.bits == 1) {
            try w.print("{d}", .{result.bits & 1});
        } else if (ty.bits >= 128) {
            const signed: i128 = @bitCast(result.bits);
            try w.print("{d}", .{signed});
        } else {
            const shift: u7 = @intCast(@as(u16, 128) - ty.bits);
            const signed: i128 = @as(i128, @bitCast(result.bits << shift)) >> shift;
            try w.print("{d}", .{signed});
        }
    } else if (ty.isFloat()) {
        if (ty.isBf16()) {
            const bits: u16 = @truncate(result.bits);
            const value: f32 = @bitCast(types.bf16ToF32Bits(bits));
            try w.print("{d}", .{@as(f64, value)});
            return;
        }
        switch (ty.bits) {
            16 => {
                const bits: u16 = @truncate(result.bits);
                const value: f16 = @bitCast(bits);
                try w.print("{d}", .{@as(f64, value)});
            },
            32 => {
                const bits: u32 = @truncate(result.bits);
                const value: f32 = @bitCast(bits);
                try w.print("{d}", .{@as(f64, value)});
            },
            64 => {
                const bits: u64 = @truncate(result.bits);
                const value: f64 = @bitCast(bits);
                try w.print("{d}", .{value});
            },
            else => return error.UnsupportedType,
        }
    } else if (ty.isPointer()) {
        try w.print("0x{x}", .{@as(u64, @truncate(result.bits))});
    } else {
        return error.UnsupportedType;
    }
}

pub fn printResult(alloc: Allocator, io: Io, result: interp.Result) !void {
    var buf: [512]u8 = undefined;
    var fw: Io.File.Writer = .init(.stdout(), io, &buf);
    const w = &fw.interface;
    if (result.ty.isVoid()) {
        try w.flush();
        return;
    }
    try writeResultValue(w, alloc, result);
    try w.writeAll("\n");
    try w.flush();
}
