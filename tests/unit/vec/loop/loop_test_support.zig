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
    .name = "test-loop",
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
        .{ .name = "extract", .lanes = &test_lanes, .cost = 1 },
        .{ .name = "insert", .lanes = &test_lanes, .cost = 1 },
        .{ .name = "shuffle", .lanes = &test_lanes, .cost = 1 },
        .{ .name = "load", .lanes = &test_lanes, .cost = 1 },
        .{ .name = "store", .lanes = &test_lanes, .cost = 1 },
    },
};

pub const Replacement = struct {
    needle: []const u8,
    text: []const u8,
};

pub fn parseValid(ctx: *ir.Context, source: []const u8) !*ir.Module {
    const module = try text.parseModule(alloc, ctx, source);
    try verifier.verifyModule(alloc, module);
    return module;
}

pub fn parseValidWithSource(ctx: *ir.Context, source: []const u8, path: []const u8) !*ir.Module {
    const module = try text.parseModuleWithSource(alloc, ctx, source, path);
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

pub fn replaceAll(
    allocator: std.mem.Allocator,
    source: []const u8,
    replacements: []const Replacement,
) ![]u8 {
    var current = try allocator.dupe(u8, source);
    errdefer allocator.free(current);

    for (replacements) |replacement| {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var position: usize = 0;
        while (std.mem.indexOfPos(u8, current, position, replacement.needle)) |found| {
            try out.appendSlice(allocator, current[position..found]);
            try out.appendSlice(allocator, replacement.text);
            position = found + replacement.needle.len;
        }
        try out.appendSlice(allocator, current[position..]);
        allocator.free(current);
        current = try out.toOwnedSlice(allocator);
    }
    return current;
}

pub fn countAll(func: *ir.Function, op: ir.Op) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op == op) count += 1;
        }
    }
    return count;
}

pub fn countVectorOp(func: *ir.Function, op: ir.Op) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op != op) continue;
            const ty = if (op == .store and value.operands.len == 2) value.operands[1].ty else value.ty;
            if (ty.isVector()) count += 1;
        }
    }
    return count;
}

pub fn countVectorValues(func: *ir.Function) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.ty.isVector()) count += 1;
        }
    }
    return count;
}

pub fn countPointerIcmp(func: *ir.Function) usize {
    var count: usize = 0;
    for (func.blocks.items) |block| {
        var cur = block.first;
        while (cur) |value| : (cur = value.next) {
            if (value.op != .icmp) continue;
            if (value.operands.len != 2) continue;
            if (value.operands[0].ty.isPointer()) count += 1;
        }
    }
    return count;
}

pub fn evalArgs(module: *ir.Module, name: []const u8, args: []const interp.Result) !interp.Result {
    const func = module.findFunction(name) orelse return error.MissingFunction;
    return interp.evalFunction(alloc, func, args);
}

pub fn intArg(ty: *const ir.Type, value: i128) interp.Result {
    return interp.Result.fromInt(ty, value);
}

pub fn float32Arg(ty: *const ir.Type, value: f32) interp.Result {
    return interp.Result.fromFloat(ty, @as(u32, @bitCast(value)));
}

pub fn float64Arg(ty: *const ir.Type, value: f64) interp.Result {
    return interp.Result.fromFloat(ty, @bitCast(value));
}

pub fn expectSameResult(before: interp.Result, after: interp.Result) !void {
    try std.testing.expectEqual(before.poison, after.poison);
    try std.testing.expectEqual(before.bits, after.bits);
}

fn appendGlobal(out: *std.ArrayList(u8), allocator: std.mem.Allocator, name: []const u8, ty: []const u8, bytes: []const u8) !void {
    try out.appendSlice(allocator, "global @");
    try out.appendSlice(allocator, name);
    try out.appendSlice(allocator, ": ");
    try out.appendSlice(allocator, ty);
    try out.appendSlice(allocator, " = { ");
    var buf: [8]u8 = undefined;
    for (bytes, 0..) |byte, index| {
        if (index > 0) try out.appendSlice(allocator, ", ");
        const token = try std.fmt.bufPrint(&buf, "{d}", .{byte});
        try out.appendSlice(allocator, token);
    }
    try out.appendSlice(allocator, " }\n");
}

pub fn buildSource(
    allocator: std.mem.Allocator,
    in_ty: []const u8,
    in_bytes: []const u8,
    out_ty: []const u8,
    out_bytes: []const u8,
    body: []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try appendGlobal(&out, allocator, "in", in_ty, in_bytes);
    try appendGlobal(&out, allocator, "out", out_ty, out_bytes);
    try out.appendSlice(allocator, body);
    return out.toOwnedSlice(allocator);
}

pub fn i32Bytes(allocator: std.mem.Allocator, values: []const i32) ![]u8 {
    const bytes = try allocator.alloc(u8, values.len * 4);
    for (values, 0..) |value, index| {
        std.mem.writeInt(i32, bytes[index * 4 ..][0..4], value, .little);
    }
    return bytes;
}

pub fn i64Bytes(allocator: std.mem.Allocator, values: []const i64) ![]u8 {
    const bytes = try allocator.alloc(u8, values.len * 8);
    for (values, 0..) |value, index| {
        std.mem.writeInt(i64, bytes[index * 8 ..][0..8], value, .little);
    }
    return bytes;
}

