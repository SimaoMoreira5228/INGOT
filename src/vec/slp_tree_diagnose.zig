const std = @import("std");
const ir = @import("../ir/ir.zig");
const slp_memory = @import("slp_memory.zig");
const vec_unit = @import("vec_unit");
const vec_query = @import("vec_query.zig");

const Value = ir.Value;
const Block = ir.Block;
const Type = ir.Type;

const max_lanes: usize = 16;
const max_tree_depth: usize = 128;

pub const Diagnosis = struct {
    message: []const u8,
    hint: ?[]const u8,
};

pub fn analyzeTree(
    temp: std.mem.Allocator,
    block: *Block,
    values: []*Value,
    scalar_ty: *const Type,
    uses: []const u32,
    unit: *const vec_unit.VecUnit,
    lane: vec_unit.Lane,
    depth: usize,
) std.mem.Allocator.Error!?Diagnosis {
    if (depth > max_tree_depth) {
        return .{
            .message = "legality: SLP expression tree exceeds the depth limit",
            .hint = "simplify the expression tree across lanes",
        };
    }
    if (values.len != 0 and values.len > max_lanes) return genericTree();

    for (values) |value| {
        if (!value.ty.eql(scalar_ty)) {
            return .{
                .message = "legality: lane value types do not match",
                .hint = "use the same scalar type in every lane",
            };
        }
        if (value.secret) {
            return .{
                .message = "legality: secret values cannot be SLP vectorized",
                .hint = "keep secret operations scalar",
            };
        }
        if (value.frame_state.len != 0) {
            return .{
                .message = "legality: frame_state operands prevent SLP vectorization",
                .hint = "remove deoptimization state from the lane values",
            };
        }
        if (value.trap_code != 0) {
            return .{
                .message = "legality: trapping values cannot be SLP vectorized",
                .hint = "hoist or remove the trap from the lane values",
            };
        }
    }

    var all_same = true;
    for (values[1..]) |value| {
        if (value != values[0]) {
            all_same = false;
            break;
        }
    }
    if (all_same) {
        if (!unit.supports("splat", lane.elem_kind, lane.bits)) {
            return try unsupportedOp(temp, unit, "splat", scalar_ty);
        }
        return null;
    }

    if (allConstantsEqual(values)) {
        if (!unit.supports("splat", lane.elem_kind, lane.bits)) {
            return try unsupportedOp(temp, unit, "splat", scalar_ty);
        }
        return null;
    }
    var all_const = true;
    for (values) |value| {
        if (value.op != .const_int and value.op != .const_float) {
            all_const = false;
            break;
        }
    }
    if (all_const) {
        return .{
            .message = "legality: lane constants differ and cannot be matched",
            .hint = "use equal constants or scalar loads for the lanes",
        };
    }

    var all_loads = true;
    for (values) |value| {
        if (value.op != .load) {
            all_loads = false;
            break;
        }
    }
    if (all_loads) {
        return try analyzeLoads(temp, block, values, scalar_ty, uses, unit, lane);
    }

    const op = values[0].op;
    for (values[1..]) |value| {
        if (value.op != op) {
            return .{
                .message = "legality: operations across lanes do not match",
                .hint = "use the same operation tree in every lane",
            };
        }
    }
    const op_name = vec_query.opName(op) orelse {
        return .{
            .message = "legality: lane operation is not vectorizable",
            .hint = "restrict lanes to arithmetic operations supported by the vector unit",
        };
    };
    if (!unit.supports(op_name, lane.elem_kind, lane.bits)) {
        return try unsupportedOp(temp, unit, op_name, scalar_ty);
    }
    if (!opValidForType(op, scalar_ty)) {
        return .{
            .message = "legality: lane operation is not valid for the scalar type",
            .hint = "use integer or floating-point operations matching the lane type",
        };
    }

    var arity: usize = 0;
    if (op == .fneg or op == .fabs) {
        arity = 1;
    } else if (isBinaryIntOp(op) or isBinaryFloatOp(op)) {
        arity = 2;
    } else {
        return .{
            .message = "legality: lane operation is not vectorizable",
            .hint = "restrict lanes to arithmetic operations supported by the vector unit",
        };
    }

    for (values) |value| {
        if (value.block != block) {
            return .{
                .message = "legality: lane value is defined in a different block",
                .hint = "compute all lanes in the same basic block",
            };
        }
        if (!slp_memory.flagsEmpty(value) or value.extra != .none) {
            return .{
                .message = "legality: lane operation carries flags or side effects",
                .hint = "remove flags and side effects from lane operations",
            };
        }
        if (useCount(uses, value) != 1) {
            return .{
                .message = "legality: scalar value has uses outside the SLP group",
                .hint = "avoid sharing lane intermediates with other instructions",
            };
        }
        if (value.operands.len != arity) {
            return .{
                .message = "legality: lane operation arity does not match",
                .hint = "use isomorphic operations in every lane",
            };
        }
    }

    var lhs: [max_lanes]*Value = undefined;
    var rhs: [max_lanes]*Value = undefined;
    for (values, 0..) |value, index| {
        lhs[index] = value.operands[0];
        if (arity == 2) rhs[index] = value.operands[1];
    }
    if (try analyzeTree(temp, block, lhs[0..values.len], scalar_ty, uses, unit, lane, depth + 1)) |diagnosis| {
        return diagnosis;
    }
    if (arity == 2) {
        if (try analyzeTree(temp, block, rhs[0..values.len], scalar_ty, uses, unit, lane, depth + 1)) |diagnosis| {
            return diagnosis;
        }
    }
    return null;
}

