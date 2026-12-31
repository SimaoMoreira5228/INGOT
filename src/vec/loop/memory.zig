const std = @import("std");
const legality = @import("legality.zig");
const ir = @import("../../ir/mod.zig");
const loops_mod = @import("../../analysis/loops.zig");

const Value = ir.Value;
const Type = ir.Type;

pub const marker_prefix = "__ingot_loop_vec";

pub const AccessKind = enum {
    load,
    // NOTE: the address does not move with the loop, so the value is loaded once and splatted.
    invariant_load,
    store,
};

pub const Dependence = enum {
    independent,
    same_lane,
    carried,
    checked_at_run_time,
};

pub fn dependence(a: anytype, b: anytype) Dependence {
    if (a.kind != .store and b.kind != .store) return .independent;
    const root_a = classifyRoot(a.root);
    const root_b = classifyRoot(b.root);
    const invariant = a.kind == .invariant_load or b.kind == .invariant_load;
    if (sameRoot(root_a, root_b)) {
        if (invariant) return .checked_at_run_time;
        return if (a.const_offset == b.const_offset) .same_lane else .carried;
    }
    if (isKnownRoot(root_a) and isKnownRoot(root_b)) return .independent;
    return .checked_at_run_time;
}

pub fn definedOutside(value: *const Value, loop: *const loops_mod.Loop) bool {
    const block = value.block orelse return true;
    return !loops_mod.contains(loop, block.id);
}

pub const IvExt = enum {
    none,
    sext,
    zext,
};

pub const ResolvedAccess = struct {
    kind: AccessKind,
    instruction: *Value,
    root: *Value,
    const_offset: i128,
    iv_ext: IvExt,
    elem_size: u32,
    alignment: u32,
    alias_class: u32,
    scope: u32,
    scope_kind: ir.ScopeKind,
    source_loc: ?ir.SourceLoc,
};

pub const RootKind = enum {
    global,
    alloca,
    unknown,
};

pub const Root = struct {
    kind: RootKind,
    id: usize,
};

pub fn classifyRoot(value: *Value) Root {
    var current = value;
    while (current.op == .bitcast and current.operands.len == 1) {
        const next = current.operands[0];
        if (!next.ty.isPointer() and !next.ty.isInt()) break;
        current = next;
    }

    return switch (current.op) {
        .global_addr => switch (current.extra) {
            .global => |global| .{
                .kind = if (global.isSymbolAlias()) .unknown else .global,
                .id = @intFromPtr(global),
            },
            else => .{ .kind = .unknown, .id = @intFromPtr(current) },
        },
        .alloca => .{ .kind = .alloca, .id = @intFromPtr(current) },
        else => .{ .kind = .unknown, .id = @intFromPtr(current) },
    };
}

pub fn sameRoot(a: Root, b: Root) bool {
    return a.kind == b.kind and a.id == b.id;
}

pub fn isKnownRoot(root: Root) bool {
    return root.kind != .unknown;
}

const Linear = struct {
    root: ?*Value = null,
    iv_coeff: i128 = 0,
    const_val: i128 = 0,
    iv_ext: IvExt = .none,
};

pub fn resolveAccess(
    pointer: *Value,
    iv: *Value,
    loop: *const loops_mod.Loop,
    access_ty: *const Type,
) ?struct { root: *Value, const_offset: i128, iv_ext: IvExt, elem_size: u32 } {
    const elem_size = access_ty.sizeBytes();
    if (elem_size == 0) return null;

    const linear = linearValue(pointer, iv, loop, 0) orelse return null;
    const root = linear.root orelse return null;
    if (linear.iv_coeff != @as(i128, elem_size)) return null;
    if (std.math.cast(i64, linear.const_val) == null) return null;
    if (!root.ty.isPointer() and !(root.ty.isInt() and root.ty.bits == 64)) return null;
    if (iv.ty.bits != 64 and linear.iv_ext == .none) return null;
    if (!definedOutside(root, loop)) return null;
    return .{
        .root = root,
        .const_offset = linear.const_val,
        .iv_ext = linear.iv_ext,
        .elem_size = elem_size,
    };
}