pub fn f32Bytes(allocator: std.mem.Allocator, values: []const f32) ![]u8 {
    const bytes = try allocator.alloc(u8, values.len * 4);
    for (values, 0..) |value, index| {
        std.mem.writeInt(u32, bytes[index * 4 ..][0..4], @bitCast(value), .little);
    }
    return bytes;
}

pub fn f64Bytes(allocator: std.mem.Allocator, values: []const f64) ![]u8 {
    const bytes = try allocator.alloc(u8, values.len * 8);
    for (values, 0..) |value, index| {
        std.mem.writeInt(u64, bytes[index * 8 ..][0..8], @bitCast(value), .little);
    }
    return bytes;
}

pub const elementwise_template =
    \\func @kernel(%n: i64, %k: @TY@) -> void {
    \\entry:
    \\  %in = global.addr @in
    \\  %out = global.addr @out
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%zero)
    \\loop(%i: i64):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, exit
    \\body:
    \\  %off = shl.i64 %i, @SHIFT@
    \\  %pin = ptradd %in, %off
    \\  %v = load.@TY@ %pin, align @ALIGN@
    \\  %res = @OP@.@TY@ %v, %k
    \\  %pout = ptradd %out, %off
    \\  store.@TY@ %pout, %res, align @ALIGN@
    \\  br latch
    \\latch:
    \\  %next = add.i64 %i, %one
    \\  br loop(%next)
    \\exit:
    \\  ret
    \\}
    \\func @wrapper(%n: i64, %k: @TY@) -> @TY@ {
    \\entry:
    \\  call @kernel(%n, %k)
    \\  %out = global.addr @out
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  %eight = const.i64 8
    \\  %init = const.@TY@ @ZERO@
    \\  br checksum(%zero, %init)
    \\checksum(%j: i64, %acc: @TY@):
    \\  %more = icmp.slt.i64 %j, %eight
    \\  brif %more, sum_body, done(%acc)
    \\sum_body:
    \\  %off = shl.i64 %j, @SHIFT@
    \\  %p = ptradd %out, %off
    \\  %v = load.@TY@ %p, align @ALIGN@
    \\  %next_acc = @SUMOP@.@TY@ %acc, %v
    \\  br sum_latch(%next_acc)
    \\sum_latch(%carry: @TY@):
    \\  %next_j = add.i64 %j, %one
    \\  br checksum(%next_j, %carry)
    \\done(%result: @TY@):
    \\  ret %result
    \\}
    \\
;

pub const int_reduction_template =
    \\func @kernel(%n: i64, %init: @TY@) -> @TY@ {
    \\entry:
    \\  %base = global.addr @in
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%zero, %init)
    \\loop(%i: i64, %acc: @TY@):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, exit(%acc)
    \\body:
    \\  %off = shl.i64 %i, @SHIFT@
    \\  %p = ptradd %base, %off
    \\  %v = load.@TY@ %p, align @ALIGN@
    \\  %next_acc = @OP@.@TY@ %acc, %v
    \\  br latch
    \\latch:
    \\  %next_i = add.i64 %i, %one
    \\  br loop(%next_i, %next_acc)
    \\exit(%r: @TY@):
    \\  ret %r
    \\}
    \\
;

pub const float_reduction_template =
    \\func @kernel(%n: i64, %init: @TY@) -> @TY@ {
    \\entry:
    \\  %base = global.addr @in
    \\  %zero = const.i64 0
    \\  %one = const.i64 1
    \\  br loop(%zero, %init)
    \\loop(%i: i64, %acc: @TY@):
    \\  %cond = icmp.slt.i64 %i, %n
    \\  brif %cond, body, exit(%acc)
    \\body:
    \\  %off = shl.i64 %i, @SHIFT@
    \\  %p = ptradd %base, %off
    \\  %v = load.@TY@ %p, align @ALIGN@
    \\  %next_acc = @OP@.@TY@ %acc, %v@FLAGS@
    \\  br latch
    \\latch:
    \\  %next_i = add.i64 %i, %one
    \\  br loop(%next_i, %next_acc)
    \\exit(%r: @TY@):
    \\  ret %r
    \\}
    \\
;

pub fn buildI32ElementSource(allocator: std.mem.Allocator) ![]u8 {
    const in_bytes = try i32Bytes(allocator, &.{ 3, -5, 7, 11, -13, 17, 19, 23 });
    defer allocator.free(in_bytes);
    const out_bytes = try allocator.alloc(u8, in_bytes.len);
    defer allocator.free(out_bytes);
    @memset(out_bytes, 0);
    const body = try replaceAll(allocator, elementwise_template, &.{
        .{ .needle = "@TY@", .text = "i32" },
        .{ .needle = "@SHIFT@", .text = "2" },
        .{ .needle = "@ALIGN@", .text = "4" },
        .{ .needle = "@OP@", .text = "add" },
        .{ .needle = "@SUMOP@", .text = "add" },
        .{ .needle = "@ZERO@", .text = "0" },
    });
    defer allocator.free(body);
    return buildSource(allocator, "v8xi32", in_bytes, "v8xi32", out_bytes, body);
}