fn analyzeLoads(
    temp: std.mem.Allocator,
    block: *Block,
    values: []*Value,
    scalar_ty: *const Type,
    uses: []const u32,
    unit: *const vec_unit.VecUnit,
    lane: vec_unit.Lane,
) std.mem.Allocator.Error!?Diagnosis {
    const elem_size = scalar_ty.sizeBytes();
    var base: ?*Value = null;
    var start_offset: i128 = 0;
    var alias_class: u32 = 0;
    var scope: u32 = 0;
    var scope_kind: ir.ScopeKind = .none;
    for (values, 0..) |value, index| {
        if (value.op != .load) return genericTree();
        if (value.block != block) {
            return .{
                .message = "legality: load is defined in a different block",
                .hint = "compute all lane loads in the same basic block",
            };
        }
        if (value.operands.len != 1) return genericTree();
        if (!slp_memory.flagsEmpty(value)) {
            return .{
                .message = "legality: load flags prevent SLP vectorization",
                .hint = "remove flags from the scalar loads",
            };
        }
        if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) {
            return .{
                .message = "legality: secret, frame_state, or trapping load cannot be vectorized",
                .hint = "remove secret, frame_state, and trap attributes from the loads",
            };
        }
        if (useCount(uses, value) != 1) {
            return .{
                .message = "legality: scalar load has uses outside the SLP group",
                .hint = "avoid sharing lane loads with other instructions",
            };
        }
        const memory = switch (value.extra) {
            .memory => |info| info,
            else => return genericTree(),
        };
        if (memory.volatile_) {
            return .{
                .message = "legality: volatile load cannot be vectorized",
                .hint = "remove volatile from the scalar loads",
            };
        }
        if (memory.alignment < elem_size or !std.math.isPowerOfTwo(memory.alignment)) {
            return .{
                .message = "legality: load alignment below element size",
                .hint = "align each scalar load to its element size",
            };
        }
        const resolved = slp_memory.resolvePointer(value.operands[0]) orelse {
            return .{
                .message = "legality: load address is not a base plus constant offset",
                .hint = "compute load addresses with ptradd from one base",
            };
        };
        if (index == 0) {
            base = resolved.base;
            start_offset = resolved.offset;
            alias_class = memory.alias_class;
            scope = memory.scope;
            scope_kind = memory.scope_kind;
            if (@rem(start_offset, @as(i128, elem_size)) != 0) {
                return .{
                    .message = "legality: load offsets are not contiguous",
                    .hint = "load lanes at consecutive element offsets from one base",
                };
            }
        } else {
            if (resolved.base != base.?) {
                return .{
                    .message = "legality: loads use different base pointers",
                    .hint = "load lanes relative to one base pointer",
                };
            }
            const expected = std.math.add(
                i128,
                start_offset,
                @as(i128, @as(i64, @intCast(index))) * @as(i128, elem_size),
            ) catch return genericTree();
            if (resolved.offset != expected) {
                return .{
                    .message = "legality: load offsets are not contiguous",
                    .hint = "load lanes at consecutive element offsets from one base",
                };
            }
            if (memory.alias_class != alias_class or memory.scope != scope or memory.scope_kind != scope_kind) {
                return .{
                    .message = "legality: loads have mismatched alias classes or scopes",
                    .hint = "use the same alias class and scope for all lanes",
                };
            }
        }
    }
    if (!unit.supports("load", lane.elem_kind, lane.bits)) {
        return try unsupportedOp(temp, unit, "load", scalar_ty);
    }
    return null;
}

