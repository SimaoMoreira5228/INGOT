const std = @import("std");
const ir = @import("../ir/ir.zig");
const slp_memory = @import("slp_memory.zig");
const vec_unit = @import("vec_unit");
const vec_query = @import("vec_query.zig");

const Value = ir.Value;
const Block = ir.Block;
const Type = ir.Type;
const flagsEmpty = slp_memory.flagsEmpty;
const resolvePointer = slp_memory.resolvePointer;

pub const max_lanes: usize = 16;
const max_tree_depth: usize = 128;

pub const PlanKind = enum {
    load,
    splat,
    op,
};

pub const PlanNode = struct {
    kind: PlanKind,
    op: ir.Op = .param,
    operand_indices: [2]usize = .{ 0, 0 },
    operand_count: u8 = 0,
    scalar_operand: ?*Value = null,
    base: ?*Value = null,
    start_offset: i128 = 0,
    alignment: u32 = 1,
    alias_class: u32 = 0,
    scope: u32 = 0,
    scope_kind: ir.ScopeKind = .none,
    source_loc: ?ir.SourceLoc = null,
};

pub const MatchContext = struct {
    temp: std.mem.Allocator,
    block: *Block,
    scalar_ty: *const Type,
    elem_size: u32,
    lanes: usize,
    uses: []const u32,
    unit: *const vec_unit.VecUnit,
    lane: vec_unit.Lane,
    plan: std.ArrayList(PlanNode) = .empty,
    remove_values: std.ArrayList(*Value) = .empty,

    fn addSplat(self: *MatchContext, scalar: *Value, loc: ?ir.SourceLoc) !usize {
        for (self.plan.items, 0..) |node, index| {
            if (node.kind != .splat) continue;
            if (node.scalar_operand.? == scalar) return index;
        }
        try self.plan.append(self.temp, .{
            .kind = .splat,
            .scalar_operand = scalar,
            .source_loc = loc,
        });
        return self.plan.items.len - 1;
    }

    fn removeValue(self: *MatchContext, value: *Value) !void {
        try self.remove_values.append(self.temp, value);
    }
};

pub fn matchNode(
    ctx: *MatchContext,
    values: []*Value,
    depth: usize,
    fallback_loc: ?ir.SourceLoc,
) std.mem.Allocator.Error!?usize {
    if (depth > max_tree_depth) return null;
    if (values.len != ctx.lanes) return null;

    for (values) |value| {
        if (!value.ty.eql(ctx.scalar_ty)) return null;
        if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return null;
    }

    var all_same = true;
    for (values[1..]) |value| {
        if (value != values[0]) {
            all_same = false;
            break;
        }
    }
    if (all_same) {
        if (!ctx.unit.supports("splat", ctx.lane.elem_kind, ctx.lane.bits)) return null;
        return try ctx.addSplat(values[0], values[0].source_loc orelse fallback_loc);
    }

    if (allConstantsEqual(values)) {
        if (!ctx.unit.supports("splat", ctx.lane.elem_kind, ctx.lane.bits)) return null;
        return try ctx.addSplat(values[0], values[0].source_loc orelse fallback_loc);
    }

    var all_loads = true;
    for (values) |value| {
        if (value.op != .load) {
            all_loads = false;
            break;
        }
    }
    if (all_loads) {
        if (!ctx.unit.supports("load", ctx.lane.elem_kind, ctx.lane.bits)) return null;
        return try matchLoads(ctx, values, fallback_loc);
    }

    const op = values[0].op;
    for (values[1..]) |value| {
        if (value.op != op) return null;
    }
    const op_name = vec_query.opName(op) orelse return null;
    if (!ctx.unit.supports(op_name, ctx.lane.elem_kind, ctx.lane.bits)) return null;

    if (isUnaryFloatOp(op)) {
        if (ctx.scalar_ty.kind != .float) return null;
        return try matchUnary(ctx, values, op, depth, fallback_loc);
    }
    if (isBinaryIntOp(op)) {
        if (!ctx.scalar_ty.isInt()) return null;
        return try matchBinary(ctx, values, op, depth, fallback_loc);
    }
    if (isBinaryFloatOp(op)) {
        if (ctx.scalar_ty.kind != .float) return null;
        return try matchBinary(ctx, values, op, depth, fallback_loc);
    }
    return null;
}

