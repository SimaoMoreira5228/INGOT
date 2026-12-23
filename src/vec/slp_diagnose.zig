const std = @import("std");
const ir = @import("../ir/ir.zig");
const slp_memory = @import("slp_memory.zig");
const slp_tree_diagnose = @import("slp_tree_diagnose.zig");
const vec_unit = @import("vec_unit");
const vec_query = @import("vec_query.zig");

const Value = ir.Value;
const Block = ir.Block;
const Type = ir.Type;
const Function = ir.Function;

const max_lanes: usize = 16;
const max_tree_depth: usize = 128;

pub const Diagnosis = slp_tree_diagnose.Diagnosis;

const StoreShape = struct {
    store: *Value,
    base: *Value,
    offset: i128,
    ty: *const Type,
    elem_size: u32,
    alignment: u32,
    alias_class: u32,
    scope: u32,
    scope_kind: ir.ScopeKind,
};

pub fn diagnoseNoRun(
    temp: std.mem.Allocator,
    func: *Function,
    block: *Block,
    unit: *const vec_unit.VecUnit,
) std.mem.Allocator.Error!Diagnosis {
    _ = func;

    var stores: std.ArrayList(*Value) = .empty;
    defer stores.deinit(temp);
    var cur = block.first;
    while (cur) |value| : (cur = value.next) {
        if (value.op != .store) continue;
        if (value.operands.len != 2) continue;
        if (value.operands[1].ty.isVector()) continue;
        try stores.append(temp, value);
    }
    if (stores.items.len == 0) return genericNoRun();

    var shapes: std.ArrayList(StoreShape) = .empty;
    defer shapes.deinit(temp);
    for (stores.items) |store| {
        const check = try inspectStore(temp, store, unit);
        if (check.reject) |diagnosis| return diagnosis;
        try shapes.append(temp, check.shape.?);
    }

    if (shapes.items.len < 2) {
        return .{
            .message = "legality: partial SLP group: only one eligible scalar store",
            .hint = "place at least two adjacent stores from the same base",
        };
    }
    if (shapes.items[0].offset != 0) {
        return .{
            .message = "legality: store run does not start at offset 0",
            .hint = "start the run at a constant offset of zero",
        };
    }

    for (shapes.items[1..], 0..) |shape, index| {
        const previous = shapes.items[index];
        if (shape.ty != previous.ty) {
            return .{
                .message = "legality: store element types do not match",
                .hint = "store lanes of the same scalar type",
            };
        }
        if (shape.base != previous.base) {
            return .{
                .message = "legality: stores use different base pointers",
                .hint = "store lanes relative to one base pointer",
            };
        }
        const expected = std.math.add(i128, previous.offset, @as(i128, previous.elem_size)) catch {
            return .{
                .message = "legality: store offsets overflow",
                .hint = "use smaller constant offsets",
            };
        };
        if (shape.offset != expected) {
            return .{
                .message = "legality: store offsets are not contiguous",
                .hint = "place stores at consecutive element offsets from one base",
            };
        }
    }

    var first: ?*Value = null;
    var last: ?*Value = null;
    for (stores.items) |store| {
        if (first == null) first = store;
        last = store;
    }
    if (first != null and last != null) {
        var scan = first;
        var saw_first = false;
        while (scan) |value| : (scan = value.next) {
            if (value == first) {
                saw_first = true;
                continue;
            }
            if (!saw_first) continue;
            if (value == last) break;
            if (value.op == .call) {
                return .{
                    .message = "legality: intervening call breaks the SLP store run",
                    .hint = "move calls out of the scalar store sequence",
                };
            }
            if (!value.op.isPure() and !isPlainLoad(value) and !isPlainStore(value)) {
                return .{
                    .message = "legality: intervening side effect breaks the SLP store run",
                    .hint = "keep the scalar stores adjacent without side effects",
                };
            }
        }
    }

    return genericNoRun();
}