fn unsupportedOp(
    temp: std.mem.Allocator,
    unit: *const vec_unit.VecUnit,
    op_name: []const u8,
    scalar_ty: *const Type,
) std.mem.Allocator.Error!Diagnosis {
    var buf: [64]u8 = undefined;
    return .{
        .message = try std.fmt.allocPrint(
            temp,
            "legality: target vector unit {s} does not support {s} for {s}",
            .{ unit.name, op_name, scalar_ty.name(&buf) },
        ),
        .hint = "use operations and element types supported by the target SIMD unit",
    };
}

fn genericTree() Diagnosis {
    return .{
        .message = "legality: SLP group could not be proven safe to vectorize",
        .hint = "make lanes isomorphic with contiguous memory accesses and no intervening side effects",
    };
}

fn opValidForType(op: ir.Op, ty: *const Type) bool {
    if (op == .fneg or op == .fabs) return ty.kind == .float;
    if (isBinaryIntOp(op)) return ty.isInt();
    if (isBinaryFloatOp(op)) return ty.kind == .float;
    return false;
}

fn isBinaryIntOp(op: ir.Op) bool {
    return switch (op) {
        .add, .sub, .mul, .and_, .or_, .xor => true,
        else => false,
    };
}

fn isBinaryFloatOp(op: ir.Op) bool {
    return switch (op) {
        .fadd, .fsub, .fmul, .fdiv => true,
        else => false,
    };
}

fn allConstantsEqual(values: []*Value) bool {
    const first = values[0];
    if (first.op != .const_int and first.op != .const_float) return false;
    for (values[1..]) |value| {
        if (!constEqual(first, value)) return false;
    }
    return true;
}

fn constEqual(a: *const Value, b: *const Value) bool {
    if (a.op != b.op) return false;
    if (!a.ty.eql(b.ty)) return false;
    return switch (a.op) {
        .const_int => switch (a.extra) {
            .int_const => |bytes_a| switch (b.extra) {
                .int_const => |bytes_b| std.mem.eql(u8, bytes_a, bytes_b),
                else => false,
            },
            else => false,
        },
        .const_float => switch (a.extra) {
            .float_const => |bits_a| switch (b.extra) {
                .float_const => |bits_b| bits_a == bits_b,
                else => false,
            },
            else => false,
        },
        else => false,
    };
}

fn useCount(uses: []const u32, value: *const Value) u32 {
    const id: usize = @intCast(value.id);
    if (id >= uses.len) return 0;
    return uses[id];
}
