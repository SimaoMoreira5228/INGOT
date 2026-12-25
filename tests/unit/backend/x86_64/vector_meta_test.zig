const std = @import("std");
const ir = @import("../../../../src/ir/mod.zig");
const encode = @import("x86_64_gen");
const vector_meta = @import("../../../../src/backend/x86_64/mir/vector_meta.zig");

const gpa = std.testing.allocator;

test "x86 generated VecUnit metadata drives vector legality" {
    const unit = encode.findVecUnit("sse") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("sse", unit.name);
    try std.testing.expect(!unit.partial);
    try std.testing.expect(!vector_meta.partialVectors());
    try std.testing.expectEqual(@as(usize, 6), unit.lanes.len);
    try std.testing.expect(encode.vecUnitHasLane(unit, .int, 32));
    try std.testing.expect(encode.vecUnitHasLane(unit, .int, 64));
    try std.testing.expect(encode.vecUnitHasLane(unit, .float, 32));
    try std.testing.expect(encode.vecUnitHasLane(unit, .float, 64));
    try std.testing.expect(encode.vecUnitHasLane(unit, .int, 8));
    try std.testing.expect(encode.vecUnitHasLane(unit, .int, 16));
    try std.testing.expect(!encode.vecUnitSupports(unit, "mul", .int, 8));
    try std.testing.expect(encode.vecUnitHasTotalWidth(unit, 64));
    try std.testing.expect(encode.vecUnitHasTotalWidth(unit, 128));
    try std.testing.expect(!encode.vecUnitHasTotalWidth(unit, 256));
    try std.testing.expect(encode.vecUnitSupports(unit, "add", .int, 32));
    try std.testing.expect(encode.vecUnitSupports(unit, "mul", .int, 64));
    try std.testing.expect(encode.vecUnitSupports(unit, "fdiv", .float, 64));
    try std.testing.expect(encode.vecUnitSupports(unit, "shuffle", .float, 32));
    try std.testing.expect(!encode.vecUnitSupports(unit, "udiv", .int, 32));
    try std.testing.expect(!encode.vecUnitSupports(unit, "and", .float, 32));
    try std.testing.expect(!encode.vecUnitSupports(unit, "fadd", .int, 32));
    try std.testing.expectEqual(@as(?u16, 10), encode.vecUnitCost(unit, "fdiv", .float, 32));
    try std.testing.expectEqual(@as(?u16, 5), encode.vecUnitCost(unit, "mul", .int, 32));
    try std.testing.expectEqual(@as(?u16, null), encode.vecUnitCost(unit, "udiv", .int, 32));

    var ctx = try ir.Context.init(gpa);
    defer ctx.deinit();
    const i32_ty = try ctx.typeInt(32);
    const i64_ty = try ctx.typeInt(64);
    const f32_ty = try ctx.typeFloat(32);
    const f64_ty = try ctx.typeFloat(64);
    const i16_ty = try ctx.typeInt(16);
    const v4i32 = try ctx.typeVector(4, i32_ty, false);
    const v2i32 = try ctx.typeVector(2, i32_ty, false);
    const v2i64 = try ctx.typeVector(2, i64_ty, false);
    const v4f32 = try ctx.typeVector(4, f32_ty, false);
    const v2f32 = try ctx.typeVector(2, f32_ty, false);
    const v2f64 = try ctx.typeVector(2, f64_ty, false);
    const v8i32 = try ctx.typeVector(8, i32_ty, false);
    const v4i64 = try ctx.typeVector(4, i64_ty, false);
    const v4i16 = try ctx.typeVector(4, i16_ty, false);

    try std.testing.expect(vector_meta.typeSupported(v4i32));
    try std.testing.expect(vector_meta.typeSupported(v2i32));
    try std.testing.expect(vector_meta.typeSupported(v2i64));
    try std.testing.expect(vector_meta.typeSupported(v4f32));
    try std.testing.expect(vector_meta.typeSupported(v2f32));
    try std.testing.expect(vector_meta.typeSupported(v2f64));
    try std.testing.expect(!vector_meta.typeSupported(v8i32));
    try std.testing.expect(!vector_meta.typeSupported(v4i64));
    try std.testing.expect(vector_meta.typeSupported(v4i16));
    try std.testing.expect(vector_meta.opSupported(.add, v4i32));
    try std.testing.expect(vector_meta.opSupported(.fdiv, v4f32));
    try std.testing.expect(!vector_meta.opSupported(.udiv, v4i32));
    try std.testing.expect(!vector_meta.opSupported(.and_, v4f32));
    try std.testing.expect(!vector_meta.opSupported(.fadd, v4i32));
    try std.testing.expectEqual(@as(?u16, 10), vector_meta.opCost(.fdiv, v4f32));
    try std.testing.expectEqual(@as(?u16, null), vector_meta.opCost(.udiv, v4i32));

    const aarch64 = @import("aarch64_gen");
    const riscv64 = @import("riscv64_gen");
    try std.testing.expectEqual(@as(usize, 1), aarch64.vecunits.len);
    try std.testing.expectEqual(@as(usize, 0), riscv64.vecunits.len);
}