pub fn diagnoseGroup(
    temp: std.mem.Allocator,
    func: *Function,
    block: *Block,
    stores: []const *Value,
    unit: *const vec_unit.VecUnit,
    uses: []const u32,
) std.mem.Allocator.Error!Diagnosis {
    _ = func;
    if (stores.len < 2) {
        return .{
            .message = "legality: partial SLP group: fewer than 2 lanes remain",
            .hint = "pad the group or vectorize only complete lane groups",
        };
    }
    if (stores.len > max_lanes) {
        return .{
            .message = "legality: SLP group exceeds the maximum lane count",
            .hint = "reduce the group to at most 16 lanes",
        };
    }

    var shapes: [max_lanes]StoreShape = undefined;
    for (stores, 0..) |store, index| {
        const check = try inspectStore(temp, store, unit);
        if (check.reject) |diagnosis| return diagnosis;
        shapes[index] = check.shape.?;
    }

    const first_shape = shapes[0];
    const scalar_ty = first_shape.ty;
    const elem_size = first_shape.elem_size;
    var scalar_buf: [64]u8 = undefined;
    const scalar_name = scalar_ty.name(&scalar_buf);
    const lane = vec_query.scalarLane(scalar_ty) orelse return genericGroup();

    if (first_shape.offset < 0 or std.math.cast(i64, first_shape.offset) == null) {
        return .{
            .message = "legality: SLP store offset must be non-negative and fit in i64",
            .hint = "use a constant non-negative store offset",
        };
    }

    for (shapes[1..stores.len], 0..) |shape, offset_index| {
        if (shape.ty != scalar_ty) {
            return .{
                .message = "legality: store element types do not match",
                .hint = "store lanes of the same scalar type",
            };
        }
        if (shape.base != first_shape.base) {
            return .{
                .message = "legality: stores use different base pointers",
                .hint = "store lanes relative to one base pointer",
            };
        }
        const expected = std.math.add(
            i128,
            first_shape.offset,
            @as(i128, @as(i64, @intCast(offset_index + 1))) * @as(i128, elem_size),
        ) catch return genericGroup();
        if (shape.offset != expected) {
            return .{
                .message = "legality: store offsets are not contiguous",
                .hint = "place stores at consecutive element offsets from one base",
            };
        }
        if (shape.alias_class != first_shape.alias_class or shape.scope != first_shape.scope or shape.scope_kind != first_shape.scope_kind) {
            return .{
                .message = "legality: stores have mismatched alias classes or scopes",
                .hint = "use the same alias class and scope for all lanes",
            };
        }
    }

    const lanes = stores.len;
    var width_ok = false;
    for (unit.total_widths) |width| {
        if (width == 0) continue;
        if (@rem(@as(u32, width), @as(u32, lane.bits)) != 0) continue;
        const lane_count = @as(u32, width) / @as(u32, lane.bits);
        if (@as(usize, @intCast(lane_count)) == lanes) width_ok = true;
    }
    if (!width_ok or !unit.hasLane(lane.elem_kind, lane.bits)) {
        return .{
            .message = try std.fmt.allocPrint(
                temp,
                "legality: no legal vector type v{d}x{s} for target vector unit {s}",
                .{ lanes, scalar_name, unit.name },
            ),
            .hint = "use a lane count and element type supported by the target vector widths",
        };
    }
    if (!unit.supports("store", lane.elem_kind, lane.bits)) {
        return .{
            .message = "legality: target vector unit does not support vector stores for this type",
            .hint = "use an element type supported by the target store operations",
        };
    }

    var roots: [max_lanes]*Value = undefined;
    for (stores, 0..) |store, index| {
        roots[index] = store.operands[1];
    }
    if (try slp_tree_diagnose.analyzeTree(
        temp,
        block,
        roots[0..lanes],
        scalar_ty,
        uses,
        unit,
        lane,
        0,
    )) |diagnosis| {
        return diagnosis;
    }

    if (try diagnoseReordering(temp, block, stores, roots[0..lanes])) |diagnosis| {
        return diagnosis;
    }

    return genericGroup();
}

const StoreCheck = struct {
    shape: ?StoreShape = null,
    reject: ?Diagnosis = null,
};

fn inspectStore(
    temp: std.mem.Allocator,
    store: *Value,
    unit: *const vec_unit.VecUnit,
) std.mem.Allocator.Error!StoreCheck {
    if (store.op != .store or store.operands.len != 2 or !store.ty.isVoid()) {
        return .{ .reject = genericGroup() };
    }
    if (store.secret or store.frame_state.len != 0 or store.trap_code != 0) {
        return .{ .reject = .{
            .message = "legality: secret, frame_state, or trapping store cannot be vectorized",
            .hint = "remove secret, frame_state, and trap attributes from the stores",
        } };
    }
    if (!slp_memory.flagsEmpty(store)) {
        return .{ .reject = .{
            .message = "legality: store flags prevent SLP vectorization",
            .hint = "remove flags from the scalar stores",
        } };
    }
    const memory = switch (store.extra) {
        .memory => |info| info,
        else => return .{ .reject = genericGroup() },
    };
    if (memory.volatile_) {
        return .{ .reject = .{
            .message = "legality: volatile store cannot be vectorized",
            .hint = "remove volatile from the scalar stores",
        } };
    }
    const stored = store.operands[1];
    const ty = stored.ty;
    const lane = vec_query.scalarLane(ty) orelse {
        var buf: [64]u8 = undefined;
        return .{ .reject = .{
            .message = try std.fmt.allocPrint(
                temp,
                "legality: unsupported element type {s} for target vector unit {s}",
                .{ ty.name(&buf), unit.name },
            ),
            .hint = "use a scalar type supported by the target SIMD unit",
        } };
    };
    if (!unit.hasLane(lane.elem_kind, lane.bits)) {
        var buf: [64]u8 = undefined;
        return .{ .reject = .{
            .message = try std.fmt.allocPrint(
                temp,
                "legality: unsupported element type {s} for target vector unit {s}",
                .{ ty.name(&buf), unit.name },
            ),
            .hint = "use a scalar type supported by the target SIMD unit",
        } };
    }
    const elem_size = ty.sizeBytes();
    if (elem_size == 0) {
        return .{ .reject = .{
            .message = "legality: store element type has zero size",
            .hint = "store scalar integer or floating-point values",
        } };
    }
    if (memory.alignment < elem_size or !std.math.isPowerOfTwo(memory.alignment)) {
        return .{ .reject = .{
            .message = "legality: store alignment below element size",
            .hint = "align each scalar store to its element size",
        } };
    }
    const resolved = slp_memory.resolvePointer(store.operands[0]) orelse {
        return .{ .reject = .{
            .message = "legality: store address is not a base plus constant offset",
            .hint = "compute store addresses with ptradd from one base",
        } };
    };
    return .{ .shape = .{
        .store = store,
        .base = resolved.base,
        .offset = resolved.offset,
        .ty = ty,
        .elem_size = elem_size,
        .alignment = memory.alignment,
        .alias_class = memory.alias_class,
        .scope = memory.scope,
        .scope_kind = memory.scope_kind,
    } };
}