fn linearValue(value: *Value, iv: *Value, loop: *const loops_mod.Loop, depth: usize) ?Linear {
    if (depth > 512) return null;
    if (value == iv) return .{ .iv_coeff = 1 };
    if (value.op == .const_int) {
        const constant = constIntValue(value) orelse return null;
        return .{ .const_val = constant };
    }
    if (value.block == null or !loops_mod.contains(loop, value.block.?.id)) {
        return .{ .root = value };
    }
    if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return null;
    if (!legality.flagsEmpty(value)) return null;

    switch (value.op) {
        .add => {
            return combine(value, iv, loop, depth, 1);
        },
        .sub => {
            return combine(value, iv, loop, depth, -1);
        },
        .ptradd => {
            if (value.operands.len != 2) return null;
            const base = linearValue(value.operands[0], iv, loop, depth + 1) orelse return null;
            const offset = linearValue(value.operands[1], iv, loop, depth + 1) orelse return null;
            if (offset.root != null) return null;
            var result = base;
            result.iv_coeff = std.math.add(i128, result.iv_coeff, offset.iv_coeff) catch return null;
            result.const_val = std.math.add(i128, result.const_val, offset.const_val) catch return null;
            if (result.iv_coeff != 0 and offset.iv_ext != .none) {
                result.iv_ext = offset.iv_ext;
            }
            return result;
        },
        .mul => {
            if (value.operands.len != 2) return null;
            const lhs = linearValue(value.operands[0], iv, loop, depth + 1) orelse return null;
            const rhs = linearValue(value.operands[1], iv, loop, depth + 1) orelse return null;
            if (lhs.root != null or rhs.root != null) return null;

            const lhs_const = lhs.iv_coeff == 0;
            const rhs_const = rhs.iv_coeff == 0;
            if (lhs_const and rhs_const) {
                return .{ .const_val = std.math.mul(i128, lhs.const_val, rhs.const_val) catch return null };
            }
            if (lhs_const) return scale(lhs.const_val, rhs);
            if (rhs_const) return scale(rhs.const_val, lhs);
            return null;
        },
        .shl => {
            if (value.operands.len != 2) return null;
            const lhs = linearValue(value.operands[0], iv, loop, depth + 1) orelse return null;
            const rhs = linearValue(value.operands[1], iv, loop, depth + 1) orelse return null;
            if (lhs.root != null or rhs.root != null or rhs.iv_coeff != 0 or rhs.const_val < 0 or rhs.const_val >= 64) {
                return null;
            }
            const factor: i128 = @as(i128, 1) << @intCast(rhs.const_val);
            return scale(factor, lhs);
        },
        .sext, .zext, .trunc => {
            if (value.operands.len != 1) return null;
            const source = value.operands[0];
            const operand = linearValue(source, iv, loop, depth + 1) orelse return null;
            if (operand.root != null) return null;
            if (operand.iv_coeff == 0) {
                return .{ .const_val = convertConstant(value.op, operand.const_val, source.ty.bits) };
            }
            if (source == iv or extensionDistributes(value.op, source, iv)) {
                return .{
                    .iv_coeff = operand.iv_coeff,
                    .const_val = operand.const_val,
                    .iv_ext = switch (value.op) {
                        .sext => .sext,
                        .zext => .zext,
                        else => .none,
                    },
                };
            }
            return null;
        },
        .bitcast => {
            if (value.operands.len != 1) return null;
            const inner = value.operands[0];
            if (!inner.ty.isPointer() and !inner.ty.isInt()) return null;
            return linearValue(inner, iv, loop, depth + 1);
        },
        else => return null,
    }
}

// NOTE: extending `iv + c` equals extending `iv` and adding `c` only while the narrow sum cannot wrap.
fn extensionDistributes(extension: ir.Op, value: *const Value, iv: *const Value) bool {
    if (value == iv) return true;
    if (value.op != .add and value.op != .sub) return false;
    if (value.operands.len != 2) return false;
    const constant_first = value.op == .add and value.operands[0].op == .const_int;
    const constant = value.operands[if (constant_first) 0 else 1];
    const variable = value.operands[if (constant_first) 1 else 0];
    if (constant.op != .const_int) return false;
    const cannot_wrap = switch (extension) {
        .sext => value.flags.nsw,
        // NOTE: the constant is read as signed, which a negative one added without wrapping is not.
        .zext => value.flags.nuw and (constIntValue(constant) orelse -1) >= 0,
        else => false,
    };
    return cannot_wrap and extensionDistributes(extension, variable, iv);
}

fn combine(
    value: *Value,
    iv: *Value,
    loop: *const loops_mod.Loop,
    depth: usize,
    sign: i128,
) ?Linear {
    if (value.operands.len != 2) return null;
    const lhs = linearValue(value.operands[0], iv, loop, depth + 1) orelse return null;
    const rhs = linearValue(value.operands[1], iv, loop, depth + 1) orelse return null;
    if (sign < 0 and rhs.root != null) return null;
    if (lhs.root != null and rhs.root != null) return null;

    var result = lhs;
    if (result.root == null and rhs.root != null) result.root = rhs.root;
    const scaled_coeff = std.math.mul(i128, sign, rhs.iv_coeff) catch return null;
    const scaled_const = std.math.mul(i128, sign, rhs.const_val) catch return null;
    result.iv_coeff = std.math.add(i128, result.iv_coeff, scaled_coeff) catch return null;
    result.const_val = std.math.add(i128, result.const_val, scaled_const) catch return null;
    if (rhs.iv_coeff != 0 and rhs.iv_ext != .none) {
        result.iv_ext = rhs.iv_ext;
    }
    return result;
}

fn scale(factor: i128, value: Linear) ?Linear {
    return .{
        .root = value.root,
        .iv_coeff = std.math.mul(i128, value.iv_coeff, factor) catch return null,
        .const_val = std.math.mul(i128, value.const_val, factor) catch return null,
        .iv_ext = value.iv_ext,
    };
}

fn convertConstant(op: ir.Op, value: i128, from_bits: u16) i128 {
    if (from_bits == 0 or from_bits > 127) return value;
    const mask: u128 = (@as(u128, 1) << @intCast(from_bits)) - 1;
    const raw: u128 = @bitCast(value);
    const masked = raw & mask;
    return switch (op) {
        .sext => blk: {
            const sign_bit: u128 = @as(u128, 1) << @intCast(from_bits - 1);
            if ((masked & sign_bit) == 0) break :blk @as(i128, @intCast(masked));
            const extended = masked | ~mask;
            break :blk @as(i128, @bitCast(extended));
        },
        .zext => @as(i128, @intCast(masked)),
        .trunc => @as(i128, @bitCast(masked)),
        else => value,
    };
}

pub fn constIntValue(value: *const Value) ?i128 {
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
