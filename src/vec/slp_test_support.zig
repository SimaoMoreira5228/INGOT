const std = @import("std");
const ir = @import("../ir/ir.zig");
const text = @import("../ir/text.zig");
const verifier = @import("../ir/verifier.zig");
const interp = @import("../interp/interp.zig");
const optimize = @import("../opt/optimize.zig");

const alloc = std.testing.allocator;

pub fn parseValid(ctx: *ir.Context, source: []const u8) !*ir.Module {
    const module = try text.parseModule(alloc, ctx, source);
    try verifier.verifyModule(alloc, module);
    return module;
}

pub fn optimizeChecked(module: *ir.Module, level: u8) !void {
    try optimize.optimizeModule(alloc, module, level);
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