fn diagnoseReordering(
    temp: std.mem.Allocator,
    block: *Block,
    stores: []const *Value,
    roots: []const *Value,
) std.mem.Allocator.Error!?Diagnosis {
    var members: std.ArrayList(*Value) = .empty;
    defer members.deinit(temp);
    for (stores) |store| try members.append(temp, store);
    for (roots) |root| try collectTreeValues(temp, &members, root, 0);

    var earliest: ?*Value = null;
    var last_store: ?*Value = null;
    for (stores) |store| last_store = store;
    var cur = block.first;
    while (cur) |value| : (cur = value.next) {
        if (containsValue(members.items, value)) {
            earliest = value;
            break;
        }
    }
    const first = earliest orelse return null;
    const last = last_store orelse return null;
    var scan: ?*Value = first;
    while (scan) |value| : (scan = value.next) {
        if (containsValue(members.items, value)) {
            if (value == last) break;
            continue;
        }
        if (value.op == .call) {
            return .{
                .message = "legality: intervening call prevents reordering the SLP group",
                .hint = "move calls out of the scalar store sequence",
            };
        }
        if (value.op == .store or value.op == .load) {
            return .{
                .message = "legality: intervening memory access may alias the SLP group",
                .hint = "remove or prove disjoint the memory access between the scalar stores",
            };
        }
        if (!value.op.isPure()) {
            return .{
                .message = "legality: intervening side effect prevents reordering the SLP group",
                .hint = "keep the scalar group free of side effects",
            };
        }
    }
    return null;
}

fn collectTreeValues(
    temp: std.mem.Allocator,
    list: *std.ArrayList(*Value),
    value: *Value,
    depth: usize,
) std.mem.Allocator.Error!void {
    if (depth > max_tree_depth) return;
    if (containsValue(list.items, value)) return;
    try list.append(temp, value);
    if (value.op == .load or value.op == .const_int or value.op == .const_float) return;
    for (value.operands) |operand| {
        try collectTreeValues(temp, list, operand, depth + 1);
    }
}

fn containsValue(list: []const *Value, value: *const Value) bool {
    for (list) |item| {
        if (item == value) return true;
    }
    return false;
}

fn genericNoRun() Diagnosis {
    return .{
        .message = "legality: no adjacent scalar store run eligible for SLP vectorization",
        .hint = "place scalar stores of the same type at contiguous offsets from one base",
    };
}

fn genericGroup() Diagnosis {
    return .{
        .message = "legality: SLP group could not be proven safe to vectorize",
        .hint = "make lanes isomorphic with contiguous memory accesses and no intervening side effects",
    };
}

fn isPlainStore(value: *const Value) bool {
    if (value.op != .store) return false;
    if (value.operands.len != 2) return false;
    if (!slp_memory.flagsEmpty(value)) return false;
    if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return false;
    const memory = switch (value.extra) {
        .memory => |info| info,
        else => return false,
    };
    if (memory.volatile_) return false;
    const ty = value.operands[1].ty;
    if (ty.isVoid() or ty.isTuple()) return false;
    if (ty.isVector() and ty.scalable) return false;
    return ty.sizeBytes() != 0;
}

fn isPlainLoad(value: *const Value) bool {
    if (value.op != .load) return false;
    if (!slp_memory.flagsEmpty(value)) return false;
    if (value.secret or value.frame_state.len != 0 or value.trap_code != 0) return false;
    const memory = switch (value.extra) {
        .memory => |info| info,
        else => return false,
    };
    if (memory.volatile_) return false;
    if (value.ty.isVoid() or value.ty.isTuple()) return false;
    if (value.ty.isVector() and value.ty.scalable) return false;
    return value.ty.sizeBytes() != 0;
}
