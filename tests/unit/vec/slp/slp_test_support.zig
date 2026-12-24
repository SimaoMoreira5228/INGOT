const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const text = @import("../../../../src/ir/text/mod.zig");
const verifier = @import("../../../../src/ir/verifier.zig");
const interp = @import("../../../../src/interp/mod.zig");
const optimize = @import("../../../../src/opt/mod.zig");
const vec_unit = @import("vec_unit");

const alloc = std.testing.allocator;

const test_lanes = [_]vec_unit.Lane{
    .{ .elem_kind = .int, .bits = 32 },
    .{ .elem_kind = .int, .bits = 64 },
    .{ .elem_kind = .float, .bits = 32 },
    .{ .elem_kind = .float, .bits = 64 },
};

const test_widths = [_]u16{ 64, 128 };

const test_int_lanes = [_]vec_unit.Lane{
    .{ .elem_kind = .int, .bits = 32 },
    .{ .elem_kind = .int, .bits = 64 },
};

const test_float_lanes = [_]vec_unit.Lane{
    .{ .elem_kind = .float, .bits = 32 },
    .{ .elem_kind = .float, .bits = 64 },
};

pub const test_unit = vec_unit.VecUnit{
    .name = "test",
    .lanes = &test_lanes,
    .total_widths = &test_widths,
    .partial = false,
    .ops = &.{
        .{ .name = "add", .lanes = &test_int_lanes, .cost = 1 },
        .{ .name = "sub", .lanes = &test_int_lanes, .cost = 1 },
        .{ .name = "mul", .lanes = &test_int_lanes, .cost = 5 },
        .{ .name = "and", .lanes = &test_int_lanes, .cost = 1 },
        .{ .name = "or", .lanes = &test_int_lanes, .cost = 1 },
        .{ .name = "xor", .lanes = &test_int_lanes, .cost = 1 },
        .{ .name = "shl", .lanes = &test_int_lanes, .cost = 1 },
        .{ .name = "lshr", .lanes = &test_int_lanes, .cost = 1 },
        .{ .name = "ashr", .lanes = &test_int_lanes, .cost = 1 },
        .{ .name = "fadd", .lanes = &test_float_lanes, .cost = 3 },
        .{ .name = "fsub", .lanes = &test_float_lanes, .cost = 3 },
        .{ .name = "fmul", .lanes = &test_float_lanes, .cost = 3 },
        .{ .name = "fdiv", .lanes = &test_float_lanes, .cost = 10 },
        .{ .name = "fneg", .lanes = &test_float_lanes, .cost = 1 },
        .{ .name = "fabs", .lanes = &test_float_lanes, .cost = 1 },
        .{ .name = "splat", .lanes = &test_lanes, .cost = 1 },
        .{ .name = "load", .lanes = &test_lanes, .cost = 1 },
        .{ .name = "store", .lanes = &test_lanes, .cost = 1 },
    },
};

pub fn parseValid(ctx: *ir.Context, source: []const u8) !*ir.Module {
    const module = try text.parseModule(alloc, ctx, source);
    try verifier.verifyModule(alloc, module);
    return module;
}

pub fn optimizeChecked(module: *ir.Module, level: u8) !void {
    try optimizeCheckedWithUnit(module, level, &test_unit);
}

pub fn optimizeCheckedWithUnit(module: *ir.Module, level: u8, unit: ?*const vec_unit.VecUnit) !void {
    try optimize.optimizeModuleWithVecUnit(alloc, module, level, unit);
    try verifier.verifyModule(alloc, module);
}

pub fn evalNoArgs(func: *ir.Function) !interp.Result {
    return interp.evalFunction(alloc, func, &.{});
}

pub fn countOp(func: *ir.Function, op: ir.Op) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op == op) count += 1;
        }
    }
    return count;
}

pub fn countScalarOp(func: *ir.Function, op: ir.Op) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op == op and !value.ty.isVector()) count += 1;
        }
    }
    return count;
}

pub fn countVectorOp(func: *ir.Function, op: ir.Op) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op == op and value.ty.isVector()) count += 1;
        }
    }
    return count;
}

pub fn countScalarStores(func: *ir.Function) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op != .store) continue;
            if (value.operands[1].ty.isVector()) continue;
            count += 1;
        }
    }
    return count;
}

pub fn countVectorStores(func: *ir.Function) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op != .store) continue;
            if (!value.operands[1].ty.isVector()) continue;
            count += 1;
        }
    }
    return count;
}

pub fn countScalarLoads(func: *ir.Function) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op != .load) continue;
            if (value.ty.isVector()) continue;
            count += 1;
        }
    }
    return count;
}

pub fn countVectorLoads(func: *ir.Function) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op != .load) continue;
            if (!value.ty.isVector()) continue;
            count += 1;
        }
    }
    return count;
}

pub fn findVectorValue(func: *ir.Function, op: ir.Op, lane_count: u32) ?*ir.Value {
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op != op) continue;
            const ty = if (op == .store and value.operands.len == 2) value.operands[1].ty else value.ty;
            if (!ty.isVector()) continue;
            if (ty.lanes != lane_count) continue;
            return value;
        }
    }
    return null;
}

pub fn expectSameScalar(orig: *ir.Function, opt: *ir.Function) !void {
    const before = try evalNoArgs(orig);
    defer before.deinit(alloc);
    const after = try evalNoArgs(opt);
    defer after.deinit(alloc);
    try std.testing.expectEqual(before.poison, after.poison);
    try std.testing.expectEqual(before.bits, after.bits);
    try std.testing.expect(sameType(before.ty, after.ty));
}

fn sameType(a: *const ir.Type, b: *const ir.Type) bool {
    if (a.kind != b.kind) return false;
    if (a.bits != b.bits) return false;
    if (a.lanes != b.lanes) return false;
    if (a.kind == .vector) return sameType(a.elem.?, b.elem.?);
    return true;
}

fn appendGlobalBytes(out: *std.ArrayList(u8), name: []const u8, ty: []const u8, bytes: []const u8) !void {
    try out.appendSlice(alloc, "global @");
    try out.appendSlice(alloc, name);
    try out.appendSlice(alloc, ": ");
    try out.appendSlice(alloc, ty);
    try out.appendSlice(alloc, " = { ");
    var buf: [8]u8 = undefined;
    for (bytes, 0..) |byte, index| {
        if (index > 0) try out.appendSlice(alloc, ", ");
        const token = try std.fmt.bufPrint(&buf, "{d}", .{byte});
        try out.appendSlice(alloc, token);
    }
    try out.appendSlice(alloc, " }\n");
}

pub fn buildSource(global_ty: []const u8, init_bytes: []const u8, body: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "file @0 \"slp.c\"\n");
    try appendGlobalBytes(&out, "in", global_ty, init_bytes);
    const zeroes = try alloc.alloc(u8, init_bytes.len);
    defer alloc.free(zeroes);
    @memset(zeroes, 0);
    try appendGlobalBytes(&out, "out", global_ty, zeroes);
    try out.appendSlice(alloc, body);
    return out.toOwnedSlice(alloc);
}

pub fn intBytes(comptime T: type, values: []const T, out: []u8) void {
    const U = if (@bitSizeOf(T) == 32) u32 else u64;
    const size = @sizeOf(U);
    for (values, 0..) |value, index| {
        const raw: U = @bitCast(value);
        std.mem.writeInt(U, out[index * size ..][0..size], raw, .little);
    }
}