fn matchUnary(
    ctx: *MatchContext,
    values: []*Value,
    op: ir.Op,
    depth: usize,
    fallback_loc: ?ir.SourceLoc,
) std.mem.Allocator.Error!?usize {
    var operands: [max_lanes]*Value = undefined;
    for (values, 0..) |value, lane| {
        if (!treeNodeUsable(ctx, value)) return null;
        if (value.operands.len != 1) return null;
        operands[lane] = value.operands[0];
    }

    const loc = values[0].source_loc orelse fallback_loc;
    const operand_index = (try matchNode(ctx, operands[0..ctx.lanes], depth + 1, loc)) orelse return null;
    for (values) |value| {
        try ctx.removeValue(value);
    }

    try ctx.plan.append(ctx.temp, .{
        .kind = .op,
        .op = op,
        .operand_indices = .{ operand_index, 0 },
        .operand_count = 1,
        .source_loc = loc,
    });
    return ctx.plan.items.len - 1;
}

fn matchBinary(
    ctx: *MatchContext,
    values: []*Value,
    op: ir.Op,
    depth: usize,
    fallback_loc: ?ir.SourceLoc,
) std.mem.Allocator.Error!?usize {
    var lhs: [max_lanes]*Value = undefined;
    var rhs: [max_lanes]*Value = undefined;
    for (values, 0..) |value, lane| {
        if (!treeNodeUsable(ctx, value)) return null;
        if (value.operands.len != 2) return null;
        lhs[lane] = value.operands[0];
        rhs[lane] = value.operands[1];
    }

    const loc = values[0].source_loc orelse fallback_loc;
    const lhs_index = (try matchNode(ctx, lhs[0..ctx.lanes], depth + 1, loc)) orelse return null;
    const rhs_index = (try matchNode(ctx, rhs[0..ctx.lanes], depth + 1, loc)) orelse return null;
    for (values) |value| {
        try ctx.removeValue(value);
    }

    try ctx.plan.append(ctx.temp, .{
        .kind = .op,
        .op = op,
        .operand_indices = .{ lhs_index, rhs_index },
        .operand_count = 2,
        .source_loc = loc,
    });
    return ctx.plan.items.len - 1;
}

fn matchLoads(
    ctx: *MatchContext,
    values: []*Value,
    fallback_loc: ?ir.SourceLoc,
) std.mem.Allocator.Error!?usize {
    var base: ?*Value = null;
    var load_start: i128 = 0;
    var alignment: u32 = std.math.maxInt(u32);
    var alias_class: u32 = 0;
    var scope: u32 = 0;
    var scope_kind: ir.ScopeKind = .none;

    for (values, 0..) |value, lane| {
        if (value.op != .load) return null;
        if (value.block != ctx.block) return null;
        if (value.operands.len != 1) return null;
        if (!flagsEmpty(value)) return null;
        if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return null;
        if (!useCountIs(ctx.uses, value, 1)) return null;

        const memory = switch (value.extra) {
            .memory => |info| info,
            else => return null,
        };
        if (memory.volatile_) return null;
        if (memory.alignment < ctx.elem_size) return null;
        if (!std.math.isPowerOfTwo(memory.alignment)) return null;

        const resolved = resolvePointer(value.operands[0]) orelse return null;
        if (lane == 0) {
            base = resolved.base;
            load_start = resolved.offset;
            alias_class = memory.alias_class;
            scope = memory.scope;
            scope_kind = memory.scope_kind;
            if (@rem(load_start, @as(i128, ctx.elem_size)) != 0) return null;
            if (std.math.cast(i64, load_start) == null) return null;
        } else {
            if (resolved.base != base.?) return null;
            const lane_offset = @as(i128, lane) * @as(i128, ctx.elem_size);
            const expected = std.math.add(i128, load_start, lane_offset) catch return null;
            if (resolved.offset != expected) return null;
            if (memory.alias_class != alias_class or memory.scope != scope or memory.scope_kind != scope_kind) return null;
        }
        alignment = @min(alignment, memory.alignment);
    }

    for (values) |value| {
        try ctx.removeValue(value);
    }

    const loc = values[0].source_loc orelse fallback_loc;
    try ctx.plan.append(ctx.temp, .{
        .kind = .load,
        .base = base.?,
        .start_offset = load_start,
        .alignment = alignment,
        .alias_class = alias_class,
        .scope = scope,
        .scope_kind = scope_kind,
        .source_loc = loc,
    });
    return ctx.plan.items.len - 1;
}

fn treeNodeUsable(ctx: *MatchContext, value: *Value) bool {
    if (value.block != ctx.block) return false;
    if (!flagsEmpty(value)) return false;
    if (value.extra != .none) return false;
    if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return false;
    return useCountIs(ctx.uses, value, 1);
}

fn useCountIs(uses: []const u32, value: *const Value, expected: u32) bool {
    const id: usize = @intCast(value.id);
    if (id >= uses.len) return false;
    return uses[id] == expected;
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

fn isUnaryFloatOp(op: ir.Op) bool {
    return op == .fneg or op == .fabs;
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
