const std = @import("std");
const ir = @import("../../ir/mod.zig");

const Value = ir.Value;

const max_pointer_steps: usize = 4096;

pub const ResolvedPointer = struct {
    base: *Value,
    offset: i128,
};

pub const RootKind = enum {
    alloca,
    global,
    unknown,
};

pub const Root = struct {
    kind: RootKind,
    id: usize,
};

pub fn flagsEmpty(value: *const Value) bool {
    return ir.flagsToBits(value.flags) == 0;
}

pub fn resolvePointer(pointer: *Value) ?ResolvedPointer {
    var current = pointer;
    var offset: i128 = 0;
    var steps: usize = 0;

    while (current.op == .ptradd) {
        if (steps >= max_pointer_steps) return null;
        steps += 1;
        if (!pointerValueClean(current)) return null;
        if (current.operands.len != 2) return null;

        const delta = constIntValue(current.operands[1]) orelse break;
        offset = std.math.add(i128, offset, delta) catch return null;
        current = current.operands[0];
    }

    if (!pointerValueClean(current)) return null;
    if (!current.ty.isPointer()) return null;
    return .{ .base = current, .offset = offset };
}

fn pointerValueClean(value: *const Value) bool {
    if (!flagsEmpty(value)) return false;
    if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return false;
    return true;
}

fn constIntValue(value: *const Value) ?i128 {
    if (value.op != .const_int) return null;
    if (!value.ty.isInt()) return null;
    if (value.ty.bits == 0 or value.ty.bits > 128) return null;

    const bytes = switch (value.extra) {
        .int_const => |data| data,
        else => return null,
    };
    if (bytes.len > 16) return null;

    var raw: u128 = 0;
    for (bytes, 0..) |byte, index| {
        const shift: u7 = @intCast(index * 8);
        raw |= @as(u128, byte) << shift;
    }

    const bits = value.ty.bits;
    if (bits == 128) return @bitCast(raw);
    const sign_bit: u128 = @as(u128, 1) << @intCast(bits - 1);
    const mask: u128 = (sign_bit - 1) | sign_bit;
    raw &= mask;
    if ((raw & sign_bit) != 0) raw |= ~mask;
    return @bitCast(raw);
}

pub fn rootOf(value: *const Value) Root {
    return switch (value.op) {
        .alloca => .{ .kind = .alloca, .id = @intFromPtr(value) },
        .global_addr => switch (value.extra) {
            .global => |global| .{
                .kind = if (global.isSymbolAlias()) .unknown else .global,
                .id = @intFromPtr(global),
            },
            else => .{ .kind = .unknown, .id = @intFromPtr(value) },
        },
        else => .{ .kind = .unknown, .id = @intFromPtr(value) },
    };
}

fn rangesOverlap(a_offset: i128, a_size: u32, b_offset: i128, b_size: u32) bool {
    const a_end = std.math.add(i128, a_offset, @as(i128, a_size)) catch return true;
    const b_end = std.math.add(i128, b_offset, @as(i128, b_size)) catch return true;
    return a_offset < b_end and b_offset < a_end;
}

pub fn mayAlias(a_root: Root, a_offset: i128, a_size: u32, b_root: Root, b_offset: i128, b_size: u32) bool {
    if (a_root.kind == b_root.kind and a_root.id == b_root.id) {
        return rangesOverlap(a_offset, a_size, b_offset, b_size);
    }
    if (a_root.kind != .unknown and b_root.kind != .unknown) return false;
    return true;
}
